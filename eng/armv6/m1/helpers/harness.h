#ifndef HARNESS_H
#define HARNESS_H

// Layout of struct call, shared with shim.S.
#define CALL_FN         0
#define CALL_R0         4
#define CALL_R12        20
#define CALL_SP         24
#define CALL_CALLEE_IN  28
#define CALL_CALLEE_OUT 60
#define CALL_RESULT     92
#define CALL_SP_AT_CALL 100
#define CALL_SP_AFTER   104
#define CALL_SAVED_SP   108

#ifndef __ASSEMBLER__

#include <signal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <ucontext.h>

#include <AsmOffsets.inc>

// One call of a helper through harness_invoke, which sets registers C cannot (r12 and
// r4 are inputs of some helpers) and records whether the helper preserved r4-r11 and
// balanced the stack.
struct call {
    uintptr_t fn;
    uintptr_t r[4];
    uintptr_t r12;
    uintptr_t sp;             // stack to switch to before the call, or 0
    uintptr_t callee_in[8];   // r4-r11 at the call
    uintptr_t callee_out[8];  // r4-r11 after the return
    uintptr_t result[2];      // r0 and r1 after the return
    uintptr_t sp_at_call;
    uintptr_t sp_after;
    uintptr_t saved_sp;
};

_Static_assert(offsetof(struct call, fn) == CALL_FN, "struct call");
_Static_assert(offsetof(struct call, r) == CALL_R0, "struct call");
_Static_assert(offsetof(struct call, r12) == CALL_R12, "struct call");
_Static_assert(offsetof(struct call, sp) == CALL_SP, "struct call");
_Static_assert(offsetof(struct call, callee_in) == CALL_CALLEE_IN, "struct call");
_Static_assert(offsetof(struct call, callee_out) == CALL_CALLEE_OUT, "struct call");
_Static_assert(offsetof(struct call, result) == CALL_RESULT, "struct call");
_Static_assert(offsetof(struct call, sp_at_call) == CALL_SP_AT_CALL, "struct call");
_Static_assert(offsetof(struct call, sp_after) == CALL_SP_AFTER, "struct call");
_Static_assert(offsetof(struct call, saved_sp) == CALL_SAVED_SP, "struct call");

void harness_invoke(struct call *c);
extern const char harness_invoke_return[];

// Bit 0 of a code address in the instruction set of this build, which is also the one
// the helpers under test must use.
#ifdef __thumb__
#define THUMB_BIT 1u
#else
#define THUMB_BIT 0u
#endif
#define CPSR_T 0x20u

#define PAGE_SIZE 0x1000u

// The word at a byte offset, for runtime structures known only by their AsmOffsets.
#define FIELD(base, offset) (*(uintptr_t *)((uintptr_t)(base) + (offset)))

// Thread is laid out by the offsets the helpers were built with. Only the fields they
// use matter, so the buffer just has to cover them.
#define THREAD_SIZE 0x100
_Static_assert(OFFSETOF__Thread__m_pExInfoStackHead + 4 <= THREAD_SIZE, "THREAD_SIZE");
extern __thread uint8_t tls_CurrentThread[THREAD_SIZE];

// Composed as in nativeaot/Runtime/unix/unixasmmacros.inc.
#define OFFSETOF__ee_alloc_context OFFSETOF__Thread__m_eeAllocContext
#define ALLOC_PTR (OFFSETOF__ee_alloc_context + OFFSETOF__ee_alloc_context__m_rgbAllocContextBuffer \
                   + OFFSETOF__gc_alloc_context__alloc_ptr)
#define COMBINED_LIMIT (OFFSETOF__ee_alloc_context + OFFSETOF__ee_alloc_context__combined_limit)

// Read by RhpGcPoll and RhpPInvokeReturn.
extern volatile uint32_t RhpTrapThreads;

// PInvokeTransitionFrameFlags for ARM (nativeaot/Runtime/inc/rhbinder.h).
#define PTFF_SAVE_ALL_PRESERVED 0x7Fu
#define PTFF_SAVE_R9            0x20u
#define PTFF_SAVE_SP            0x100u

// The helpers under test, and code labels that the runtime's C++ compares addresses with.
void RhpAssignRef(void);
void RhpAssignRefr1(void);
void RhpCheckedAssignRef(void);
void RhpCheckedAssignRefr1(void);
void RhpCheckedLockCmpXchg(void);
void RhpCheckedXchg(void);
void RhpGcPoll(void);
void RhpStackProbe(void);
void RhpPInvoke(void);
void RhpPInvokeReturn(void);
void RhpNewFast(void);
void RhpNewFastAlign8(void);
void RhpNewFastMisalign(void);
void RhpNewFinalizable(void);
void RhpNewFinalizableAlign8(void);
void RhNewString(void);
void RhpNewArrayFast(void);
void RhpNewPtrArrayFast(void);
void RhpNewArrayFastAlign8(void);
void RhpInterfaceDispatch(void);
void RhpDispatchResolve(void);
extern const char RhpAssignRefAVLocation[];
extern const char RhpCheckedAssignRefAVLocation[];
extern const char RhpInterfaceDispatchAVLocation[];
extern const char RhpDispatchResolveAVLocation[];
extern const char ReturnFromInterfaceDispatchSlow[];

// Prepares a call of fn with the given argument registers and distinct values in r4-r11.
void call_init(struct call *c, void (*fn)(void), uintptr_t r0, uintptr_t r1, uintptr_t r2, uintptr_t r3);
// The return address helpers see in lr when called through harness_invoke.
uintptr_t return_address(void);

// The checks print a line for each mismatch and count it.
void check_eq(uintptr_t actual, uintptr_t expected, const char *format, ...)
    __attribute__((format(printf, 3, 4)));
void check_mem(const void *actual, const void *expected, size_t size, const char *format, ...)
    __attribute__((format(printf, 4, 5)));
void fail(const char *format, ...) __attribute__((format(printf, 1, 2)));
// The stack pointer is balanced and r4-r11 are preserved, except the registers in
// 'clobbered', a set of CLOBBERS() bits.
void check_abi(const struct call *c, unsigned clobbered, const char *what);
#define CLOBBERS(reg) (1u << ((reg) - 4))

// A NULL dereference in a helper that the runtime turns into a NullReferenceException:
// RhpHardwareExceptionHandler unwinds it to the caller (lr, and sp plus sp_adjust) and
// resumes at RhpThrowHwEx with lr as the faulting IP. The harness resumes at lr instead.
struct fault {
    uintptr_t addr, pc, lr, sp, cpsr;
    unsigned count;
};
void invoke_expecting_fault(struct call *c, uintptr_t sp_adjust, struct fault *fault);

// Called for SIGSEGV on the alternate signal stack. Returns false for a fault it did
// not expect, which ends the test.
extern bool (*segv_hook)(const siginfo_t *info, mcontext_t *mc);

// Shared by the tests that run on a second thread.
void check_pinvoke_on_this_thread(const char *what);
void check_alloc_on_this_thread(const char *what);

void test_isa_state(void);
void test_assign_ref(void);
void test_checked_assign_ref(void);
void test_checked_lock_cmpxchg(void);
void test_checked_xchg(void);
void test_write_watch(void);
void test_barrier_null(void);
void test_gc_poll(void);
void test_stack_probe(void);
void test_pinvoke(void);
void test_pinvoke_return(void);
void test_threads(void);
void test_new_fast(void);
void test_new_fast_align8(void);
void test_new_fast_misalign(void);
void test_new_finalizable(void);
void test_new_string(void);
void test_new_array(void);
void test_new_ptr_array(void);
void test_new_array_align8(void);
void test_dispatch_resolve(void);
void test_interface_dispatch(void);
void test_interface_dispatch_miss(void);
void test_dispatch_null(void);
void test_code_target(void);

#endif // __ASSEMBLER__
#endif // HARNESS_H
