// The code generation features of M3, one case per line: 'PASS <case>' or 'FAIL <case>'. Output
// goes straight to write(2), so the app needs neither Console nor globalization; it throws no
// exceptions, starts no threads, does not force a GC and allocates little. The exit code is 0 only
// if every case passes.
using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading;

static unsafe class Program
{
    [DllImport("libc", EntryPoint = "write"), SuppressGCTransition]
    static extern nint Write(int fd, byte* buffer, nint count);

    [DllImport("libc", EntryPoint = "strlen")]
    static extern nint StrLen(byte* text);

    [DllImport("libc", EntryPoint = "getpid")]
    static extern int GetPid();

    static int s_failed;

    static void Report(bool passed, string name)
    {
        byte* line = stackalloc byte[96];
        int length = 0;
        foreach (char c in passed ? "PASS " : "FAIL ")
            line[length++] = (byte)c;
        foreach (char c in name)
            line[length++] = (byte)c;
        line[length++] = (byte)'\n';
        Write(1, line, length);
        if (!passed)
            s_failed++;
    }

    static int Main()
    {
        Report(Calls.Static(), "static-call");
        Report(Calls.Instance(), "instance-call");
        Report(Calls.Recursive(), "recursive-call");
        Report(Calls.IntArguments(), "int-args");
        Report(Calls.LongArguments(), "long-args");
        Report(Calls.FloatArguments(), "float-args");
        Report(Calls.DoubleArguments(), "double-args");
        Report(Calls.FloatReturn(), "float-return");
        Report(Calls.StructArguments(), "struct-args");
        Report(Calls.HfaArguments(), "hfa-args");
        Report(Dispatch.Virtual(), "virtual-call");
        Report(Dispatch.Interface(), "interface-call");
        Report(Dispatch.GenericVirtual(), "generic-virtual-call");
        Report(Dispatch.StaticDelegate(), "delegate-static");
        Report(Dispatch.InstanceDelegate(), "delegate-instance");
        Report(Dispatch.MulticastDelegate(), "delegate-multicast");
        Report(Dispatch.FunctionPointer(), "function-pointer");
        Report(Statics.NonGCStatics(), "nongc-statics");
        Report(Statics.GCStatics(), "gc-statics");
        Report(Statics.BeforeFieldInitCctor(), "cctor-beforefieldinit");
        Report(Statics.PreciseCctor(), "cctor-precise");
        Report(Statics.ThreadStatics(), "thread-statics");
        Report(Strings.Literals(), "string-literals");
        Report(Strings.Operations(), "string-ops");
        Report(Generics.Shared(), "generic-shared");
        Report(Flow.DenseSwitch(), "switch-dense");
        Report(Flow.SparseSwitch(), "switch-sparse");
        Report(Flow.TryFinally(), "try-finally");
        Report(Flow.Using(), "using");
        Report(Flow.ConstantStackalloc(), "stackalloc-const");
        Report(Flow.VariableStackalloc(37), "stackalloc-var");
        Report(Atomics.VolatileAccess(), "volatile");
        Report(Atomics.InterlockedOperations(), "interlocked");
        Report(Values.Boxing(), "boxing");
        Report(Values.UnboxingStubs(), "unboxing-stub");
        Report(LongMath.Arithmetic(), "int64-arith");
        Report(LongMath.Division(), "int64-div");
        Report(LongMath.Conversions(), "int64-convert");
        Report(PInvoke(), "pinvoke-gc-transition");
        return s_failed == 0 ? 0 : 1;
    }

    static bool PInvoke()
    {
        byte* text = stackalloc byte[] { (byte)'h', (byte)'e', (byte)'l', (byte)'l', (byte)'o', 0 };
        return StrLen(text) == 5 && GetPid() > 0;
    }
}

struct Small
{
    public int A;
    public int B;
}

struct Big
{
    public long A;
    public int B;
    public double C;
    public short D;
}

struct Vec3
{
    public float X, Y, Z;
}

struct Pair
{
    public double X, Y;
}

sealed class Counter
{
    int _total;

    [MethodImpl(MethodImplOptions.NoInlining)]
    public int Add(int value) => _total += value;
}

static class Calls
{
    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Add(int a, int b) => a + b;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Fib(int n) => n < 2 ? n : Fib(n - 1) + Fib(n - 2);

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Weigh(int a, int b, int c, int d, int e, int f, int g, int h, int i, int j) =>
        a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + 10 * j;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static long Mix(int a, long b, int c, long d, int e, long f) => a + b * 3 + c * 5 + d * 7 + e * 11 + f * 13;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static double MixFloat(float a, double b, float c, double d, float e, int i, double f, float g) =>
        a + b * 2 + c * 3 + d * 4 + e * 5 + i * 6 + f * 7 + g * 8;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static double Weigh18(double a0, double a1, double a2, double a3, double a4, double a5, double a6, double a7,
        double a8, double a9, double a10, double a11, double a12, double a13, double a14, double a15, double a16,
        double a17) =>
        a0 + 2 * a1 + 3 * a2 + 4 * a3 + 5 * a4 + 6 * a5 + 7 * a6 + 8 * a7 + 9 * a8 + 10 * a9 + 11 * a10 +
        12 * a11 + 13 * a12 + 14 * a13 + 15 * a14 + 16 * a15 + 17 * a16 + 18 * a17;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static float Scale(float x, float y) => x * y + 0.5f;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static Small Swap(Small s) => new Small { A = s.B, B = s.A };

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Last(int a, int b, int c, Small s) => a + b + c + s.A * 10 + s.B * 100;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static Big Twice(Big b) => new Big { A = b.A * 2, B = b.B * 2, C = b.C * 2, D = (short)(b.D * 2) };

    [MethodImpl(MethodImplOptions.NoInlining)]
    static Vec3 Add(Vec3 a, Vec3 b) => new Vec3 { X = a.X + b.X, Y = a.Y + b.Y, Z = a.Z + b.Z };

    [MethodImpl(MethodImplOptions.NoInlining)]
    static float Dot(Vec3 a, Vec3 b) => a.X * b.X + a.Y * b.Y + a.Z * b.Z;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static Pair Middle(Pair a, Pair b) => new Pair { X = (a.X + b.X) / 2, Y = (a.Y + b.Y) / 2 };

    public static bool Static() => Add(40, 2) == 42;

    public static bool Instance()
    {
        var counter = new Counter();
        counter.Add(30);
        return counter.Add(12) == 42;
    }

    public static bool Recursive() => Fib(20) == 6765;

    public static bool IntArguments() => Weigh(1, 2, 3, 4, 5, 6, 7, 8, 9, 10) == 385;

    public static bool LongArguments() =>
        Mix(1, 0x100000000, -2, -0x200000000, 3, 0x7FFFFFFF) == 1 + 0x300000000 - 10 - 0xE00000000 + 33 + 0x67FFFFFF3;

    public static bool FloatArguments() => MixFloat(1.5f, 2.25, -3.5f, 4.125, 0.25f, 10, -1.5, 2f) == 78.75;

    public static bool DoubleArguments() =>
        Weigh18(0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5, 10.5, 11.5, 12.5, 13.5, 14.5, 15.5, 16.5, 17.5) ==
            2023.5;

    public static bool FloatReturn() => Scale(3.25f, -2f) == -6f;

    public static bool StructArguments()
    {
        Small s = Swap(new Small { A = 1, B = 2 });
        Big b = Twice(new Big { A = 0x123456789, B = -7, C = 1.25, D = 300 });
        return s.A == 2 && s.B == 1 && Last(1, 2, 3, s) == 126 &&
            b.A == 0x2468ACF12 && b.B == -14 && b.C == 2.5 && b.D == 600;
    }

    public static bool HfaArguments()
    {
        Vec3 sum = Add(new Vec3 { X = 1, Y = 2, Z = 3 }, new Vec3 { X = 0.5f, Y = -4, Z = 8 });
        Pair middle = Middle(new Pair { X = 1, Y = -3 }, new Pair { X = 4, Y = 5 });
        return sum.X == 1.5f && sum.Y == -2 && sum.Z == 11 && Dot(sum, sum) == 127.25f &&
            middle.X == 2.5 && middle.Y == 1;
    }
}

abstract class Shape
{
    public abstract int Area();
}

class Rectangle : Shape
{
    readonly int _width, _height;

    public Rectangle(int width, int height)
    {
        _width = width;
        _height = height;
    }

    public override int Area() => _width * _height;
}

sealed class Square : Rectangle
{
    public Square(int side) : base(side, side)
    {
    }

    public override int Area() => base.Area() + 1;
}

interface IValue
{
    int Value();
}

sealed class One : IValue
{
    public int Value() => 1;
}

sealed class Twenty : IValue
{
    public int Value() => 20;
}

struct Stored : IValue
{
    public int Number;

    public int Value() => Number;
}

class Picker
{
    public virtual T Pick<T>(T first, T second) => first;
}

sealed class SecondPicker : Picker
{
    public override T Pick<T>(T first, T second) => second;
}

static unsafe class Dispatch
{
    static string s_trace = "";

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int TotalArea(Shape[] shapes)
    {
        int total = 0;
        foreach (Shape shape in shapes)
            total += shape.Area();
        return total;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Sum(IValue[] values)
    {
        int total = 0;
        foreach (IValue value in values)
            total += value.Value();
        return total;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static bool PickSecond(Picker picker) =>
        picker.Pick("first", "second") == "second" && picker.Pick(1, 2) == 2 && picker.Pick(1.5, 2.5) == 2.5;

    static int Twice(int value) => 2 * value;

    static int AddInts(int a, int b) => a + b;

    static void TraceA() => s_trace += "a";

    static void TraceB() => s_trace += "b";

    public static bool Virtual() =>
        TotalArea(new Shape[] { new Rectangle(2, 3), new Square(4), new Rectangle(5, 1) }) == 28;

    public static bool Interface() =>
        Sum(new IValue[] { new One(), new Twenty(), new Stored { Number = 300 }, new One() }) == 322;

    public static bool GenericVirtual() => PickSecond(new SecondPicker()) && !PickSecond(new Picker());

    public static bool StaticDelegate()
    {
        Func<int, int> twice = Twice;
        return twice(21) == 42;
    }

    public static bool InstanceDelegate()
    {
        Func<int, int> add = new Counter().Add;
        add(5);
        return add(6) == 11;
    }

    public static bool MulticastDelegate()
    {
        Action trace = TraceA;
        trace += TraceB;
        trace += TraceA;
        s_trace = "";
        trace();
        return s_trace == "aba";
    }

    public static bool FunctionPointer()
    {
        delegate*<int, int, int> add = &AddInts;
        return add(40, 2) == 42;
    }
}

static class Order
{
    public static string Log = "";
}

static class Initialized
{
    public static readonly int Value = Compute();

    static int Compute()
    {
        int total = 0;
        for (int i = 1; i <= 10; i++)
            total += i;
        return total;
    }
}

static class Precise
{
    static readonly int s_value;

    static Precise()
    {
        Order.Log += "P";
        s_value = 7;
    }

    public static int Value => s_value;
}

static class Statics
{
    static int s_count;
    static long s_wide;
    static double s_ratio;
    static string s_text = "static";
    static object s_object;
    static int[] s_array = new int[4];

    [ThreadStatic]
    static int t_number;

    [ThreadStatic]
    static string t_name;

    [MethodImpl(MethodImplOptions.NoInlining)]
    public static bool NonGCStatics()
    {
        s_count += 5;
        s_count *= 3;
        s_wide = 0x100000001;
        s_ratio = 0.25;
        return s_count == 15 && s_wide == 0x100000001 && s_ratio * 8 == 2;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    public static bool GCStatics()
    {
        s_object = s_text;
        s_array[2] = 7;
        return (string)s_object == "static" && s_array[2] == 7 && s_array.Length == 4;
    }

    public static bool BeforeFieldInitCctor() => Initialized.Value == 55;

    public static bool PreciseCctor()
    {
        Order.Log = "A";
        int value = Precise.Value;
        Order.Log += "B";
        return value == 7 && Order.Log == "APB";
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    public static bool ThreadStatics()
    {
        t_number = 41;
        t_number++;
        t_name = "thread";
        return t_number == 42 && t_name == "thread";
    }
}

static class Strings
{
    [MethodImpl(MethodImplOptions.NoInlining)]
    static string Literal() => "literal";

    [MethodImpl(MethodImplOptions.NoInlining)]
    static string Join(string a, string b, string c) => a + b + c;

    public static bool Literals() => ReferenceEquals(Literal(), "literal") && Literal().Length == 7;

    public static bool Operations()
    {
        string text = Join("ab", "cd", "ef");
        return text == "abcdef" && text.Length == 6 && text[3] == 'd' && text.Substring(2, 3) == "cde" &&
            text.IndexOf('e') == 4 && string.CompareOrdinal("abc", "abd") < 0 && text.Replace('c', 'x') == "abxdef" &&
            new string('z', 3) == "zzz" && text.StartsWith("abc", StringComparison.Ordinal) &&
            text.Contains("cde") && string.Join("-", "a", "b", "c") == "a-b-c";
    }
}

sealed class Pile<T>
{
    T[] _items = new T[1];
    int _count;

    public void Push(T item)
    {
        if (_count == _items.Length)
            Array.Resize(ref _items, _count * 2);
        _items[_count++] = item;
    }

    public T Pop() => _items[--_count];

    public int Count => _count;
}

static class Generics
{
    [MethodImpl(MethodImplOptions.NoInlining)]
    static bool IsString<T>() => typeof(T) == typeof(string);

    [MethodImpl(MethodImplOptions.NoInlining)]
    static T[] Make<T>(int length) => new T[length];

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Fill<T>(Pile<T> pile, T a, T b, T c)
    {
        pile.Push(a);
        pile.Push(b);
        pile.Push(c);
        return pile.Count;
    }

    public static bool Shared()
    {
        var strings = new Pile<string>();
        var objects = new Pile<object>();
        var numbers = new Pile<int>();
        return Fill(strings, "x", "y", "z") == 3 && strings.Pop() == "z" && strings.Pop() == "y" &&
            Fill(objects, "o", strings, objects) == 3 && objects.Pop() == objects &&
            Fill(numbers, 1, 2, 3) == 3 && numbers.Pop() == 3 &&
            IsString<string>() && !IsString<object>() && Make<string>(3).Length == 3 && Make<object>(2) is object[];
    }
}

sealed class Resource : IDisposable
{
    public bool Disposed;

    public void Dispose() => Disposed = true;
}

static unsafe class Flow
{
    static int s_finally;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Dense(int x)
    {
        switch (x)
        {
            case 0: return 10;
            case 1: return 11;
            case 2: return 12;
            case 3: return 13;
            case 4: return 14;
            case 5: return 15;
            case 6: return 16;
            case 7: return 17;
            case 8: return 18;
            case 9: return 19;
            default: return -1;
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Sparse(int x) => x switch
    {
        1 => 1,
        7 => 2,
        100 => 3,
        1000 => 4,
        65536 => 5,
        -5 => 6,
        _ => 0,
    };

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Finally(int x)
    {
        int result = 0;
        try
        {
            result = x * 2;
            if (x > 100)
                return -1;
        }
        finally
        {
            result++;
            s_finally++;
        }
        return result;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int ReturnInTry(int x)
    {
        try
        {
            return x + 1;
        }
        finally
        {
            s_finally += 10;
        }
    }

    public static bool DenseSwitch()
    {
        int total = 0;
        for (int x = -1; x <= 10; x++)
            total += (x + 2) * Dense(x);
        return total == 1012;
    }

    public static bool SparseSwitch()
    {
        int[] values = { 1, 7, 100, 1000, 65536, -5, 2, 0 };
        int total = 0;
        for (int i = 0; i < values.Length; i++)
            total += (i + 1) * Sparse(values[i]);
        return total == 91;
    }

    public static bool TryFinally()
    {
        s_finally = 0;
        return Finally(20) == 41 && ReturnInTry(5) == 6 && Finally(200) == -1 && s_finally == 12;
    }

    public static bool Using()
    {
        var first = new Resource();
        using (first)
        {
            if (first.Disposed)
                return false;
        }
        Resource second;
        {
            using var scoped = new Resource();
            second = scoped;
        }
        return first.Disposed && second.Disposed;
    }

    public static bool ConstantStackalloc()
    {
        Span<int> squares = stackalloc int[16];
        for (int i = 0; i < squares.Length; i++)
            squares[i] = i * i;
        int total = 0;
        foreach (int square in squares)
            total += square;
        return total == 1240;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    public static bool VariableStackalloc(int length)
    {
        byte* bytes = stackalloc byte[length];
        for (int i = 0; i < length; i++)
            bytes[i] = (byte)i;
        int total = 0;
        for (int i = 0; i < length; i++)
            total += bytes[i];
        return total == 666;
    }
}

static class Atomics
{
    static int s_flag;
    static object s_owner;

    public static bool VolatileAccess()
    {
        Volatile.Write(ref s_flag, 5);
        return Volatile.Read(ref s_flag) == 5;
    }

    public static bool InterlockedOperations()
    {
        int x = 0;
        long y = 0x100000000;
        bool ints = Interlocked.Increment(ref x) == 1 && Interlocked.Add(ref x, 10) == 11 &&
            Interlocked.Exchange(ref x, 3) == 11 && Interlocked.CompareExchange(ref x, 9, 3) == 3 &&
            Interlocked.CompareExchange(ref x, 1, 3) == 9 && x == 9;
        bool longs = Interlocked.Increment(ref y) == 0x100000001 &&
            Interlocked.CompareExchange(ref y, 5, 0x100000001) == 0x100000001 && y == 5;
        bool objects = Interlocked.CompareExchange(ref s_owner, "owner", null) == null &&
            (string)Interlocked.CompareExchange(ref s_owner, "other", null) == "owner";
        return ints && longs && objects;
    }
}

struct Key
{
    public int A;

    public override int GetHashCode() => A * 31;

    public override bool Equals(object other) => other is Key key && key.A == A;
}

static class Values
{
    [MethodImpl(MethodImplOptions.NoInlining)]
    static object Box<T>(T value) => value;

    public static bool Boxing()
    {
        object number = Box(42);
        object real = Box(3.5);
        int? some = 5;
        int? none = null;
        object boxedSome = some, boxedNone = none;
        return (int)number == 42 && number is int && (double)real == 3.5 && (int)boxedSome == 5 &&
            boxedNone == null;
    }

    public static bool UnboxingStubs()
    {
        object key = Box(new Key { A = 3 });
        IValue stored = new Stored { Number = 9 };
        return key.GetHashCode() == 93 && key.Equals(new Key { A = 3 }) && !key.Equals(new Key { A = 4 }) &&
            stored.Value() == 9;
    }
}

static class LongMath
{
    [MethodImpl(MethodImplOptions.NoInlining)]
    static long Multiply(long a, long b) => a * b;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static long Divide(long a, long b) => a / b;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static long Remainder(long a, long b) => a % b;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static ulong DivideUnsigned(ulong a, ulong b) => a / b;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static ulong RemainderUnsigned(ulong a, ulong b) => a % b;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static long ShiftLeft(long a, int n) => a << n;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static long ShiftRight(long a, int n) => a >> n;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static ulong ShiftRightUnsigned(ulong a, int n) => a >> n;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static double ToDouble(long a) => a;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static double ToDoubleUnsigned(ulong a) => a;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static long FromDouble(double a) => (long)a;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static ulong FromDoubleUnsigned(double a) => (ulong)a;

    public static bool Arithmetic() =>
        Multiply(0x123456789A, -0x1234567) == -1492500969808332790 &&
        ShiftLeft(0x0123456789ABCDEF, 36) == -7296712173873528832 && ShiftRight(-0x0123456789ABCDEF, 40) == -74566 &&
        ShiftRightUnsigned(0xFEDCBA9876543210, 33) == 2137939276;

    public static bool Division() =>
        Divide(0x7123456789ABCDEF, 0x12345) == 109333280513168 && Remainder(-0x7123456789ABCDEF, 0x12345) == -43807 &&
        DivideUnsigned(0xFEDCBA9876543210, 0x1234567) == 962072701408 &&
        RemainderUnsigned(0xFEDCBA9876543210, 0x1234567) == 14576;

    public static bool Conversions() =>
        ToDouble(0x123456789ABCDEF0) == 1.3117684674637903E+18 &&
        ToDoubleUnsigned(0xFEDCBA9876543210) == 1.8364758544493064E+19 &&
        FromDouble(-123456789012.75) == -123456789012 && FromDoubleUnsigned(1.8e19) == 18000000000000000000;
}
