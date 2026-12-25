/* Atomics of 3 and 16 bytes, which ARM1176 has no instructions for: clang calls
   libatomic for them. */
#include <stdint.h>

/* clang warns that these are not lock-free; that is the point of this file. */
#pragma clang diagnostic ignored "-Watomic-alignment"

struct s3 { uint8_t a, b, c; };
struct s16 { uint64_t lo, hi; };

static struct s3 s3;
static struct s16 s16;

void add_s3(void)
{
    struct s3 old, new;

    __atomic_load(&s3, &old, __ATOMIC_RELAXED);
    do {
        new.a = old.a + 1;
        new.b = old.b + 2;
        new.c = old.c + 3;
    } while (!__atomic_compare_exchange(&s3, &old, &new, 1, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED));
}

void add_s16(void)
{
    struct s16 old, new;

    __atomic_load(&s16, &old, __ATOMIC_RELAXED);
    do {
        new.lo = old.lo + 1;
        new.hi = old.hi + 2;
    } while (!__atomic_compare_exchange(&s16, &old, &new, 1, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED));
}

void load_s3(struct s3 *value) { __atomic_load(&s3, value, __ATOMIC_SEQ_CST); }
void load_s16(struct s16 *value) { __atomic_load(&s16, value, __ATOMIC_SEQ_CST); }
