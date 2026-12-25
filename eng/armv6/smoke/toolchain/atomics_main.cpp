// Four threads update counters through the functions of atomics_inline.c and
// atomics_wide.c and through std::atomic. They also publish 64-bit values whose halves
// are equal with a release store, and count acquire loads that see different halves.
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <thread>
#include <vector>

extern "C" {
struct s3 { uint8_t a, b, c; };
struct s16 { uint64_t lo, hi; };
uint8_t add8(uint8_t* p, uint8_t v);
uint16_t add16(uint16_t* p, uint16_t v);
uint32_t add32(uint32_t* p, uint32_t v);
uint64_t add64(uint64_t* p, uint64_t v);
uint8_t exchange8(uint8_t* p, uint8_t v);
int cas64(uint64_t* p, uint64_t* expected, uint64_t desired);
uint64_t sync_add64(uint64_t* p, uint64_t v);
uint64_t sync_cas64(uint64_t* p, uint64_t expected, uint64_t desired);
uint64_t load64_acquire(const uint64_t* p);
void store64_release(uint64_t* p, uint64_t v);
void add_s3();
void add_s16();
void load_s3(s3* value);
void load_s16(s16* value);
}

namespace
{
constexpr int Threads = 4;
constexpr int Iterations = 20000;
constexpr uint64_t Total = uint64_t(Threads) * Iterations;

uint8_t u8, flag;
uint16_t u16;
uint32_t u32;
uint64_t u64, sync64, cas, sync_cas, published;
std::atomic<uint64_t> std64;
std::atomic<double> real;
std::atomic<int> torn;

void work(int id)
{
    for (int i = 0; i < Iterations; i++)
    {
        add8(&u8, 1);
        add16(&u16, 1);
        add32(&u32, 1);
        // Carries into the upper half.
        add64(&u64, 0xffffffff);
        sync_add64(&sync64, 0xffffffff);
        uint64_t expected = load64_acquire(&cas);
        while (!cas64(&cas, &expected, expected + 3))
        {
        }
        uint64_t old = load64_acquire(&sync_cas), seen;
        while ((seen = sync_cas64(&sync_cas, old, old + 5)) != old)
            old = seen;
        std64.fetch_add(7);
        double value = real.load();
        while (!real.compare_exchange_weak(value, value + 0.5))
        {
        }
        exchange8(&flag, uint8_t(id));
        add_s3();
        add_s16();
        uint32_t half = uint32_t(id * Iterations + i);
        store64_release(&published, uint64_t(half) << 32 | half);
        uint64_t current = load64_acquire(&published);
        if (uint32_t(current) != uint32_t(current >> 32))
            torn++;
    }
}

bool check(const char* name, uint64_t value, uint64_t expected)
{
    if (value == expected)
        return true;
    std::printf("FAIL %s: %llu, expected %llu\n", name, (unsigned long long)value, (unsigned long long)expected);
    return false;
}
}

int main()
{
    std::vector<std::thread> threads;
    for (int id = 0; id < Threads; id++)
        threads.emplace_back(work, id);
    for (std::thread& thread : threads)
        thread.join();

    s3 small;
    s16 large;
    load_s3(&small);
    load_s16(&large);
    bool ok = check("add8", u8, uint8_t(Total));
    ok &= check("add16", u16, uint16_t(Total));
    ok &= check("add32", u32, uint32_t(Total));
    ok &= check("add64", u64, Total * 0xffffffff);
    ok &= check("sync_add64", sync64, Total * 0xffffffff);
    ok &= check("cas64", cas, Total * 3);
    ok &= check("sync_cas64", sync_cas, Total * 5);
    ok &= check("std::atomic<uint64_t>", std64, Total * 7);
    ok &= check("std::atomic<double>", uint64_t(real.load()), Total / 2);
    ok &= check("exchange8", flag < Threads, 1);
    ok &= check("s3", uint64_t(small.a) | uint64_t(small.b) << 8 | uint64_t(small.c) << 16,
                uint64_t(uint8_t(Total)) | uint64_t(uint8_t(Total * 2)) << 8 | uint64_t(uint8_t(Total * 3)) << 16);
    ok &= check("s16.lo", large.lo, Total);
    ok &= check("s16.hi", large.hi, Total * 2);
    ok &= check("torn 64-bit loads", torn, 0);
    std::printf("ATOMICS ok=%d threads=%d iterations=%d\n", ok, Threads, Iterations);
    return ok ? 0 : 1;
}
