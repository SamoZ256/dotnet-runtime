/* Compiler output for ARM1176JZF-S that armv6-isa-check.py must accept: 64-bit and
   sub-word atomics, fences, TLS, VFP arithmetic and constants from literal pools. */
#include <stdatomic.h>
#include <stdint.h>

_Atomic uint64_t counter64;
_Atomic uint32_t counter32;
_Atomic uint16_t counter16;
__thread int tls_counter;

uint64_t add64(uint64_t value) { return atomic_fetch_add(&counter64, value); }

uint32_t cas32(uint32_t expected, uint32_t desired)
{
    atomic_compare_exchange_strong(&counter32, &expected, desired);
    return expected;
}

uint16_t exchange16(uint16_t value) { return atomic_exchange(&counter16, value); }

void fence(void) { atomic_thread_fence(memory_order_seq_cst); }

int next_tls(void) { return ++tls_counter; }

double mul_add(double a, double b, double c) { return a * b + c; }

float divide(float a, float b) { return a / b; }

int32_t to_int(double value) { return (int32_t)value; }

uint32_t divide32(uint32_t a, uint32_t b) { return a / b; }

uint32_t field(uint32_t value) { return (value >> 4) & 0xff; }

uint32_t constant(void) { return 0x12345678; }
