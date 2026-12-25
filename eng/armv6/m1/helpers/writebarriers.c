// WriteBarriers.S: RhpAssignRef, RhpCheckedAssignRef, RhpCheckedLockCmpXchg and
// RhpCheckedXchg.
#include "harness.h"

#include <stdio.h>
#include <string.h>

uint32_t *g_card_table;
uint8_t *g_ephemeral_low;
uint8_t *g_ephemeral_high;
uint8_t *g_lowest_address;
uint8_t *g_highest_address;
uint8_t *g_write_watch_table;

// SOFTWARE_WRITE_WATCH_AddressToTableByteIndexShift in gc/gcinterface.h.
#define WRITE_WATCH_SHIFT 12
#define HEAP_SIZE 0x4000u
#define GUARD 16
#define EPHEMERAL_LOW 0x50000000u
#define EPHEMERAL_HIGH 0x50100000u

// A fake GC heap with its card and write watch tables. The tables are biased like the
// GC's, so that the first card and write watch byte of the heap are the first bytes
// after a guard area, and an entry marked for the wrong address shows up as a
// difference. g_lowest_address and g_highest_address cover only the middle of the heap,
// so that stores outside that range still map into the tables.
static struct heap_state {
    uint8_t heap[HEAP_SIZE];
    uint8_t cards[GUARD + (HEAP_SIZE >> LOG2_CLUMP_SIZE) + GUARD];
    uint8_t watch[GUARD + (HEAP_SIZE >> WRITE_WATCH_SHIFT) + GUARD];
} actual __attribute__((aligned(PAGE_SIZE))), expected;

static uintptr_t heap(size_t offset)
{
    return (uintptr_t)actual.heap + offset;
}

static void reset(bool write_watch_table)
{
    memset(actual.heap, 0x5A, sizeof(actual.heap));
    memset(actual.cards, 0, sizeof(actual.cards));
    memset(actual.watch, 0, sizeof(actual.watch));
    g_card_table = (uint32_t *)((uintptr_t)actual.cards + GUARD - (heap(0) >> LOG2_CLUMP_SIZE));
    g_write_watch_table = write_watch_table
        ? (uint8_t *)((uintptr_t)actual.watch + GUARD - (heap(0) >> WRITE_WATCH_SHIFT))
        : NULL;
    g_lowest_address = (uint8_t *)heap(0x1000);
    g_highest_address = (uint8_t *)heap(0x3000);
    g_ephemeral_low = (uint8_t *)EPHEMERAL_LOW;
    g_ephemeral_high = (uint8_t *)EPHEMERAL_HIGH;
    expected = actual;
}

static void set_word(size_t offset, uintptr_t value)
{
    memcpy(&actual.heap[offset], &value, sizeof(value));
    memcpy(&expected.heap[offset], &value, sizeof(value));
}

// What the GC expects from a barrier that stores ref at dst: InlineCheckedWriteBarrier
// and InlineWriteBarrier in nativeaot/Runtime/GCMemoryHelpers.inl for the card table, and
// SoftwareWriteWatch::SetDirty for the write watch table. The unchecked barrier does not
// test the heap range. HARNESS_WRITE_WATCH is set when the barriers were built with
// FEATURE_USE_SOFTWARE_WRITE_WATCH_FOR_GC_HEAP, which makes them use g_write_watch_table.
static void expect_store(size_t offset, uintptr_t ref, bool checked)
{
    uintptr_t dst = heap(offset);
    memcpy(&expected.heap[offset], &ref, sizeof(ref));
    if (checked && (dst < (uintptr_t)g_lowest_address || dst >= (uintptr_t)g_highest_address))
        return;
    if (HARNESS_WRITE_WATCH && g_write_watch_table != NULL)
        expected.watch[GUARD + (offset >> WRITE_WATCH_SHIFT)] = 0xFF;
    if (ref >= EPHEMERAL_LOW && ref < EPHEMERAL_HIGH)
        expected.cards[GUARD + (offset >> LOG2_CLUMP_SIZE)] = 0xFF;
}

static void check_heap(const char *what)
{
    check_mem(actual.heap, expected.heap, sizeof(actual.heap), "%s: heap", what);
    check_mem(actual.cards, expected.cards, sizeof(actual.cards), "%s: card table", what);
    check_mem(actual.watch, expected.watch, sizeof(actual.watch), "%s: write watch table", what);
}

static const struct store {
    const char *what;
    size_t offset;
    uintptr_t ref;
} stores[] = {
    { "ref at g_ephemeral_low", 0x1404, EPHEMERAL_LOW },
    { "ref below g_ephemeral_high", 0x1408, EPHEMERAL_HIGH - 1 },
    { "ref at g_ephemeral_high", 0x1800, EPHEMERAL_HIGH },
    { "ref below g_ephemeral_low", 0x1c00, EPHEMERAL_LOW - 1 },
    { "null ref", 0x2000, 0 },
    { "dst at g_lowest_address", 0x1000, EPHEMERAL_LOW + 0x40 },
    { "dst below g_highest_address", 0x2ffc, EPHEMERAL_LOW + 0x80 },
    { "dst below g_lowest_address", 0x0ffc, EPHEMERAL_LOW + 0xc0 },
    { "dst at g_highest_address", 0x3000, EPHEMERAL_LOW + 0x100 },
    { "dst at the end of the heap", HEAP_SIZE - 4, EPHEMERAL_LOW + 0x140 },
};

static void run_stores(void (*barrier)(void), const char *name, bool checked)
{
    char what[96];
    struct call c;
    for (size_t i = 0; i < sizeof(stores) / sizeof(stores[0]); i++) {
        snprintf(what, sizeof(what), "%s, %s", name, stores[i].what);
        reset(true);
        call_init(&c, barrier, heap(stores[i].offset), stores[i].ref, 0, 0);
        expect_store(stores[i].offset, stores[i].ref, checked);
        harness_invoke(&c);
        check_abi(&c, 0, what);
        check_heap(what);
    }

    // A marked card stays marked whatever the reference.
    static const uintptr_t refs[] = { EPHEMERAL_LOW, EPHEMERAL_LOW - 4 };
    for (size_t i = 0; i < sizeof(refs) / sizeof(refs[0]); i++) {
        snprintf(what, sizeof(what), "%s, card already marked, ref 0x%08x", name, (unsigned)refs[i]);
        reset(true);
        actual.cards[GUARD + (0x1404 >> LOG2_CLUMP_SIZE)] = 0xFF;
        expected = actual;
        call_init(&c, barrier, heap(0x1404), refs[i], 0, 0);
        expect_store(0x1404, refs[i], checked);
        harness_invoke(&c);
        check_heap(what);
    }
}

void test_assign_ref(void)
{
    run_stores(RhpAssignRef, "RhpAssignRef", false);
}

void test_checked_assign_ref(void)
{
    run_stores(RhpCheckedAssignRef, "RhpCheckedAssignRef", true);
}

void test_checked_lock_cmpxchg(void)
{
    static const struct {
        const char *what;
        size_t offset;
        uintptr_t old, value, comparand;
    } cases[] = {
        { "match, ephemeral", 0x1404, 0x11111110, EPHEMERAL_LOW, 0x11111110 },
        { "match, not ephemeral", 0x1804, 0x11111110, EPHEMERAL_HIGH, 0x11111110 },
        { "match, dst outside the heap", 0x0ffc, 0x11111110, EPHEMERAL_LOW, 0x11111110 },
        { "match, null value", 0x1c04, 0x11111110, 0, 0x11111110 },
        { "mismatch", 0x1404, 0x11111110, EPHEMERAL_LOW, 0x22222220 },
        { "mismatch, comparand equals value", 0x1404, 0x11111110, EPHEMERAL_LOW, EPHEMERAL_LOW },
    };
    char what[96];
    struct call c;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        snprintf(what, sizeof(what), "RhpCheckedLockCmpXchg, %s", cases[i].what);
        reset(true);
        set_word(cases[i].offset, cases[i].old);
        call_init(&c, RhpCheckedLockCmpXchg, heap(cases[i].offset), cases[i].value, cases[i].comparand, 0);
        if (cases[i].old == cases[i].comparand)
            expect_store(cases[i].offset, cases[i].value, true);
        harness_invoke(&c);
        check_eq(c.result[0], cases[i].old, "%s: returned value", what);
        check_abi(&c, 0, what);
        check_heap(what);
    }
}

void test_checked_xchg(void)
{
    static const struct {
        const char *what;
        size_t offset;
        uintptr_t old, value;
    } cases[] = {
        { "ephemeral", 0x1404, 0x11111110, EPHEMERAL_LOW },
        { "not ephemeral", 0x1804, 0x11111110, EPHEMERAL_LOW - 4 },
        { "dst outside the heap", 0x3004, 0x11111110, EPHEMERAL_LOW },
        { "same value", 0x1c04, EPHEMERAL_LOW, EPHEMERAL_LOW },
    };
    char what[96];
    struct call c;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        snprintf(what, sizeof(what), "RhpCheckedXchg, %s", cases[i].what);
        reset(true);
        set_word(cases[i].offset, cases[i].old);
        call_init(&c, RhpCheckedXchg, heap(cases[i].offset), cases[i].value, 0, 0);
        expect_store(cases[i].offset, cases[i].value, true);
        harness_invoke(&c);
        check_eq(c.result[0], cases[i].old, "%s: returned value", what);
        check_abi(&c, 0, what);
        check_heap(what);
    }
}

// Every barrier updates the write watch table if the build has software write watch
// and the table exists, and leaves it alone otherwise.
void test_write_watch(void)
{
    static const struct {
        const char *name;
        void (*fn)(void);
    } barriers[] = {
        { "RhpAssignRef", RhpAssignRef },
        { "RhpCheckedAssignRef", RhpCheckedAssignRef },
        { "RhpCheckedLockCmpXchg", RhpCheckedLockCmpXchg },
        { "RhpCheckedXchg", RhpCheckedXchg },
    };
    char what[96];
    struct call c;
    for (size_t i = 0; i < sizeof(barriers) / sizeof(barriers[0]); i++) {
        for (int table = 0; table <= 1; table++) {
            snprintf(what, sizeof(what), "%s, %s write watch table", barriers[i].name, table ? "with" : "without");
            reset(table);
            set_word(0x2404, 0);
            call_init(&c, barriers[i].fn, heap(0x2404), EPHEMERAL_LOW - 4, 0, 0);
            expect_store(0x2404, EPHEMERAL_LOW - 4, true);
            harness_invoke(&c);
            check_heap(what);
        }
    }
}

// EHHelpers.cpp: InWriteBarrierHelper expects a NULL destination to fault exactly at the
// AV location, and UnwindSimpleHelperToCaller expects nothing pushed and the return
// address in lr.
void test_barrier_null(void)
{
    static const struct {
        const char *name;
        void (*fn)(void);
        const char *av_location;
    } barriers[] = {
        { "RhpAssignRef", RhpAssignRef, RhpAssignRefAVLocation },
        { "RhpCheckedAssignRef", RhpCheckedAssignRef, RhpCheckedAssignRefAVLocation },
    };
    struct call c;
    struct fault f;
    for (size_t i = 0; i < sizeof(barriers) / sizeof(barriers[0]); i++) {
        const char *name = barriers[i].name;
        reset(true);
        call_init(&c, barriers[i].fn, 0, EPHEMERAL_LOW, 0, 0);
        invoke_expecting_fault(&c, 0, &f);
        check_eq(f.count, 1, "%s: faults", name);
        check_eq(f.addr, 0, "%s: fault address", name);
        check_eq(f.pc, (uintptr_t)barriers[i].av_location, "%s: pc at the fault", name);
        check_eq(f.lr, return_address(), "%s: lr at the fault", name);
        check_eq(f.sp, c.sp_at_call, "%s: sp at the fault", name);
        check_eq(f.cpsr & CPSR_T, THUMB_BIT ? CPSR_T : 0, "%s: Thumb state at the fault", name);
        check_abi(&c, 0, name);
        check_heap(name);
    }
}
