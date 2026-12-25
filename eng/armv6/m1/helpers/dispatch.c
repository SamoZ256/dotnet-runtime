// DispatchResolve.S: RhpInterfaceDispatch and RhpDispatchResolve.
#include "harness.h"

#include <inttypes.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// GenericCache<Key, nint> (CompilerServices/GenericCache.cs) with the Key of
// CachedInterfaceDispatch.cs, as the helpers read it: g_pDispatchCache points to the
// cache, whose first field is the Entry[] table. Element 0 of the table holds the hash
// shift; bucket i is element i + 1.
#define BUCKETS 64
#define HASH_SHIFT 26     // 32 - log2(BUCKETS)
#define BUCKET_SIZE 8     // probes per lookup

struct entry {
    uint32_t version;
    uintptr_t cell, mt;   // Key
    uintptr_t value;
};

static struct {
    uintptr_t mt, length;
    struct entry elements[BUCKETS + 1];
} table;

static struct {
    void *table;
} cache = { &table };

void *g_pDispatchCache = &cache;

struct dispatch_cell {
    uintptr_t mt, code;
};

// Key.GetHashCode and GenericCache.HashToBucket.
static unsigned bucket(uintptr_t cell, uintptr_t mt)
{
    uint32_t hash = (uint32_t)(((cell << 16) | (cell >> 16)) ^ mt);
    return (hash * 2654435769u) >> HASH_SHIFT;
}

// Bucket of the given probe of GenericCache.TryGet's quadratic reprobe sequence.
static unsigned probe(uintptr_t cell, uintptr_t mt, unsigned n)
{
    unsigned index = bucket(cell, mt);
    for (unsigned i = 1; i <= n; i++)
        index = (index + i) & (BUCKETS - 1);
    return index;
}

static void reset_table(void)
{
    memset(&table, 0, sizeof(table));
    table.mt = 0x7AB1E000;
    table.length = BUCKETS + 1;
    table.elements[0].version = HASH_SHIFT;
}

static void set_entry(unsigned index, uint32_t version, uintptr_t cell, uintptr_t mt, uintptr_t value)
{
    struct entry *e = &table.elements[index + 1];
    e->version = version;
    e->cell = cell;
    e->mt = mt;
    e->value = value;
}

#define MT_A 0x0A0A0A00u
#define MT_B 0x0B0B0B00u
#define MT_C 0x0C0C0C00u
#define ARG1 0x11111111u
#define ARG2 0x22222222u
#define ARG3 0x33333333u

// The dispatch targets return their id.
#define TARGET_A 0x7A26E70Au
#define TARGET_B 0x7A26E70Bu

static struct {
    unsigned calls;
    uintptr_t id, r[4], return_address;
} target;

static uintptr_t record_target(uintptr_t id, uintptr_t r0, uintptr_t r1, uintptr_t r2, uintptr_t r3,
                               uintptr_t return_address)
{
    target.calls++;
    target.id = id;
    target.r[0] = r0;
    target.r[1] = r1;
    target.r[2] = r2;
    target.r[3] = r3;
    target.return_address = return_address;
    return id;
}

static __attribute__((noinline)) uintptr_t target_a(uintptr_t r0, uintptr_t r1, uintptr_t r2, uintptr_t r3)
{
    return record_target(TARGET_A, r0, r1, r2, r3, (uintptr_t)__builtin_return_address(0));
}

static __attribute__((noinline)) uintptr_t target_b(uintptr_t r0, uintptr_t r1, uintptr_t r2, uintptr_t r3)
{
    return record_target(TARGET_B, r0, r1, r2, r3, (uintptr_t)__builtin_return_address(0));
}

#define RESOLVED 0x2E501FE0u

static struct {
    unsigned calls;
    uintptr_t r0, r1, return_address;
} resolver;
static jmp_buf *resolve_return;

// After RhpCidResolve returns, RhpInterfaceDispatchSlow sets the Thumb bit on the target
// address, which depends on the instruction set of managed code, so the check ends at
// the call: invoke_dispatch returns false, and a call outside it ends the test.
_Noreturn void RhpCidResolve(uintptr_t object, uintptr_t cell)
{
    resolver.calls++;
    resolver.r0 = object;
    resolver.r1 = cell;
    resolver.return_address = (uintptr_t)__builtin_return_address(0);
    if (resolve_return == NULL) {
        fail("unexpected RhpCidResolve(0x%08" PRIxPTR ", 0x%08" PRIxPTR ") returning to 0x%08" PRIxPTR,
             object, cell, resolver.return_address);
        exit(1);
    }
    longjmp(*resolve_return, 1);
}

// Returns false if the helper reached RhpCidResolve, which leaves c without results.
static bool invoke_dispatch(struct call *c)
{
    jmp_buf resolved;
    resolve_return = &resolved;
    if (setjmp(resolved) != 0) {
        resolve_return = NULL;
        return false;
    }
    harness_invoke(c);
    resolve_return = NULL;
    return true;
}

uintptr_t RhpResolveInterfaceMethod(uintptr_t object, uintptr_t cell)
{
    resolver.calls++;
    resolver.r0 = object;
    resolver.r1 = cell;
    resolver.return_address = (uintptr_t)__builtin_return_address(0);
    return RESOLVED;
}

static void dispatch(const char *what, uintptr_t mt, struct dispatch_cell *cell, uintptr_t expected_target)
{
    uintptr_t object[2] = { mt, 0 };
    struct call c;
    memset(&target, 0, sizeof(target));
    memset(&resolver, 0, sizeof(resolver));
    call_init(&c, RhpInterfaceDispatch, (uintptr_t)object, ARG1, ARG2, ARG3);
    c.r12 = (uintptr_t)cell;
    if (!invoke_dispatch(&c)) {
        fail("%s: RhpCidResolve(0x%08" PRIxPTR ", 0x%08" PRIxPTR ") instead of the target", what, resolver.r0,
             resolver.r1);
        return;
    }
    check_eq(target.calls, 1, "%s: target calls", what);
    check_eq(target.id, expected_target, "%s: target", what);
    check_eq(target.r[0], (uintptr_t)object, "%s: r0 at the target", what);
    check_eq(target.r[1], ARG1, "%s: r1 at the target", what);
    check_eq(target.r[2], ARG2, "%s: r2 at the target", what);
    check_eq(target.r[3], ARG3, "%s: r3 at the target", what);
    check_eq(target.return_address, return_address(), "%s: lr at the target", what);
    check_eq(c.result[0], expected_target, "%s: result", what);
    check_abi(&c, 0, what);
}

// The cached target is entered with the caller's arguments, stack and return address.
void test_interface_dispatch(void)
{
    struct dispatch_cell cell = { MT_A, (uintptr_t)target_a };
    uintptr_t c = (uintptr_t)&cell;

    reset_table();
    dispatch("monomorphic cell", MT_A, &cell, TARGET_A);

    set_entry(probe(c, MT_B, 0), 2, c, MT_B, (uintptr_t)target_b);
    dispatch("cache hit, first probe", MT_B, &cell, TARGET_B);

    // Earlier probes hold other keys: same cell, same type, and neither.
    reset_table();
    for (unsigned n = 0; n < BUCKET_SIZE - 1; n++) {
        set_entry(probe(c, MT_B, n), 2 + 2 * n, n % 3 == 0 ? c : c + 8, n % 3 == 1 ? MT_B : MT_C,
                  (uintptr_t)target_a);
    }
    set_entry(probe(c, MT_B, BUCKET_SIZE - 1), 2, c, MT_B, (uintptr_t)target_b);
    dispatch("cache hit, last probe", MT_B, &cell, TARGET_B);
}

static void expect_miss(const char *what, uintptr_t mt, struct dispatch_cell *cell)
{
    uintptr_t object[2] = { mt, 0 };
    struct call c;
    memset(&target, 0, sizeof(target));
    memset(&resolver, 0, sizeof(resolver));
    call_init(&c, RhpInterfaceDispatch, (uintptr_t)object, ARG1, ARG2, ARG3);
    c.r12 = (uintptr_t)cell;
    invoke_dispatch(&c);
    check_eq(target.calls, 0, "%s: target calls", what);
    check_eq(resolver.calls, 1, "%s: RhpCidResolve calls", what);
    check_eq(resolver.r0, (uintptr_t)object, "%s: RhpCidResolve object", what);
    check_eq(resolver.r1, (uintptr_t)cell, "%s: RhpCidResolve cell", what);
    check_eq(resolver.return_address & ~1u, (uintptr_t)ReturnFromInterfaceDispatchSlow,
             "%s: RhpCidResolve return address", what);
    check_eq(resolver.return_address & 1u, THUMB_BIT, "%s: RhpCidResolve return state", what);
}

// A miss goes to RhpInterfaceDispatchSlow, which calls RhpCidResolve(object, cell) from
// the ReturnFromInterfaceDispatchSlow call site the stack walker recognizes.
void test_interface_dispatch_miss(void)
{
    struct dispatch_cell cell = { MT_A, (uintptr_t)target_a };
    uintptr_t c = (uintptr_t)&cell;

    reset_table();
    expect_miss("empty cache", MT_B, &cell);

    set_entry(probe(c, MT_B, 0), 3, c, MT_B, (uintptr_t)target_b);
    expect_miss("entry being written (odd version)", MT_B, &cell);

    // A free bucket ends the probe sequence even if a later probe would match.
    reset_table();
    set_entry(probe(c, MT_B, 0), 0, c + 8, MT_B, (uintptr_t)target_a);
    set_entry(probe(c, MT_B, 1), 2, c, MT_B, (uintptr_t)target_b);
    expect_miss("match after a free bucket", MT_B, &cell);

    reset_table();
    for (unsigned n = 0; n < BUCKET_SIZE; n++)
        set_entry(probe(c, MT_B, n), 2, c, MT_C, (uintptr_t)target_a);
    set_entry(probe(c, MT_B, BUCKET_SIZE), 2, c, MT_B, (uintptr_t)target_b);
    expect_miss("match after the last probe", MT_B, &cell);
}

// RhpDispatchResolve returns the target instead of calling it, and tail-calls
// RhpResolveInterfaceMethod on a miss of the cell.
void test_dispatch_resolve(void)
{
    static const struct {
        const char *what;
        uintptr_t mt;
        bool hit;
    } cases[] = {
        { "RhpDispatchResolve, cell hit", MT_A, true },
        { "RhpDispatchResolve, cell miss", MT_B, false },
    };
    // Odd, to show that the code address is returned as stored.
    struct dispatch_cell cell = { MT_A, 0x12345679u };
    struct call c;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        const char *what = cases[i].what;
        uintptr_t object[2] = { cases[i].mt, 0 };
        memset(&resolver, 0, sizeof(resolver));
        call_init(&c, RhpDispatchResolve, (uintptr_t)object, (uintptr_t)&cell, 0, 0);
        harness_invoke(&c);
        check_eq(resolver.calls, !cases[i].hit, "%s: RhpResolveInterfaceMethod calls", what);
        if (cases[i].hit) {
            check_eq(c.result[0], cell.code, "%s: result", what);
        } else {
            check_eq(resolver.r0, (uintptr_t)object, "%s: RhpResolveInterfaceMethod object", what);
            check_eq(resolver.r1, (uintptr_t)&cell, "%s: RhpResolveInterfaceMethod cell", what);
            check_eq(resolver.return_address, return_address(), "%s: RhpResolveInterfaceMethod return address", what);
            check_eq(c.result[0], RESOLVED, "%s: result", what);
        }
        check_abi(&c, 0, what);
    }
}

// EHHelpers.cpp: a NULL 'this' faults at the AV location with the return address in lr;
// RhpInterfaceDispatch has pushed r1 and r2, which UnwindSimpleHelperToCaller pops.
void test_dispatch_null(void)
{
    static const struct {
        const char *name;
        void (*fn)(void);
        const char *av_location;
        uintptr_t pushed;
    } helpers[] = {
        { "RhpInterfaceDispatch", RhpInterfaceDispatch, RhpInterfaceDispatchAVLocation, 8 },
        { "RhpDispatchResolve", RhpDispatchResolve, RhpDispatchResolveAVLocation, 0 },
    };
    struct dispatch_cell cell = { MT_A, (uintptr_t)target_a };
    struct call c;
    struct fault f;
    reset_table();
    for (size_t i = 0; i < sizeof(helpers) / sizeof(helpers[0]); i++) {
        const char *name = helpers[i].name;
        memset(&target, 0, sizeof(target));
        call_init(&c, helpers[i].fn, 0, (uintptr_t)&cell, ARG2, ARG3);
        c.r12 = (uintptr_t)&cell;
        invoke_expecting_fault(&c, helpers[i].pushed, &f);
        check_eq(f.count, 1, "%s: faults", name);
        check_eq(f.addr, 0, "%s: fault address", name);
        check_eq(f.pc, (uintptr_t)helpers[i].av_location, "%s: pc at the fault", name);
        check_eq(f.lr, return_address(), "%s: lr at the fault", name);
        check_eq(f.sp, c.sp_at_call - helpers[i].pushed, "%s: sp at the fault", name);
        check_eq(f.cpsr & CPSR_T, THUMB_BIT ? CPSR_T : 0, "%s: Thumb state at the fault", name);
        check_eq(target.calls, 0, "%s: target calls", name);
        check_abi(&c, 0, name);
    }
}
