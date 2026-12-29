// Threads, synchronization, the thread pool, async, garbage collection while threads run, exceptions
// on threads and calls from native code: one case per line, 'PASS <case>' or 'FAIL <case>'. The exit
// code is 0 only if every case passes. The amounts of work are small enough for a Raspberry Pi 1.
using System;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

static class Program
{
    static int s_failed;

    static void Report(string name, Func<bool> test)
    {
        bool passed;
        try
        {
            passed = test();
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"{name}: {e}");
            passed = false;
        }
        Console.WriteLine((passed ? "PASS " : "FAIL ") + name);
        if (!passed)
            s_failed++;
    }

    // Runs body(0) to body(count - 1), each on a new thread, and waits for them.
    public static void OnThreads(int count, Action<int> body)
    {
        var threads = new Thread[count];
        for (int i = 0; i < count; i++)
        {
            int index = i;
            threads[i] = new Thread(() => body(index));
            threads[i].Start();
        }
        foreach (Thread thread in threads)
            thread.Join();
    }

    static int Main()
    {
        Report("start-join", Basics.StartJoin);
        Report("thread-statics", Basics.ThreadStatics);
        Report("thread-locals", Basics.ThreadLocals);
        Report("cctor-race", Basics.CctorRace);
        Report("many-threads", Basics.ManyThreads);
        Report("sleep-interrupt", Basics.Interrupt);

        Report("interlocked-int", Atomics.Int32);
        Report("interlocked-long", Atomics.Int64);
        Report("interlocked-small", Atomics.Small);
        Report("interlocked-object", Atomics.Object);
        Report("long-not-torn", Atomics.NotTorn);

        Report("lock", Sync.Lock);
        Report("wait-pulse", Sync.WaitPulse);
        Report("events", Sync.Events);
        Report("semaphore", Sync.Semaphore);
        Report("barrier", Sync.Barrier);
        Report("reader-writer", Sync.ReaderWriter);

        Report("thread-pool", Pool.QueueWork);
        Report("task-run", Pool.TaskRun);
        Report("parallel-for", Pool.ParallelFor);
        Report("timer", Pool.Timer);
        Report("async", Pool.Async);
        Report("async-exception", Pool.AsyncException);

        Report("gc-suspends-loop", Collect.SuspendsLoop);
        Report("gc-suspends-calls", Collect.SuspendsCalls);
        Report("gc-hijacks-returns", Collect.HijacksReturns);
        Report("gc-under-load", Collect.UnderLoad);
        Report("finalizer", Collect.Finalizer);

        Report("catch", Exceptions.OnThreads);
        Report("catch-hardware", Exceptions.Hardware);

        Report("unmanaged-callback", Callbacks.FunctionPointer);
        Report("unmanaged-thread", Callbacks.UnmanagedThread);
        Report("delegate-callback", Callbacks.Delegate);
        Report("delegate-thunks", Callbacks.ManyDelegates);
        return s_failed == 0 ? 0 : 1;
    }
}

static class Basics
{
    [ThreadStatic]
    static int t_value;
    [ThreadStatic]
    static object t_object;
    static int s_cctorRuns;

    static class Slow
    {
        public static readonly int Value = Init();

        static int Init()
        {
            Thread.Sleep(20);
            return Interlocked.Increment(ref s_cctorRuns);
        }
    }

    public static bool StartJoin()
    {
        int result = 0;
        Program.OnThreads(1, _ => result = 42);
        return result == 42;
    }

    public static bool ThreadStatics()
    {
        t_value = -1;
        t_object = "main";
        int right = 0;
        Program.OnThreads(4, index =>
        {
            bool clean = t_value == 0 && t_object == null;
            t_object = new int[] { index };
            for (int i = 0; i < 100; i++)
            {
                t_value++;
                Thread.Yield();
            }
            if (clean && t_value == 100 && ((int[])t_object)[0] == index)
                Interlocked.Increment(ref right);
        });
        return right == 4 && t_value == -1 && (string)t_object == "main";
    }

    public static bool ThreadLocals()
    {
        var local = new ThreadLocal<int>(() => Environment.CurrentManagedThreadId);
        var flowing = new AsyncLocal<int> { Value = 3 };
        int main = local.Value, right = 0;
        Program.OnThreads(2, _ =>
        {
            if (local.Value != main && flowing.Value == 3)
                Interlocked.Increment(ref right);
            flowing.Value = 4;
        });
        return right == 2 && flowing.Value == 3;
    }

    public static bool CctorRace()
    {
        int sum = 0;
        Program.OnThreads(4, _ => Interlocked.Add(ref sum, Slow.Value));
        return s_cctorRuns == 1 && sum == 4;
    }

    public static bool ManyThreads()
    {
        int count = 0;
        for (int i = 0; i < 100; i++)
        {
            var thread = new Thread(() => Interlocked.Increment(ref count), 128 * 1024) { Name = "worker" };
            thread.Start();
            thread.Join();
        }
        return count == 100;
    }

    public static bool Interrupt()
    {
        bool interrupted = false;
        var thread = new Thread(() =>
        {
            try
            {
                Thread.Sleep(Timeout.Infinite);
            }
            catch (ThreadInterruptedException)
            {
                interrupted = true;
            }
        });
        thread.Start();
        thread.Interrupt();
        thread.Join();
        return interrupted;
    }
}

static class Atomics
{
    const int Rounds = 5000;
    static int s_int;
    static long s_long;
    static byte s_byte;
    static short s_short;
    static object s_object;

    public static bool Int32()
    {
        Program.OnThreads(4, index =>
        {
            for (int i = 0; i < Rounds; i++)
            {
                Interlocked.Increment(ref s_int);
                Interlocked.Add(ref s_int, 2);
                Interlocked.Decrement(ref s_int);
            }
        });
        return s_int == 4 * Rounds * 2;
    }

    public static bool Int64()
    {
        Program.OnThreads(4, index =>
        {
            for (int i = 0; i < Rounds; i++)
            {
                Interlocked.Add(ref s_long, 0x1_0000_0001);
                long old;
                do
                    old = Interlocked.Read(ref s_long);
                while (Interlocked.CompareExchange(ref s_long, old + 0x1_0000_0001, old) != old);
            }
        });
        return s_long == 0x1_0000_0001 * (4 * Rounds * 2);
    }

    public static bool Small()
    {
        Program.OnThreads(4, index =>
        {
            for (int i = 0; i < Rounds; i++)
            {
                byte oldByte;
                do
                    oldByte = Volatile.Read(ref s_byte);
                while (Interlocked.CompareExchange(ref s_byte, (byte)(oldByte + 1), oldByte) != oldByte);
                short oldShort;
                do
                    oldShort = Volatile.Read(ref s_short);
                while (Interlocked.CompareExchange(ref s_short, (short)(oldShort + 1), oldShort) != oldShort);
            }
        });
        return s_byte == unchecked((byte)(4 * Rounds)) && s_short == 4 * Rounds;
    }

    // A list built with CompareExchange, whose write barrier must keep every node alive.
    public static bool Object()
    {
        Program.OnThreads(4, index =>
        {
            for (int i = 0; i < 500; i++)
            {
                var node = new object[1];
                do
                    node[0] = Volatile.Read(ref s_object);
                while (Interlocked.CompareExchange(ref s_object, node, node[0]) != node[0]);
                if (i % 250 == 0)
                    GC.Collect(0);
            }
        });
        int length = 0;
        for (object node = s_object; node != null; node = ((object[])node)[0])
            length++;
        return length == 4 * 500;
    }

    public static bool NotTorn()
    {
        long value = 0;
        int torn = 0;
        Program.OnThreads(3, index =>
        {
            for (int i = 0; i < Rounds; i++)
            {
                uint half = (uint)(index * Rounds + i);
                Volatile.Write(ref value, (long)half << 32 | half);
                long read = Volatile.Read(ref value);
                if ((uint)read != (uint)(read >> 32))
                    Interlocked.Increment(ref torn);
            }
        });
        return torn == 0;
    }
}

static class Sync
{
    public static bool Lock()
    {
        object monitor = new();
        var section = new Lock();
        int first = 0, second = 0;
        Program.OnThreads(4, _ =>
        {
            for (int i = 0; i < 2000; i++)
            {
                lock (monitor)
                    first++;
                lock (section)
                    second++;
            }
        });
        return first == 8000 && second == 8000;
    }

    public static bool WaitPulse()
    {
        object monitor = new();
        int turn = 0, turns = 0;
        Program.OnThreads(2, index =>
        {
            for (int i = 0; i < 100; i++)
            {
                lock (monitor)
                {
                    while (turn != index)
                        Monitor.Wait(monitor);
                    turn = 1 - index;
                    turns++;
                    Monitor.PulseAll(monitor);
                }
            }
        });
        return turns == 200;
    }

    public static bool Events()
    {
        using var manual = new ManualResetEvent(false);
        using var automatic = new AutoResetEvent(false);
        var thread = new Thread(() =>
        {
            manual.WaitOne();
            automatic.Set();
        });
        thread.Start();
        bool timedOut = !automatic.WaitOne(20);
        manual.Set();
        bool set = automatic.WaitOne();
        thread.Join();
        return timedOut && set && !automatic.WaitOne(0);
    }

    public static bool Semaphore()
    {
        using var semaphore = new SemaphoreSlim(2);
        int inside = 0, tooMany = 0, passes = 0;
        Program.OnThreads(4, _ =>
        {
            for (int i = 0; i < 50; i++)
            {
                semaphore.Wait();
                if (Interlocked.Increment(ref inside) > 2)
                    Interlocked.Increment(ref tooMany);
                Thread.Yield();
                Interlocked.Decrement(ref inside);
                Interlocked.Increment(ref passes);
                semaphore.Release();
            }
        });
        return tooMany == 0 && passes == 200;
    }

    public static bool Barrier()
    {
        int arrived = 0, wrong = 0;
        using var barrier = new Barrier(3, b =>
        {
            if (arrived != 3 * (b.CurrentPhaseNumber + 1))
                wrong++;
        });
        Program.OnThreads(3, _ =>
        {
            for (int i = 0; i < 30; i++)
            {
                Interlocked.Increment(ref arrived);
                barrier.SignalAndWait();
            }
        });
        return arrived == 90 && wrong == 0;
    }

    public static bool ReaderWriter()
    {
        using var rw = new ReaderWriterLockSlim();
        int a = 0, b = 0, wrong = 0;
        Program.OnThreads(4, index =>
        {
            for (int i = 0; i < 200; i++)
            {
                if (index == 0)
                {
                    rw.EnterWriteLock();
                    a++;
                    Thread.Yield();
                    b++;
                    rw.ExitWriteLock();
                }
                else
                {
                    rw.EnterReadLock();
                    if (a != b)
                        Interlocked.Increment(ref wrong);
                    rw.ExitReadLock();
                }
            }
        });
        return a == 200 && wrong == 0;
    }
}

static class Pool
{
    public static bool QueueWork()
    {
        using var done = new CountdownEvent(50);
        int count = 0;
        for (int i = 0; i < 50; i++)
        {
            ThreadPool.QueueUserWorkItem(_ =>
            {
                Interlocked.Increment(ref count);
                done.Signal();
            });
        }
        done.Wait();
        return count == 50;
    }

    public static bool TaskRun() => Task.Run(() => 42).ContinueWith(task => task.Result + 1).Result == 43;

    public static bool ParallelFor()
    {
        long sum = 0;
        Parallel.For(0, 1000, i => Interlocked.Add(ref sum, i));
        return sum == 499500;
    }

    public static bool Timer()
    {
        using var done = new ManualResetEvent(false);
        int ticks = 0;
        using var timer = new Timer(_ =>
        {
            if (Interlocked.Increment(ref ticks) == 3)
                done.Set();
        }, null, 5, 5);
        return done.WaitOne(10000);
    }

    static async Task<int> Depth(int depth)
    {
        if (depth == 0)
        {
            await Task.Yield();
            return 0;
        }
        return await Depth(depth - 1) + 1;
    }

    static async Task<bool> AsyncCore()
    {
        await Task.Delay(10);
        int[] depths = await Task.WhenAll(Depth(5), Depth(10), Depth(20));
        using var semaphore = new SemaphoreSlim(1);
        int count = 0;
        async Task Work()
        {
            for (int i = 0; i < 50; i++)
            {
                await semaphore.WaitAsync();
                count++;
                await Task.Yield();
                semaphore.Release();
            }
        }
        await Task.WhenAll(Work(), Work(), Work());
        return depths[0] + depths[1] + depths[2] == 35 && count == 150;
    }

    public static bool Async() => AsyncCore().Result;

    static async Task<bool> AsyncExceptionCore()
    {
        bool caught = false, canceled = false;
        try
        {
            await Task.Run(() => throw new InvalidOperationException("task"));
        }
        catch (InvalidOperationException e)
        {
            caught = e.Message == "task";
        }
        using var source = new CancellationTokenSource(10);
        try
        {
            await Task.Delay(Timeout.Infinite, source.Token);
        }
        catch (OperationCanceledException)
        {
            canceled = true;
        }
        return caught && canceled;
    }

    public static bool AsyncException() => AsyncExceptionCore().Result;
}

static class Collect
{
    static volatile bool s_stop;
    static int s_finalized;

    sealed class Node
    {
        public Node Next;
        public int Value;
        public long Wide;
        public double Real;
    }

    sealed class Finalizable
    {
        ~Finalizable() => Interlocked.Increment(ref s_finalized);
    }

    // A loop without calls or allocations, which the runtime must stop with a signal.
    public static bool SuspendsLoop()
    {
        s_stop = false;
        int spins = 0;
        var thread = new Thread(() =>
        {
            int count = 0;
            while (!s_stop)
                count++;
            spins = count;
        });
        thread.Start();
        for (int i = 0; i < 10; i++)
        {
            Thread.Sleep(2);
            GC.Collect();
        }
        s_stop = true;
        thread.Join();
        return spins != 0;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Fibonacci(int n) => n < 2 ? n : Fibonacci(n - 1) + Fibonacci(n - 2);

    // Recursion without a loop, which the runtime stops by replacing a return address: it would take
    // long to stop at one of the few safe points by chance.
    public static bool SuspendsCalls()
    {
        s_stop = false;
        int wrong = 0;
        var thread = new Thread(() =>
        {
            while (!s_stop)
            {
                if (Fibonacci(20) != 6765)
                    wrong++;
            }
        });
        thread.Start();
        long start = Environment.TickCount64;
        for (int i = 0; i < 50; i++)
        {
            GC.Collect(0);
            Thread.Sleep(1);
        }
        long time = Environment.TickCount64 - start;
        s_stop = true;
        thread.Join();
        return wrong == 0 && time < 20000;
    }

    struct Doubles
    {
        public double A, B, C, D;
    }

    struct Large
    {
        public object A;
        public int B;
        public object C;
    }

    // Methods that return each kind of value, the only reference to an object among them, and keep one in a
    // register across a call. The arguments keep the JIT from evaluating them early.
    [MethodImpl(MethodImplOptions.NoInlining)]
    static object ReturnObject(int depth, int value) => depth == 0 ? new int[] { value } : ReturnObject(depth - 1, value);

    [MethodImpl(MethodImplOptions.NoInlining)]
    static object PassObject(object o, int depth)
    {
        if (depth != 0 && PassObject(null, depth - 1) != null)
            return null;
        return o;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static ref int PassByref(ref int r, int depth)
    {
        if (depth != 0)
            return ref PassByref(ref r, depth - 1);
        return ref r;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static ref int ReturnByref(int value) => ref PassByref(ref new int[] { 0, value }[1], 3);

    [MethodImpl(MethodImplOptions.NoInlining)]
    static long ReturnLong(int depth, long value) => depth == 0 ? value : ReturnLong(depth - 1, value + 0x1_0000_0001);

    [MethodImpl(MethodImplOptions.NoInlining)]
    static float ReturnFloat(int depth, float value) => depth == 0 ? value : ReturnFloat(depth - 1, value + 0.5f);

    [MethodImpl(MethodImplOptions.NoInlining)]
    static Doubles ReturnDoubles(int depth, double value)
    {
        if (depth == 0)
            return new Doubles { A = value, B = value + 1, C = value + 2, D = value + 3 };
        Doubles result = ReturnDoubles(depth - 1, value);
        result.D += 1;
        return result;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static Large ReturnLarge(int depth, int value)
    {
        if (depth == 0)
            return new Large { A = new int[] { value }, B = value, C = new int[] { value + 1 } };
        Large result = ReturnLarge(depth - 1, value);
        result.B++;
        return result;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static unsafe int WithLocalloc(int length, int value)
    {
        int* buffer = stackalloc int[length];
        buffer[length - 1] = value;
        object kept = ReturnObject(1, value);
        return buffer[length - 1] + ((int[])kept)[0];
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int WithLargeFrame(int value)
    {
        MoreThanAPage local = default;
        SetLast(ref local, value);
        object kept = ReturnObject(1, value);
        return local[1099] + ((int[])kept)[0];
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static void SetLast(ref MoreThanAPage local, int value) => local[1099] = value;

    // The prolog of a method with such a local probes the stack.
    [InlineArray(1100)]
    struct MoreThanAPage
    {
        int _element;
    }

    public static bool HijacksReturns()
    {
        s_stop = false;
        int wrong = 0;
        var threads = new Thread[2];
        for (int t = 0; t < threads.Length; t++)
        {
            threads[t] = new Thread(() =>
            {
                for (int i = 0; !s_stop; i++)
                {
                    bool right = ((int[])ReturnObject(5, i))[0] == i;
                    right &= ((int[])PassObject(new int[] { i }, 4))[0] == i;
                    right &= ReturnByref(i) == i;
                    right &= ReturnLong(5, i) == i + 5 * 0x1_0000_0001;
                    right &= ReturnFloat(5, i & 0xFFFF) == (i & 0xFFFF) + 2.5f;
                    Doubles doubles = ReturnDoubles(5, i);
                    right &= doubles.A == i && doubles.B == i + 1.0 && doubles.C == i + 2.0 && doubles.D == i + 8.0;
                    Large large = ReturnLarge(5, i);
                    right &= ((int[])large.A)[0] == i && large.B == i + 5 && ((int[])large.C)[0] == i + 1;
                    right &= WithLocalloc(10 + (i & 31), i) == 2 * i;
                    right &= WithLargeFrame(i) == 2 * i;
                    if (!right)
                        Interlocked.Increment(ref wrong);
                }
            });
            threads[t].Start();
        }
        for (int i = 0; i < 150; i++)
        {
            GC.Collect(i % 10 == 0 ? 2 : 0);
            Thread.Sleep(i % 2);
        }
        s_stop = true;
        foreach (Thread thread in threads)
            thread.Join();
        return wrong == 0;
    }

    // Threads build and check lists while the main thread collects every generation.
    public static bool UnderLoad()
    {
        s_stop = false;
        int wrong = 0;
        var threads = new Thread[4];
        for (int t = 0; t < threads.Length; t++)
        {
            int seed = t;
            threads[t] = new Thread(() =>
            {
                var kept = new List<Node>();
                for (int round = seed; !s_stop; round++)
                {
                    int length = round % 100 + 1;
                    Node head = null;
                    for (int i = 0; i < length; i++)
                        head = new Node { Next = head, Value = i, Wide = (long)i << 33, Real = i * 0.5 };
                    kept.Add(head);
                    int expected = length;
                    for (Node node = kept[kept.Count / 2]; node != null; node = node.Next)
                    {
                        if (node.Wide != (long)node.Value << 33 || node.Real != node.Value * 0.5)
                            Interlocked.Increment(ref wrong);
                    }
                    for (Node node = head; node != null; node = node.Next)
                    {
                        if (node.Value != --expected)
                            Interlocked.Increment(ref wrong);
                    }
                    if (expected != 0)
                        Interlocked.Increment(ref wrong);
                    if (kept.Count == 40)
                        kept.Clear();
                }
            });
            threads[t].Start();
        }
        for (int i = 0; i < 60; i++)
        {
            GC.Collect(i % 3);
            Thread.Sleep(1);
        }
        s_stop = true;
        foreach (Thread thread in threads)
            thread.Join();
        return wrong == 0;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static void MakeGarbage()
    {
        for (int i = 0; i < 100; i++)
            new Finalizable();
    }

    // A stack slot may keep a few objects alive.
    public static bool Finalizer()
    {
        MakeGarbage();
        GC.Collect();
        GC.WaitForPendingFinalizers();
        return s_finalized >= 90;
    }
}

static class Exceptions
{
    static int s_finallys;

    static int Deep(int depth)
    {
        if (depth == 0)
            throw new InvalidOperationException("deep");
        try
        {
            return Deep(depth - 1) + 1;
        }
        finally
        {
            Interlocked.Increment(ref s_finallys);
        }
    }

    public static bool OnThreads()
    {
        int caught = 0;
        Program.OnThreads(4, _ =>
        {
            for (int i = 0; i < 20; i++)
            {
                try
                {
                    Deep(10);
                }
                catch (InvalidOperationException e) when (e.Message == "deep")
                {
                    Interlocked.Increment(ref caught);
                }
                if (i % 10 == 0)
                    GC.Collect(0);
            }
        });
        return caught == 80 && s_finallys == 800;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Length(string text) => text.Length;

    [MethodImpl(MethodImplOptions.NoInlining)]
    static int Divide(int a, int b) => a / b;

    public static bool Hardware()
    {
        int nulls = 0, divides = 0;
        Program.OnThreads(4, _ =>
        {
            for (int i = 0; i < 20; i++)
            {
                try
                {
                    Length(null);
                }
                catch (NullReferenceException)
                {
                    Interlocked.Increment(ref nulls);
                }
                try
                {
                    Divide(1, i - i);
                }
                catch (DivideByZeroException)
                {
                    Interlocked.Increment(ref divides);
                }
            }
        });
        return nulls == 80 && divides == 80;
    }
}

static unsafe class Callbacks
{
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    delegate int Comparer(int* a, int* b);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    delegate double Mixed(double a, long b, float c, int d);

    [DllImport("libc", EntryPoint = "qsort")]
    static extern void SortWithDelegate(int* items, nint count, nint size, Comparer comparer);
    [DllImport("libc", EntryPoint = "qsort")]
    static extern void SortWithPointer(int* items, nint count, nint size, delegate* unmanaged[Cdecl]<int*, int*, int> comparer);
    [DllImport("libc")]
    static extern int pthread_create(nint* thread, void* attributes, delegate* unmanaged[Cdecl]<void*, void*> start, void* argument);
    [DllImport("libc")]
    static extern int pthread_join(nint thread, void** result);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    static int Compare(int* a, int* b) => *a - *b;

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    static void* ThreadStart(void* argument)
    {
        GC.Collect();
        return (void*)((nint)argument + new int[] { 1 }[0]);
    }

    public static bool FunctionPointer()
    {
        int* items = stackalloc int[] { 3, 1, 2 };
        SortWithPointer(items, 3, sizeof(int), &Compare);
        return items[0] == 1 && items[1] == 2 && items[2] == 3;
    }

    // A thread that the runtime did not create.
    public static bool UnmanagedThread()
    {
        nint thread;
        void* result;
        return pthread_create(&thread, null, &ThreadStart, (void*)7) == 0 && pthread_join(thread, &result) == 0 && (nint)result == 8;
    }

    public static bool Delegate()
    {
        int sign = -1;
        int* items = stackalloc int[] { 3, 1, 2 };
        SortWithDelegate(items, 3, sizeof(int), (a, b) => sign * (*a - *b));
        Mixed mixed = (a, b, c, d) => a + b + c + d;
        var pointer = (delegate* unmanaged[Cdecl]<double, long, float, int, double>)Marshal.GetFunctionPointerForDelegate(mixed);
        double sum = pointer(1.5, 1L << 33, 0.25f, 7);
        GC.KeepAlive(mixed);
        return items[0] == 3 && items[1] == 2 && items[2] == 1 && sum == 8589934600.75;
    }

    // More delegates than one page of thunks holds, called from several threads.
    public static bool ManyDelegates()
    {
        const int Count = 1200;
        var delegates = new Comparer[Count];
        var pointers = new nint[Count];
        int wrong = 0;
        for (int i = 0; i < Count; i++)
        {
            int number = i;
            delegates[i] = (a, b) => *a + number;
            pointers[i] = Marshal.GetFunctionPointerForDelegate(delegates[i]);
        }
        Program.OnThreads(3, index =>
        {
            for (int i = index; i < Count; i++)
            {
                if (((delegate* unmanaged[Cdecl]<int*, int*, int>)pointers[i])(&index, null) != index + i)
                    Interlocked.Increment(ref wrong);
                if (!ReferenceEquals(Marshal.GetDelegateForFunctionPointer<Comparer>(pointers[i]), delegates[i]))
                    Interlocked.Increment(ref wrong);
            }
        });
        return wrong == 0;
    }
}
