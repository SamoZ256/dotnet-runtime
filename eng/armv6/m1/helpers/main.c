// Checks the NativeAOT runtime's ARM assembly helpers, linked from the real archive
// members, for exact results. Each test runs in its own process:
//
//   harness --list    list the tests
//   harness TEST      run one test; the last line printed is "PASS TEST" or "FAIL TEST"
#include "harness.h"

#include <inttypes.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

__thread uint8_t tls_CurrentThread[THREAD_SIZE] __attribute__((aligned(8)));

// Referenced by the helpers' unwind tables. Nothing unwinds through them here.
void __aeabi_unwind_cpp_pr0(void) { abort(); }
void __aeabi_unwind_cpp_pr1(void) { abort(); }

static const struct test {
    const char *name;
    void (*run)(void);
} tests[] = {
    { "isa-state", test_isa_state },
    { "assign-ref", test_assign_ref },
    { "checked-assign-ref", test_checked_assign_ref },
    { "checked-lock-cmpxchg", test_checked_lock_cmpxchg },
    { "checked-xchg", test_checked_xchg },
    { "write-watch", test_write_watch },
    { "barrier-null", test_barrier_null },
    { "gc-poll", test_gc_poll },
    { "stack-probe", test_stack_probe },
    { "pinvoke", test_pinvoke },
    { "pinvoke-return", test_pinvoke_return },
    { "threads", test_threads },
    { "new-fast", test_new_fast },
    { "new-fast-align8", test_new_fast_align8 },
    { "new-fast-misalign", test_new_fast_misalign },
    { "new-finalizable", test_new_finalizable },
    { "new-string", test_new_string },
    { "new-array", test_new_array },
    { "new-ptr-array", test_new_ptr_array },
    { "new-array-align8", test_new_array_align8 },
    { "dispatch-resolve", test_dispatch_resolve },
    { "interface-dispatch", test_interface_dispatch },
    { "interface-dispatch-miss", test_interface_dispatch_miss },
    { "dispatch-null", test_dispatch_null },
    { "code-target", test_code_target },
};

static unsigned checks, failures;

static void vreport(const char *format, va_list args)
{
    failures++;
    printf("  ");
    vprintf(format, args);
}

void check_eq(uintptr_t actual, uintptr_t expected, const char *format, ...)
{
    va_list args;
    checks++;
    if (actual == expected)
        return;
    va_start(args, format);
    vreport(format, args);
    va_end(args);
    printf(": expected 0x%08" PRIxPTR ", got 0x%08" PRIxPTR "\n", expected, actual);
}

void fail(const char *format, ...)
{
    va_list args;
    checks++;
    va_start(args, format);
    vreport(format, args);
    va_end(args);
    putchar('\n');
}

void check_mem(const void *actual, const void *expected, size_t size, const char *format, ...)
{
    const uint8_t *a = actual, *e = expected;
    size_t first = size, differing = 0;
    va_list args;
    checks++;
    for (size_t i = 0; i < size; i++) {
        if (a[i] != e[i]) {
            if (first == size)
                first = i;
            differing++;
        }
    }
    if (differing == 0)
        return;
    va_start(args, format);
    vreport(format, args);
    va_end(args);
    printf(": %zu bytes differ, first at offset 0x%zx: expected 0x%02x, got 0x%02x\n",
           differing, first, e[first], a[first]);
}

void check_abi(const struct call *c, unsigned clobbered, const char *what)
{
    check_eq(c->sp_after, c->sp_at_call, "%s: sp after return", what);
    for (unsigned reg = 4; reg <= 11; reg++) {
        if ((clobbered & CLOBBERS(reg)) == 0)
            check_eq(c->callee_out[reg - 4], c->callee_in[reg - 4], "%s: r%u after return", what, reg);
    }
}

void call_init(struct call *c, void (*fn)(void), uintptr_t r0, uintptr_t r1, uintptr_t r2, uintptr_t r3)
{
    memset(c, 0, sizeof(*c));
    c->fn = (uintptr_t)fn;
    c->r[0] = r0;
    c->r[1] = r1;
    c->r[2] = r2;
    c->r[3] = r3;
    for (unsigned i = 0; i < 8; i++)
        c->callee_in[i] = 0xCA11E000u + i + 4;
}

uintptr_t return_address(void)
{
    return (uintptr_t)harness_invoke_return | THUMB_BIT;
}

bool (*segv_hook)(const siginfo_t *info, mcontext_t *mc);

static void on_segv(int sig, siginfo_t *info, void *context)
{
    mcontext_t *mc = &((ucontext_t *)context)->uc_mcontext;
    char message[160];
    if (segv_hook != NULL && segv_hook(info, mc))
        return;
    int length = snprintf(message, sizeof(message),
                          "  unexpected SIGSEGV: address 0x%08" PRIxPTR ", pc 0x%08lx, lr 0x%08lx\n",
                          (uintptr_t)info->si_addr, mc->arm_pc, mc->arm_lr);
    ssize_t written = write(STDOUT_FILENO, message, (size_t)length);
    (void)written;
    // The fault repeats and ends the process.
    signal(sig, SIG_DFL);
}

static struct fault *pending_fault;
static uintptr_t pending_sp_adjust;

static bool redirect_to_caller(const siginfo_t *info, mcontext_t *mc)
{
    struct fault *f = pending_fault;
    if (f == NULL || f->count++ != 0)
        return false;
    f->addr = (uintptr_t)info->si_addr;
    f->pc = mc->arm_pc;
    f->lr = mc->arm_lr;
    f->sp = mc->arm_sp;
    f->cpsr = mc->arm_cpsr;
    // Like the runtime, resume in the current instruction set state.
    mc->arm_pc = mc->arm_lr & ~1ul;
    mc->arm_sp += pending_sp_adjust;
    return true;
}

void invoke_expecting_fault(struct call *c, uintptr_t sp_adjust, struct fault *fault)
{
    memset(fault, 0, sizeof(*fault));
    pending_fault = fault;
    pending_sp_adjust = sp_adjust;
    segv_hook = redirect_to_caller;
    harness_invoke(c);
    segv_hook = NULL;
    pending_fault = NULL;
}

// Entry points carry the Thumb bit only in a Thumb-2 build. The labels the runtime
// compares with faulting PCs and canonical return addresses never carry it.
void test_isa_state(void)
{
    static const struct { const char *name; void (*fn)(void); } entries[] = {
        { "RhpAssignRef", RhpAssignRef },
        { "RhpCheckedAssignRef", RhpCheckedAssignRef },
        { "RhpCheckedLockCmpXchg", RhpCheckedLockCmpXchg },
        { "RhpCheckedXchg", RhpCheckedXchg },
        { "RhpGcPoll", RhpGcPoll },
        { "RhpStackProbe", RhpStackProbe },
        { "RhpPInvoke", RhpPInvoke },
        { "RhpPInvokeReturn", RhpPInvokeReturn },
        { "RhpNewFast", RhpNewFast },
        { "RhpNewFastAlign8", RhpNewFastAlign8 },
        { "RhpNewFastMisalign", RhpNewFastMisalign },
        { "RhpNewFinalizable", RhpNewFinalizable },
        { "RhpNewFinalizableAlign8", RhpNewFinalizableAlign8 },
        { "RhNewString", RhNewString },
        { "RhpNewArrayFast", RhpNewArrayFast },
        { "RhpNewPtrArrayFast", RhpNewPtrArrayFast },
        { "RhpNewArrayFastAlign8", RhpNewArrayFastAlign8 },
        { "RhpInterfaceDispatch", RhpInterfaceDispatch },
        { "RhpDispatchResolve", RhpDispatchResolve },
    };
    static const struct { const char *name; const char *label; } labels[] = {
        { "RhpAssignRefAVLocation", RhpAssignRefAVLocation },
        { "RhpCheckedAssignRefAVLocation", RhpCheckedAssignRefAVLocation },
        { "RhpInterfaceDispatchAVLocation", RhpInterfaceDispatchAVLocation },
        { "RhpDispatchResolveAVLocation", RhpDispatchResolveAVLocation },
        { "ReturnFromInterfaceDispatchSlow", ReturnFromInterfaceDispatchSlow },
    };
    for (size_t i = 0; i < sizeof(entries) / sizeof(entries[0]); i++)
        check_eq((uintptr_t)entries[i].fn & 1, THUMB_BIT, "%s: Thumb bit", entries[i].name);
    for (size_t i = 0; i < sizeof(labels) / sizeof(labels[0]); i++)
        check_eq((uintptr_t)labels[i].label & 1, 0, "%s: Thumb bit", labels[i].name);
    check_eq((uintptr_t)RhpAssignRefr1, (uintptr_t)RhpAssignRef, "RhpAssignRefr1");
    check_eq((uintptr_t)RhpCheckedAssignRefr1, (uintptr_t)RhpCheckedAssignRef, "RhpCheckedAssignRefr1");
}

int main(int argc, char **argv)
{
    static uint8_t altstack[0x10000];
    const size_t count = sizeof(tests) / sizeof(tests[0]);
    const struct test *test = NULL;
    stack_t ss = { .ss_sp = altstack, .ss_size = sizeof(altstack) };
    struct sigaction sa = { .sa_sigaction = on_segv, .sa_flags = SA_SIGINFO | SA_ONSTACK };

    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc == 2 && strcmp(argv[1], "--list") == 0) {
        for (size_t i = 0; i < count; i++)
            puts(tests[i].name);
        return 0;
    }
    for (size_t i = 0; argc == 2 && i < count; i++) {
        if (strcmp(argv[1], tests[i].name) == 0)
            test = &tests[i];
    }
    if (test == NULL) {
        fprintf(stderr, "Usage: %s --list | TEST\n", argv[0]);
        return 2;
    }
    if (sigaltstack(&ss, NULL) != 0 || sigaction(SIGSEGV, &sa, NULL) != 0) {
        perror("SIGSEGV handler");
        return 2;
    }
    test->run();
    if (failures != 0) {
        printf("FAIL %s (%u of %u checks)\n", test->name, failures, checks);
        return 1;
    }
    printf("PASS %s (%u checks)\n", test->name, checks);
    return 0;
}
