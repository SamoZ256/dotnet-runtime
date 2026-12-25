// PInvoke.S: RhpPInvoke. thread.cpp: RhpPInvokeReturn, which ARM implements in C++.
#include "harness.h"

#include <pthread.h>
#include <string.h>

// A PInvokeTransitionFrame with the two preserved registers RhpPInvoke saves, and room
// after it to catch stores past the end.
#define FRAME_WORDS (OFFSETOF__PInvokeTransitionFrame__m_PreservedRegs / 4 + 2 + 2)

static unsigned wait_calls;
static uintptr_t wait_frame, wait_transition_frame;

void RhpWaitForGC2(void *frame)
{
    void *thread = (void *)FIELD(frame, OFFSETOF__PInvokeTransitionFrame__m_pThread);
    wait_calls++;
    wait_frame = (uintptr_t)frame;
    wait_transition_frame = FIELD(thread, OFFSETOF__Thread__m_pTransitionFrame);
}

// RhpPInvoke(frame) records the caller's state in the frame and publishes the frame as
// the thread's transition frame, using this thread's tls_CurrentThread.
void check_pinvoke_on_this_thread(const char *what)
{
    uintptr_t frame[FRAME_WORDS], expected_frame[FRAME_WORDS];
    uint8_t expected_thread[THREAD_SIZE] __attribute__((aligned(8)));
    struct call c;

    memset(tls_CurrentThread, 0x3C, THREAD_SIZE);
    memset(frame, 0x5A, sizeof(frame));
    memcpy(expected_thread, tls_CurrentThread, THREAD_SIZE);
    memcpy(expected_frame, frame, sizeof(frame));
    call_init(&c, RhpPInvoke, (uintptr_t)frame, 0, 0, 0);
    harness_invoke(&c);

    FIELD(expected_frame, OFFSETOF__PInvokeTransitionFrame__m_RIP) = return_address();
    FIELD(expected_frame, OFFSETOF__PInvokeTransitionFrame__m_FramePointer) = c.callee_in[11 - 4];
    FIELD(expected_frame, OFFSETOF__PInvokeTransitionFrame__m_PreservedRegs) = c.callee_in[9 - 4];
    FIELD(expected_frame, OFFSETOF__PInvokeTransitionFrame__m_PreservedRegs + 4) = c.sp_at_call;
    FIELD(expected_frame, OFFSETOF__PInvokeTransitionFrame__m_Flags) = PTFF_SAVE_R9 | PTFF_SAVE_SP;
    FIELD(expected_frame, OFFSETOF__PInvokeTransitionFrame__m_pThread) = (uintptr_t)tls_CurrentThread;
    FIELD(expected_thread, OFFSETOF__Thread__m_pTransitionFrame) = (uintptr_t)frame;
    check_mem(frame, expected_frame, sizeof(frame), "%s: transition frame", what);
    check_mem(tls_CurrentThread, expected_thread, THREAD_SIZE, "%s: Thread", what);
    check_abi(&c, 0, what);
}

void test_pinvoke(void)
{
    check_pinvoke_on_this_thread("RhpPInvoke");
}

// RhpPInvokeReturn(frame) clears the transition frame of frame->m_pThread, which need not
// be the current thread's, and then calls RhpWaitForGC2(frame) if threads are trapped.
void test_pinvoke_return(void)
{
    static uint8_t thread[THREAD_SIZE] __attribute__((aligned(8)));
    uintptr_t frame[FRAME_WORDS], expected_frame[FRAME_WORDS];
    uint8_t expected_thread[THREAD_SIZE] __attribute__((aligned(8)));
    const char *what[] = { "RhpPInvokeReturn, RhpTrapThreads 0", "RhpPInvokeReturn, RhpTrapThreads 1" };
    struct call c;

    for (uint32_t trap = 0; trap <= 1; trap++) {
        memset(thread, 0x3C, sizeof(thread));
        memset(frame, 0x5A, sizeof(frame));
        FIELD(frame, OFFSETOF__PInvokeTransitionFrame__m_pThread) = (uintptr_t)thread;
        FIELD(thread, OFFSETOF__Thread__m_pTransitionFrame) = (uintptr_t)frame;
        memcpy(expected_thread, thread, sizeof(thread));
        memcpy(expected_frame, frame, sizeof(frame));
        FIELD(expected_thread, OFFSETOF__Thread__m_pTransitionFrame) = 0;
        RhpTrapThreads = trap;
        wait_calls = 0;
        wait_frame = wait_transition_frame = 1;
        call_init(&c, RhpPInvokeReturn, (uintptr_t)frame, 0, 0, 0);
        harness_invoke(&c);
        check_eq(wait_calls, trap, "%s: RhpWaitForGC2 calls", what[trap]);
        if (trap != 0) {
            check_eq(wait_frame, (uintptr_t)frame, "%s: RhpWaitForGC2 frame", what[trap]);
            check_eq(wait_transition_frame, 0, "%s: transition frame at RhpWaitForGC2", what[trap]);
        }
        check_mem(frame, expected_frame, sizeof(frame), "%s: transition frame", what[trap]);
        check_mem(thread, expected_thread, sizeof(thread), "%s: Thread", what[trap]);
        check_abi(&c, 0, what[trap]);
    }
    RhpTrapThreads = 0;
}

static uintptr_t second_thread_object;

static void *second_thread(void *arg)
{
    (void)arg;
    second_thread_object = (uintptr_t)tls_CurrentThread;
    check_pinvoke_on_this_thread("RhpPInvoke on a second thread");
    check_alloc_on_this_thread("RhpNewFast on a second thread");
    return NULL;
}

// The helpers find the Thread through tls_CurrentThread, which differs per thread.
void test_threads(void)
{
    uint8_t main_thread[THREAD_SIZE];
    pthread_t thread;

    memset(tls_CurrentThread, 0xC3, THREAD_SIZE);
    memcpy(main_thread, tls_CurrentThread, THREAD_SIZE);
    if (pthread_create(&thread, NULL, second_thread, NULL) != 0 || pthread_join(thread, NULL) != 0) {
        fail("cannot run a second thread");
        return;
    }
    check_eq(second_thread_object != 0 && second_thread_object != (uintptr_t)tls_CurrentThread, 1,
             "second thread has its own Thread");
    check_mem(tls_CurrentThread, main_thread, THREAD_SIZE, "main thread's Thread");
}
