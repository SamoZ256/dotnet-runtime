/* Built separately, at -O0 and at -O2, from the caller in abi_main.c. */
#include <stdarg.h>
#include "abi.h"

double mix(float a, double b, float c, double d, float e) { return a + 10 * b + 100 * c + 1000 * d + 10000 * e; }
float sum_f4(struct f4 v) { return v.a + 10 * v.b + 100 * v.c + 1000 * v.d; }

struct f4 make_f4(float x)
{
    struct f4 r = { x, 2 * x, 3 * x, 4 * x };
    return r;
}

double sum_d4(struct d4 v) { return v.a + 10 * v.b + 100 * v.c + 1000 * v.d; }

struct d4 make_d4(double x)
{
    struct d4 r = { x, 2 * x, 3 * x, 4 * x };
    return r;
}

double spill(struct d4 a, struct d4 b, double c) { return sum_d4(a) + 1e4 * sum_d4(b) + 1e8 * c; }

double ten(double a0, double a1, double a2, double a3, double a4, double a5, double a6, double a7, double a8,
           double a9)
{
    return a0 + 1e1 * a1 + 1e2 * a2 + 1e3 * a3 + 1e4 * a4 + 1e5 * a5 + 1e6 * a6 + 1e7 * a7 + 1e8 * a8 + 1e9 * a9;
}

double vsum(int n, ...)
{
    double r = 0;
    va_list ap;

    va_start(ap, n);
    while (n-- > 0)
        r = 10 * r + va_arg(ap, double);
    va_end(ap);
    return r;
}

long long pairs(int a, long long b, int c, long long d) { return a + 2 * b + 3 * c + 4 * d; }
double mixed(int a, double b, long long c, float d, int e) { return a + 10 * b + 100 * c + 1000 * d + 10000 * e; }
double apply(double (*f)(double, float), double x, float y) { return 2 * f(x, y); }

struct dd swap_dd(double a, double b)
{
    struct dd r = { b, a };
    return r;
}

float scale(float a, int b) { return a * b; }
