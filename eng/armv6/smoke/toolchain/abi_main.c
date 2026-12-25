/* Calls the functions of abi_lib.c and functions of glibc, which GCC built, with
   arguments and results in every kind of location that AAPCS-VFP uses. */
#define _GNU_SOURCE
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "abi.h"

static int checks, bad;

static void check(const char *name, int ok)
{
    checks++;
    if (!ok) {
        bad++;
        printf("FAIL %s\n", name);
    }
}

static double callback(double x, float y) { return 10 * x + y; }

int main(void)
{
    struct d4 low = { 1, 2, 3, 4 }, high = { 5, 6, 7, 8 }, d;
    struct f4 f4 = { 1, 2, 3, 4 }, f;
    struct dd swapped;
    volatile double half = 0.5, two = 2, power = 10, three_quarters = 0.75, twelve = 12, root = 2.25;
    volatile float three = 3, four = 4;
    double s, c, product;
    char text[64], *end;
    int exponent;

    check("mix", mix(1, 2, 3, 4, 5) == 54321);
    check("sum_f4", sum_f4(f4) == 4321);
    f = make_f4(1.5f);
    check("make_f4", f.a == 1.5f && f.b == 3 && f.c == 4.5f && f.d == 6);
    check("sum_d4", sum_d4(low) == 4321);
    d = make_d4(1.25);
    check("make_d4", d.a == 1.25 && d.b == 2.5 && d.c == 3.75 && d.d == 5);
    check("spill", spill(low, high, 9) == 987654321);
    check("ten", ten(0, 1, 2, 3, 4, 5, 6, 7, 8, 9) == 9876543210.0);
    check("vsum", vsum(4, 1.5, 2.5f, 3.5, 4.5) == 1789.5);
    check("pairs", pairs(1, 0x200000003LL, 4, 0x500000006LL) == 1 + 2 * 0x200000003LL + 3 * 4 + 4 * 0x500000006LL);
    check("mixed", mixed(1, 2, 3, 4, 5) == 54321);
    check("apply", apply(callback, 3.5, 1.25f) == 72.5);
    swapped = swap_dd(1.5, -2.5);
    check("swap_dd", swapped.a == -2.5 && swapped.b == 1.5);
    check("scale", scale(1.25f, 6) == 7.5f);

    sincos(half, &s, &c);
    product = fma(two, three, four);
    check("libm", s == sin(half) && c == cos(half) && fabs(s * s + c * c - 1) < 1e-15 && pow(two, power) == 1024
                      && ldexp(three_quarters, 4) == 12 && frexp(twelve, &exponent) == 0.75 && exponent == 4
                      && hypotf(three, four) == 5 && product == 10 && sqrt(root) == 1.5);
    check("strtod", strtod("1.25e2", &end) == 125 && *end == 0 && strtod("0x1.8p1 ", &end) == 3 && *end == ' ');
    snprintf(text, sizeof(text), "%f %g %e|%d %.3f %d %g", 1.5, 0.25, 12345.678, 7, 2.5, 9, 1e-5);
    check("snprintf", strcmp(text, "1.500000 0.25 1.234568e+04|7 2.500 9 1e-05") == 0);

    printf("ABI checks=%d bad=%d\n", checks, bad);
    return bad == 0 && checks == 16 ? 0 : 1;
}
