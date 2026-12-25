// Fences, which must compile to the CP15 data memory barrier of ARMv6.
#include <atomic>
#include <cstdio>

extern "C" void fence_seq_cst() { std::atomic_thread_fence(std::memory_order_seq_cst); }
extern "C" void fence_acquire() { std::atomic_thread_fence(std::memory_order_acquire); }
extern "C" void fence_release() { std::atomic_thread_fence(std::memory_order_release); }
extern "C" void sync_synchronize() { __sync_synchronize(); }

int main()
{
    fence_seq_cst();
    fence_acquire();
    fence_release();
    sync_synchronize();
    std::puts("barriers ran");
    return 0;
}
