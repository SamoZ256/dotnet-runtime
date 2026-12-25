// MiscStubs.S: RhpGcPoll and RhpStackProbe.
#include "harness.h"

#include <stdio.h>
#include <sys/mman.h>

volatile uint32_t RhpTrapThreads;

static unsigned rare_calls;
static uintptr_t rare_return_address;

void RhpGcPollRare(void)
{
    rare_calls++;
    rare_return_address = (uintptr_t)__builtin_return_address(0);
}

// The rare path is a tail call, so RhpGcPollRare returns straight to the caller.
void test_gc_poll(void)
{
    char what[48];
    struct call c;
    for (uint32_t trap = 0; trap <= 1; trap++) {
        snprintf(what, sizeof(what), "RhpGcPoll, RhpTrapThreads %u", (unsigned)trap);
        RhpTrapThreads = trap;
        rare_calls = 0;
        rare_return_address = 0;
        call_init(&c, RhpGcPoll, 0, 0, 0, 0);
        harness_invoke(&c);
        check_eq(rare_calls, trap, "%s: RhpGcPollRare calls", what);
        if (trap != 0)
            check_eq(rare_return_address, return_address(), "%s: RhpGcPollRare return address", what);
        check_abi(&c, 0, what);
    }
    RhpTrapThreads = 0;
}

// RhpStackProbe runs on a stack whose pages below the top one are inaccessible. Each
// first touch of a page faults once; the handler records the page and makes it
// accessible, so the recorded pages are exactly the probed ones, in order.
#define PROBE_PAGES 8

static uintptr_t probe_stack;
static uintptr_t probed[PROBE_PAGES];
static unsigned probes;

static bool record_probe(const siginfo_t *info, mcontext_t *mc)
{
    uintptr_t page = (uintptr_t)info->si_addr & ~(uintptr_t)(PAGE_SIZE - 1);
    (void)mc;
    if (page < probe_stack || page >= probe_stack + (PROBE_PAGES - 1) * PAGE_SIZE || probes == PROBE_PAGES)
        return false;
    probed[probes++] = page;
    return mprotect((void *)page, PAGE_SIZE, PROT_READ | PROT_WRITE) == 0;
}

// On entry r4 is the lowest address of the new frame and sp points into the last probed
// page. The helper must touch every page below sp's page down to the one containing r4,
// and at least one, preserve r4 and r7, and may clobber r5.
void test_stack_probe(void)
{
    static const struct {
        const char *what;
        uintptr_t sp;      // offset of sp from the top page
        intptr_t target;   // offset of r4 from the top page
        unsigned pages;
    } cases[] = {
        { "target in sp's page", PAGE_SIZE, 0x100, 1 },
        { "target one page down", PAGE_SIZE, -0x800, 1 },
        { "target three pages down", PAGE_SIZE, -3 * (intptr_t)PAGE_SIZE + 0x800, 3 },
        { "target at a page start", PAGE_SIZE, -3 * (intptr_t)PAGE_SIZE, 3 },
        { "target just below a page start", PAGE_SIZE, -3 * (intptr_t)PAGE_SIZE - 4, 4 },
        { "sp in the middle of its page", 0x808, -5 * (intptr_t)PAGE_SIZE + 0x10, 5 },
    };
    char what[64];
    struct call c;
    void *stack = mmap(NULL, PROBE_PAGES * PAGE_SIZE, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (stack == MAP_FAILED) {
        fail("cannot map the probed stack");
        return;
    }
    probe_stack = (uintptr_t)stack;
    uintptr_t top = probe_stack + (PROBE_PAGES - 1) * PAGE_SIZE;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        snprintf(what, sizeof(what), "RhpStackProbe, %s", cases[i].what);
        mprotect(stack, (PROBE_PAGES - 1) * PAGE_SIZE, PROT_NONE);
        mprotect((void *)top, PAGE_SIZE, PROT_READ | PROT_WRITE);
        probes = 0;
        call_init(&c, RhpStackProbe, 0, 0, 0, 0);
        c.sp = top + cases[i].sp;
        c.callee_in[0] = top + cases[i].target;
        segv_hook = record_probe;
        harness_invoke(&c);
        segv_hook = NULL;
        check_eq(probes, cases[i].pages, "%s: pages probed", what);
        for (unsigned page = 0; page < probes && page < cases[i].pages; page++)
            check_eq(probed[page], top - (page + 1) * PAGE_SIZE, "%s: probe %u", what, page);
        check_abi(&c, CLOBBERS(5), what);
    }
    munmap(stack, PROBE_PAGES * PAGE_SIZE);
}
