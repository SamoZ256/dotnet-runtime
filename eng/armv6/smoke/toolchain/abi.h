/* The functions of abi_lib.c, which abi_main.c calls across a shared library boundary.
   The comments give where AAPCS-VFP passes the arguments and the result. */
struct f4 { float a, b, c, d; };
struct d4 { double a, b, c, d; };
struct dd { double a, b; };

/* s0, d1, s1, d2, s6: s1 back-fills the gap that d1 leaves after s0; d0 */
double mix(float a, double b, float c, double d, float e);
/* s0-s3; s0 */
float sum_f4(struct f4 v);
/* s0; s0-s3 */
struct f4 make_f4(float x);
/* d0-d3; d0 */
double sum_d4(struct d4 v);
/* d0; d0-d3 */
struct d4 make_d4(double x);
/* d0-d3, d4-d7, stack; d0 */
double spill(struct d4 a, struct d4 b, double c);
/* d0-d7, stack; d0 */
double ten(double a0, double a1, double a2, double a3, double a4, double a5, double a6, double a7, double a8,
           double a9);
/* Variadic, so the base standard: r0, then each double in an even pair of core registers (r2-r3)
   or 8-byte aligned on the stack; r0-r1 */
double vsum(int n, ...);
/* r0, r2-r3, stack, stack + 8; r0-r1 */
long long pairs(int a, long long b, int c, long long d);
/* r0, d0, r2-r3, s2, stack; d0 */
double mixed(int a, double b, long long c, float d, int e);
/* r0, d0, s2; d0 */
double apply(double (*f)(double, float), double x, float y);
/* d0, d1; d0-d1 */
struct dd swap_dd(double a, double b);
/* s0, r0; s0 */
float scale(float a, int b);
