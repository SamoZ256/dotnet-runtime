/* Atomics of 1, 2, 4 and 8 bytes, which clang inlines with LDREX/STREX for ARM1176. */
#include <stdint.h>

uint8_t add8(uint8_t *p, uint8_t v) { return __atomic_fetch_add(p, v, __ATOMIC_SEQ_CST); }
uint16_t add16(uint16_t *p, uint16_t v) { return __atomic_fetch_add(p, v, __ATOMIC_SEQ_CST); }
uint32_t add32(uint32_t *p, uint32_t v) { return __atomic_fetch_add(p, v, __ATOMIC_SEQ_CST); }
uint64_t add64(uint64_t *p, uint64_t v) { return __atomic_fetch_add(p, v, __ATOMIC_SEQ_CST); }
uint8_t exchange8(uint8_t *p, uint8_t v) { return __atomic_exchange_n(p, v, __ATOMIC_SEQ_CST); }

int cas64(uint64_t *p, uint64_t *expected, uint64_t desired)
{
    return __atomic_compare_exchange_n(p, expected, desired, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}

uint64_t sync_add64(uint64_t *p, uint64_t v) { return __sync_fetch_and_add(p, v); }
uint64_t sync_cas64(uint64_t *p, uint64_t expected, uint64_t desired) { return __sync_val_compare_and_swap(p, expected, desired); }
uint64_t load64_acquire(const uint64_t *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
void store64_release(uint64_t *p, uint64_t v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
