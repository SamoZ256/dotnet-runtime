// Preloaded into an app under qemu-arm, reserves the address space that is still free below
// 0xA0000000, so that the mappings the app makes later, among them the GC heap and the stacks of
// its threads, lie above 0x80000000. qemu-arm maps from 0x40000000 upwards, whereas the kernel of a
// Raspberry Pi maps from just below the stack downwards, around 0xB6000000.
#include <stddef.h>
#include <stdint.h>
#include <sys/mman.h>

__attribute__((constructor)) static void ReserveLowAddresses(void)
{
    for (size_t size = 0x10000000; size >= 0x1000; size /= 2)
    {
        for (;;)
        {
            void* p = mmap(NULL, size, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
            if (p == MAP_FAILED)
                break;
            if ((uintptr_t)p + size > 0xA0000000u)
            {
                munmap(p, size);
                break;
            }
        }
    }
}
