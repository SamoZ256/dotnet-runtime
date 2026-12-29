// Tests for NaN, which the ARMv6 JIT compiles to integer instructions, in the forms that reach it and
// next to compares that it leaves to the VFP. Each result must be that of a test of the bits of the
// value. Prints one line per kind of value; the exit code is 0 only if every check passes.
using System;
using System.Runtime.CompilerServices;

#pragma warning disable CS1718 // Comparison made to same variable

static class Program
{
    const MethodImplOptions NoInlining = MethodImplOptions.NoInlining;

    static int s_checks;
    static int s_failures;
    static double s_double;
    static float s_float;

    static void Check(bool actual, bool expected, string test, ulong bits)
    {
        s_checks++;
        if (actual != expected && s_failures++ < 20)
        {
            Console.WriteLine($"FAIL {test} of 0x{bits:x}");
        }
    }

    [MethodImpl(NoInlining)] static bool IsNaN(double x) => double.IsNaN(x);
    [MethodImpl(NoInlining)] static bool IsNotNaN(double x) => !double.IsNaN(x);
    [MethodImpl(NoInlining)] static bool EqualsItself(double x) => x == x;
    [MethodImpl(NoInlining)] static bool LessThanItself(double x) => x < x;
    [MethodImpl(NoInlining)] static bool NotLessThanItself(double x) => !(x < x);
    [MethodImpl(NoInlining)] static bool AtLeastItself(double x) => x >= x;
    [MethodImpl(NoInlining)] static bool NotAtLeastItself(double x) => !(x >= x);
    [MethodImpl(NoInlining)] static int Select(double x, int a, int b) => double.IsNaN(x) ? a : b;
    [MethodImpl(NoInlining)] static bool EitherIsNaN(double x, double y) => double.IsNaN(x) || double.IsNaN(y);
    [MethodImpl(NoInlining)] static bool StaticIsNaN() => double.IsNaN(s_double);
    [MethodImpl(NoInlining)] static void Expose(ref double x) { }

    [MethodImpl(NoInlining)]
    static int Branch(double x)
    {
        if (double.IsNaN(x))
        {
            return 7;
        }
        return 3;
    }

    // The value and the other arguments must survive the test.
    [MethodImpl(NoInlining)]
    static double Replace(double x, double y, int a, int b, int c, int d)
    {
        double result = double.IsNaN(x) ? y : x;
        Check(a + b * 10 + c * 100 + d * 1000 == 4321, true, "arguments after Replace", 0);
        return result;
    }

    [MethodImpl(NoInlining)]
    static bool ExposedIsNaN(double x)
    {
        Expose(ref x);
        return x != x;
    }

    [MethodImpl(NoInlining)] static bool IsNaN(float x) => float.IsNaN(x);
    [MethodImpl(NoInlining)] static bool IsNotNaN(float x) => !float.IsNaN(x);
    [MethodImpl(NoInlining)] static bool EqualsItself(float x) => x == x;
    [MethodImpl(NoInlining)] static bool AtLeastItself(float x) => x >= x;
    [MethodImpl(NoInlining)] static bool StaticSingleIsNaN() => float.IsNaN(s_float);

    [MethodImpl(NoInlining)]
    static int Branch(float x)
    {
        if (x == x)
        {
            return 3;
        }
        return 7;
    }

    static void CheckDouble(ulong bits)
    {
        double x = BitConverter.UInt64BitsToDouble(bits);
        bool nan = (bits & 0x7fffffffffffffff) > 0x7ff0000000000000;
        s_double = x;
        Check(IsNaN(x), nan, "double IsNaN", bits);
        Check(IsNotNaN(x), !nan, "double !IsNaN", bits);
        Check(EqualsItself(x), !nan, "double x == x", bits);
        Check(LessThanItself(x), false, "double x < x", bits);
        Check(NotLessThanItself(x), true, "double !(x < x)", bits);
        Check(AtLeastItself(x), !nan, "double x >= x", bits);
        Check(NotAtLeastItself(x), nan, "double !(x >= x)", bits);
        Check(Branch(x) == 7, nan, "double branch", bits);
        Check(Select(x, 1, 2) == 1, nan, "double select", bits);
        Check(EitherIsNaN(1, x), nan, "double second of two", bits);
        Check(EitherIsNaN(x, 1), nan, "double first of two", bits);
        Check(StaticIsNaN(), nan, "double static", bits);
        Check(ExposedIsNaN(x), nan, "double address-exposed", bits);
        ulong replaced = BitConverter.DoubleToUInt64Bits(Replace(x, 5, 1, 2, 3, 4));
        Check(replaced == (nan ? 0x4014000000000000 : bits), true, "double replace", bits);
    }

    static void CheckSingle(uint bits)
    {
        float x = BitConverter.UInt32BitsToSingle(bits);
        bool nan = (bits & 0x7fffffff) > 0x7f800000;
        s_float = x;
        Check(IsNaN(x), nan, "float IsNaN", bits);
        Check(IsNotNaN(x), !nan, "float !IsNaN", bits);
        Check(EqualsItself(x), !nan, "float x == x", bits);
        Check(AtLeastItself(x), !nan, "float x >= x", bits);
        Check(Branch(x) == 7, nan, "float branch", bits);
        Check(StaticSingleIsNaN(), nan, "float static", bits);
    }

    static void Report(string kind)
    {
        Console.WriteLine($"{(s_failures == 0 ? "PASS" : "FAIL")} {kind}: {s_checks} checks, {s_failures} failed");
    }

    static int Main()
    {
        // Zeros, subnormal and normal numbers, infinity, signaling and quiet NaNs, and NaNs with bits
        // only in the low word.
        uint[] high = { 0, 1, 0x000fffff, 0x00100000, 0x3ff00000, 0x40000000, 0x7fe00000, 0x7fefffff, 0x7ff00000,
                        0x7ff00001, 0x7ff7ffff, 0x7ff80000, 0x7fffffff };
        uint[] low = { 0, 1, 2, 0x7fffffff, 0x80000000, 0xffffffff };
        foreach (uint h in high)
        {
            foreach (uint l in low)
            {
                CheckDouble((ulong)h << 32 | l);
                CheckDouble((ulong)(h | 0x80000000) << 32 | l);
            }
        }
        Report("double boundaries");

        uint[] singles = { 0, 1, 0x7fffff, 0x800000, 0x3f800000, 0x7f000000, 0x7f7fffff, 0x7f800000, 0x7f800001,
                           0x7fbfffff, 0x7fc00000, 0x7fffffff };
        foreach (uint f in singles)
        {
            CheckSingle(f);
            CheckSingle(f | 0x80000000);
        }
        Report("float boundaries");

        // Few enough for a Raspberry Pi 1, where each compare left to the VFP takes 2 us or more for a NaN.
        ulong random = 88172645463325252;
        for (int i = 0; i < 20000; i++)
        {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            CheckDouble(random);
            CheckDouble(random | 0x7ff0000000000000);
            CheckSingle((uint)random);
            CheckSingle((uint)(random >> 32) | 0x7f800000);
        }
        Report("random bits");
        return s_failures == 0 ? 0 : 1;
    }
}
