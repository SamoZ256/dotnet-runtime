// AllocFast.S: the allocation helpers, their fast paths in the thread's allocation
// context and their calls into RhpGcAlloc and RhExceptionHandling_FailedAllocation.
#include "harness.h"

#include <stdio.h>
#include <string.h>

void *g_pFreeObjectMethodTable;

#define GC_ALLOC_FINALIZE    1u
#define GC_ALLOC_ALIGN8_BIAS 4u
#define GC_ALLOC_ALIGN8      8u
#define ALIGN4(size) (((size) + 3u) & ~3u)

// What the stubs return, distinct from anything the helpers compute.
#define GC_ALLOC_OBJECT   0x0B1EC700u
#define FAILED_ALLOCATION 0xFA11ED00u

static struct {
    unsigned calls;
    uintptr_t mt, flags, count, frame;
    uintptr_t frame_words[12];  // all of PUSH_COOP_PINVOKE_FRAME's frame
    uintptr_t result;
} gc_alloc;

static struct {
    unsigned calls;
    uintptr_t mt, overflow, return_address;
} failed_allocation;

void *RhpGcAlloc(void *mt, uint32_t flags, uintptr_t count, void *frame)
{
    gc_alloc.calls++;
    gc_alloc.mt = (uintptr_t)mt;
    gc_alloc.flags = flags;
    gc_alloc.count = count;
    gc_alloc.frame = (uintptr_t)frame;
    memcpy(gc_alloc.frame_words, frame, sizeof(gc_alloc.frame_words));
    return (void *)gc_alloc.result;
}

uintptr_t RhExceptionHandling_FailedAllocation(void *mt, uintptr_t overflow)
{
    failed_allocation.calls++;
    failed_allocation.mt = (uintptr_t)mt;
    failed_allocation.overflow = overflow;
    failed_allocation.return_address = (uintptr_t)__builtin_return_address(0);
    return FAILED_ALLOCATION;
}

enum outcome {
    FAST,      // allocated from the allocation context
    GC_ALLOC,  // RhpGcAlloc with 'flags', which returns an object
    GC_OOM,    // RhpGcAlloc with 'flags', which fails, then FailedAllocation(mt, false)
    OOM,       // FailedAllocation(mt, false) without RhpGcAlloc
    OVERFLOW,  // FailedAllocation(mt, true)
};

struct alloc {
    const char *what;
    uint16_t component_size;  // of the MethodTable
    uint32_t base_size;       // of the MethodTable
    uintptr_t count;          // r1, for arrays and strings
    size_t alloc_ptr;         // offset of alloc_ptr in the allocation buffer, for alignment
    size_t available;         // combined_limit - alloc_ptr
    enum outcome outcome;
    uintptr_t size;           // FAST: bytes taken from the context
    uintptr_t padding;        // FAST: size of the free object placed before the object
    uintptr_t flags;          // GC_ALLOC, GC_OOM
};

static uintptr_t mt[8], free_object_mt[8];
static uint8_t buffer[0x200] __attribute__((aligned(8)));

// PUSH_COOP_PINVOKE_FRAME in nativeaot/Runtime/unix/unixasmmacrosarm.inc: a transition
// frame for the helper's caller, below the caller's stack pointer.
static void check_coop_frame(const struct call *c, const char *what)
{
    const uintptr_t *frame = gc_alloc.frame_words;
    check_eq(gc_alloc.frame, c->sp_at_call - sizeof(gc_alloc.frame_words), "%s: transition frame address", what);
    check_eq(FIELD(frame, OFFSETOF__PInvokeTransitionFrame__m_FramePointer), c->callee_in[11 - 4],
             "%s: frame m_FramePointer", what);
    check_eq(FIELD(frame, OFFSETOF__PInvokeTransitionFrame__m_RIP), return_address(), "%s: frame m_RIP", what);
    check_eq(FIELD(frame, OFFSETOF__PInvokeTransitionFrame__m_Flags), PTFF_SAVE_ALL_PRESERVED | PTFF_SAVE_SP,
             "%s: frame m_Flags", what);
    for (unsigned reg = 4; reg <= 10; reg++)
        check_eq(FIELD(frame, OFFSETOF__PInvokeTransitionFrame__m_PreservedRegs + (reg - 4) * 4),
                 c->callee_in[reg - 4], "%s: frame r%u", what, reg);
    check_eq(FIELD(frame, OFFSETOF__PInvokeTransitionFrame__m_PreservedRegs + 7 * 4), c->sp_at_call,
             "%s: frame SP", what);
}

static void run(void (*helper)(void), const char *name, bool array, const struct alloc *a)
{
    uint8_t expected_buffer[sizeof(buffer)] __attribute__((aligned(8)));
    uint8_t expected_thread[THREAD_SIZE] __attribute__((aligned(8)));
    uintptr_t ptr = (uintptr_t)buffer + a->alloc_ptr;
    char what[128];
    struct call c;

    snprintf(what, sizeof(what), "%s, %s", name, a->what);
    memset(mt, 0, sizeof(mt));
    memcpy(mt, &a->component_size, sizeof(a->component_size));
    FIELD(mt, OFFSETOF__MethodTable__m_uBaseSize) = a->base_size;
    g_pFreeObjectMethodTable = free_object_mt;
    memset(buffer, 0x5A, sizeof(buffer));
    memset(tls_CurrentThread, 0x3C, THREAD_SIZE);
    FIELD(tls_CurrentThread, ALLOC_PTR) = ptr;
    FIELD(tls_CurrentThread, COMBINED_LIMIT) = ptr + a->available;
    memcpy(expected_buffer, buffer, sizeof(buffer));
    memcpy(expected_thread, tls_CurrentThread, THREAD_SIZE);
    memset(&gc_alloc, 0, sizeof(gc_alloc));
    memset(&failed_allocation, 0, sizeof(failed_allocation));
    gc_alloc.result = a->outcome == GC_OOM ? 0 : GC_ALLOC_OBJECT;

    call_init(&c, helper, (uintptr_t)mt, a->count, 0, 0);
    harness_invoke(&c);

    if (a->outcome == FAST) {
        uintptr_t object = ptr + a->padding;
        if (a->padding != 0) {
            FIELD(expected_buffer, a->alloc_ptr + OFFSETOF__Object__m_pEEType) = (uintptr_t)free_object_mt;
            FIELD(expected_buffer, a->alloc_ptr + OFFSETOF__Array__m_Length) = 0;
        }
        FIELD(expected_buffer, object - (uintptr_t)buffer + OFFSETOF__Object__m_pEEType) = (uintptr_t)mt;
        if (array)
            FIELD(expected_buffer, object - (uintptr_t)buffer + OFFSETOF__Array__m_Length) = a->count;
        FIELD(expected_thread, ALLOC_PTR) = ptr + a->size;
        check_eq(c.result[0], object, "%s: object", what);
    }
    check_eq(gc_alloc.calls, a->outcome == GC_ALLOC || a->outcome == GC_OOM, "%s: RhpGcAlloc calls", what);
    if (gc_alloc.calls != 0) {
        check_eq(gc_alloc.mt, (uintptr_t)mt, "%s: RhpGcAlloc MethodTable", what);
        check_eq(gc_alloc.flags, a->flags, "%s: RhpGcAlloc flags", what);
        check_eq(gc_alloc.count, array ? a->count : 0, "%s: RhpGcAlloc element count", what);
        check_coop_frame(&c, what);
    }
    if (a->outcome == GC_ALLOC)
        check_eq(c.result[0], GC_ALLOC_OBJECT, "%s: object", what);
    check_eq(failed_allocation.calls, a->outcome == GC_OOM || a->outcome == OOM || a->outcome == OVERFLOW,
             "%s: FailedAllocation calls", what);
    if (failed_allocation.calls != 0) {
        check_eq(failed_allocation.mt, (uintptr_t)mt, "%s: FailedAllocation MethodTable", what);
        check_eq(failed_allocation.overflow, a->outcome == OVERFLOW, "%s: FailedAllocation isOverflow", what);
        check_eq(failed_allocation.return_address, return_address(), "%s: FailedAllocation return address", what);
        check_eq(c.result[0], FAILED_ALLOCATION, "%s: result", what);
    }
    check_mem(buffer, expected_buffer, sizeof(buffer), "%s: heap", what);
    check_mem(tls_CurrentThread, expected_thread, THREAD_SIZE, "%s: Thread", what);
    check_abi(&c, 0, what);
}

#define RUN(helper, array, cases) \
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) \
        run(helper, #helper, array, &cases[i])

void check_alloc_on_this_thread(const char *what)
{
    const struct alloc a = { "fits", 0, 20, 0, 0x10, 64, FAST, 20, 0, 0 };
    run(RhpNewFast, what, false, &a);
}

void test_new_fast(void)
{
    static const struct alloc cases[] = {
        { "fits", 0, 20, 0, 0x10, 64, FAST, 20, 0, 0 },
        { "fits exactly", 0, 20, 0, 0x14, 20, FAST, 20, 0, 0 },
        { "4 bytes short", 0, 20, 0, 0x10, 16, GC_ALLOC, 0, 0, 0 },
        { "empty context", 0, 12, 0, 0x10, 0, GC_ALLOC, 0, 0, 0 },
        { "RhpGcAlloc fails", 0, 20, 0, 0x10, 16, GC_OOM, 0, 0, 0 },
    };
    RUN(RhpNewFast, false, cases);
}

// The GC aligns the object by placing a free object of MIN_OBJECT_SIZE in front of it.
void test_new_fast_align8(void)
{
    static const struct alloc cases[] = {
        { "aligned", 0, 20, 0, 0x10, 64, FAST, 20, 0, 0 },
        { "aligned, fits exactly", 0, 20, 0, 0x10, 20, FAST, 20, 0, 0 },
        { "misaligned", 0, 20, 0, 0x14, 64, FAST, 20 + MIN_OBJECT_SIZE, MIN_OBJECT_SIZE, 0 },
        { "misaligned, fits exactly", 0, 20, 0, 0x14, 20 + MIN_OBJECT_SIZE, FAST, 20 + MIN_OBJECT_SIZE,
          MIN_OBJECT_SIZE, 0 },
        { "misaligned, no room for padding", 0, 20, 0, 0x14, 28, GC_ALLOC, 0, 0, GC_ALLOC_ALIGN8 },
        { "aligned, 4 bytes short", 0, 20, 0, 0x10, 16, GC_ALLOC, 0, 0, GC_ALLOC_ALIGN8 },
        { "RhpGcAlloc fails", 0, 20, 0, 0x10, 16, GC_OOM, 0, 0, GC_ALLOC_ALIGN8 },
    };
    RUN(RhpNewFastAlign8, false, cases);
}

// Boxes: the object is misaligned so that the payload after the MethodTable is aligned.
void test_new_fast_misalign(void)
{
    static const struct alloc cases[] = {
        { "misaligned", 0, 16, 0, 0x14, 64, FAST, 16, 0, 0 },
        { "misaligned, fits exactly", 0, 16, 0, 0x14, 16, FAST, 16, 0, 0 },
        { "aligned", 0, 16, 0, 0x10, 64, FAST, 16 + MIN_OBJECT_SIZE, MIN_OBJECT_SIZE, 0 },
        { "aligned, no room for padding", 0, 16, 0, 0x10, 24, GC_ALLOC, 0, 0,
          GC_ALLOC_ALIGN8 | GC_ALLOC_ALIGN8_BIAS },
        { "RhpGcAlloc fails", 0, 16, 0, 0x14, 12, GC_OOM, 0, 0, GC_ALLOC_ALIGN8 | GC_ALLOC_ALIGN8_BIAS },
    };
    RUN(RhpNewFastMisalign, false, cases);
}

void test_new_finalizable(void)
{
    static const struct alloc finalizable[] = {
        { "room in the context", 0, 20, 0, 0x10, 64, GC_ALLOC, 0, 0, GC_ALLOC_FINALIZE },
        { "RhpGcAlloc fails", 0, 20, 0, 0x10, 64, GC_OOM, 0, 0, GC_ALLOC_FINALIZE },
    };
    static const struct alloc finalizable_align8[] = {
        { "room in the context", 0, 20, 0, 0x10, 64, GC_ALLOC, 0, 0, GC_ALLOC_FINALIZE | GC_ALLOC_ALIGN8 },
    };
    RUN(RhpNewFinalizable, false, finalizable);
    RUN(RhpNewFinalizableAlign8, false, finalizable_align8);
}

// The size is ALIGN4(STRING_BASE_SIZE + count * 2); counts above MAX_STRING_LENGTH,
// compared unsigned, fail before any size is computed.
void test_new_string(void)
{
#define STRING_SIZE(count) ALIGN4(STRING_BASE_SIZE + (count) * STRING_COMPONENT_SIZE)
    static const struct alloc cases[] = {
        { "empty", 2, 0, 0, 0x10, 64, FAST, STRING_SIZE(0), 0, 0 },
        { "1 character", 2, 0, 1, 0x10, 64, FAST, STRING_SIZE(1), 0, 0 },
        { "2 characters", 2, 0, 2, 0x10, 64, FAST, STRING_SIZE(2), 0, 0 },
        { "5 characters, fits exactly", 2, 0, 5, 0x10, STRING_SIZE(5), FAST, STRING_SIZE(5), 0, 0 },
        { "5 characters, 4 bytes short", 2, 0, 5, 0x10, STRING_SIZE(5) - 4, GC_ALLOC, 0, 0, 0 },
        { "MAX_STRING_LENGTH", 2, 0, MAX_STRING_LENGTH, 0x10, 64, GC_ALLOC, 0, 0, 0 },
        { "MAX_STRING_LENGTH + 1", 2, 0, MAX_STRING_LENGTH + 1u, 0x10, 64, OOM, 0, 0, 0 },
        { "negative length", 2, 0, UINTPTR_MAX, 0x10, 64, OOM, 0, 0, 0 },
        { "RhpGcAlloc fails", 2, 0, 5, 0x10, 0, GC_OOM, 0, 0, 0 },
    };
#undef STRING_SIZE
    RUN(RhNewString, true, cases);
}

// Up to 0x10000 elements the size cannot overflow and is ALIGN4(SZARRAY_BASE_SIZE +
// count * component size). Larger counts are checked: negative ones are an overflow,
// sizes above 4 GiB are out of memory.
void test_new_array(void)
{
#define ARRAY_SIZE(cs, count) ALIGN4(SZARRAY_BASE_SIZE + (cs) * (count))
    static const struct alloc cases[] = {
        { "empty", 2, SZARRAY_BASE_SIZE, 0, 0x10, 64, FAST, ARRAY_SIZE(2, 0), 0, 0 },
        { "1 short", 2, SZARRAY_BASE_SIZE, 1, 0x10, 64, FAST, ARRAY_SIZE(2, 1), 0, 0 },
        { "3 shorts", 2, SZARRAY_BASE_SIZE, 3, 0x10, 64, FAST, ARRAY_SIZE(2, 3), 0, 0 },
        { "5 bytes", 1, SZARRAY_BASE_SIZE, 5, 0x10, 64, FAST, ARRAY_SIZE(1, 5), 0, 0 },
        { "3 longs, fits exactly", 8, SZARRAY_BASE_SIZE, 3, 0x14, ARRAY_SIZE(8, 3), FAST, ARRAY_SIZE(8, 3), 0, 0 },
        { "3 longs, 4 bytes short", 8, SZARRAY_BASE_SIZE, 3, 0x10, ARRAY_SIZE(8, 3) - 4, GC_ALLOC, 0, 0, 0 },
        { "0x10000 bytes", 1, SZARRAY_BASE_SIZE, 0x10000, 0x10, 64, GC_ALLOC, 0, 0, 0 },
        { "0x10001 bytes", 1, SZARRAY_BASE_SIZE, 0x10001, 0x10, 64, GC_ALLOC, 0, 0, 0 },
        { "0x10001 bytes in a large context", 1, SZARRAY_BASE_SIZE, 0x10001, 0x10, 0x20000, FAST,
          ARRAY_SIZE(1, 0x10001), 0, 0 },
        { "negative count", 2, SZARRAY_BASE_SIZE, UINTPTR_MAX, 0x10, 64, OVERFLOW, 0, 0, 0 },
        { "INT32_MIN count", 1, SZARRAY_BASE_SIZE, 0x80000000u, 0x10, 64, OVERFLOW, 0, 0, 0 },
        { "product above 32 bits", 0x8000, SZARRAY_BASE_SIZE, 0x20000, 0x10, 64, OOM, 0, 0, 0 },
        { "base size carries", 0xFFFF, SZARRAY_BASE_SIZE, 0x10001, 0x10, 64, OOM, 0, 0, 0 },
        { "alignment carries", 2, SZARRAY_BASE_SIZE, (0xFFFFFFFEu - SZARRAY_BASE_SIZE) / 2, 0x10, 64, OOM, 0,
          0, 0 },
        { "largest size", 2, SZARRAY_BASE_SIZE, (0xFFFFFFFCu - SZARRAY_BASE_SIZE) / 2, 0x10, 64, GC_ALLOC, 0,
          0, 0 },
        { "RhpGcAlloc fails", 2, SZARRAY_BASE_SIZE, 3, 0x10, 0, GC_OOM, 0, 0, 0 },
    };
#undef ARRAY_SIZE
    RUN(RhpNewArrayFast, true, cases);
}

// Counts below 2^28 take the fast path with 4-byte elements; larger ones go through
// RhpNewArrayFast and the component size in the MethodTable.
void test_new_ptr_array(void)
{
    static const struct alloc cases[] = {
        { "empty", 4, SZARRAY_BASE_SIZE, 0, 0x10, 64, FAST, SZARRAY_BASE_SIZE, 0, 0 },
        { "3 pointers", 4, SZARRAY_BASE_SIZE, 3, 0x10, 64, FAST, SZARRAY_BASE_SIZE + 12, 0, 0 },
        { "3 pointers, fits exactly", 4, SZARRAY_BASE_SIZE, 3, 0x10, SZARRAY_BASE_SIZE + 12, FAST,
          SZARRAY_BASE_SIZE + 12, 0, 0 },
        { "3 pointers, 4 bytes short", 4, SZARRAY_BASE_SIZE, 3, 0x10, SZARRAY_BASE_SIZE + 8, GC_ALLOC, 0, 0, 0 },
        { "2^28 - 1 pointers", 4, SZARRAY_BASE_SIZE, 0x0FFFFFFF, 0x10, 64, GC_ALLOC, 0, 0, 0 },
        { "2^28 pointers", 4, SZARRAY_BASE_SIZE, 0x10000000, 0x10, 64, GC_ALLOC, 0, 0, 0 },
        { "negative count", 4, SZARRAY_BASE_SIZE, UINTPTR_MAX, 0x10, 64, OVERFLOW, 0, 0, 0 },
        { "2^30 pointers", 4, SZARRAY_BASE_SIZE, 0x40000000, 0x10, 64, OOM, 0, 0, 0 },
    };
    RUN(RhpNewPtrArrayFast, true, cases);
}

// Always allocates through RhpGcAlloc, after the same overflow checks.
void test_new_array_align8(void)
{
    static const struct alloc cases[] = {
        { "3 longs", 8, SZARRAY_BASE_SIZE + 4, 3, 0x10, 64, GC_ALLOC, 0, 0, GC_ALLOC_ALIGN8 },
        { "empty", 8, SZARRAY_BASE_SIZE + 4, 0, 0x10, 64, GC_ALLOC, 0, 0, GC_ALLOC_ALIGN8 },
        { "negative count", 8, SZARRAY_BASE_SIZE + 4, UINTPTR_MAX, 0x10, 64, OVERFLOW, 0, 0, 0 },
        { "product above 32 bits", 8, SZARRAY_BASE_SIZE + 4, 0x20000000, 0x10, 64, OOM, 0, 0, 0 },
        { "alignment carries", 2, SZARRAY_BASE_SIZE + 4, 0x7FFFFFFF, 0x10, 64, OOM, 0, 0, 0 },
        { "base size carries", 2, SZARRAY_BASE_SIZE + 4, 0x7FFFFFFE, 0x10, 64, OOM, 0, 0, 0 },
        { "RhpGcAlloc fails", 8, SZARRAY_BASE_SIZE + 4, 3, 0x10, 64, GC_OOM, 0, 0, GC_ALLOC_ALIGN8 },
    };
    RUN(RhpNewArrayFastAlign8, true, cases);
}
