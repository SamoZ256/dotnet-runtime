#include <stdio.h>
extern double arm_double_add(double, double);
extern float arm_float_add(float, float);
int main(void) {
    volatile double a = 1.25, b = 2.5;
    volatile float x = 1.0f, y = 2.0f;
    double d = arm_double_add(a, b);
    float f = arm_float_add(x, y);
    printf("ARMv6 ABI: %.2f %.2f\n", d, (double)f);
    return d == 3.75 && f == 3.0f ? 0 : 1;
}
