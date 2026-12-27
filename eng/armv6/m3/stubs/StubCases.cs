// Code whose scan makes ILC create every kind of ARM stub that StubHost checks: static base helpers
// with and without lazy class constructors, thread statics, delegate constructors, virtual function
// resolution, generic dictionary lookups and unboxing stubs.
using System;
using System.Collections.Generic;

namespace M3
{
    public class LazyStatics
    {
        public static int Number = Environment.TickCount;
        public static object Reference = new object();
    }

    public class PlainStatics
    {
        public static int Number;
        public static object Reference;
    }

    public class ThreadStatics
    {
        [ThreadStatic] public static int Number;
        [ThreadStatic] public static object Reference;
    }

    public class LazyThreadStatics
    {
        [ThreadStatic] public static int Number;
        static LazyThreadStatics() { Number = Environment.TickCount; }
    }

    public interface IShape
    {
        int Area();
    }

    public struct Square : IShape
    {
        public int Side;
        public int Area() => Side * Side;
        public override int GetHashCode() => Side;
        public override bool Equals(object other) => other is Square square && square.Side == Side;
        public override string ToString() => "square";
    }

    public class Base
    {
        public virtual int Get() => 1;
    }

    public class Derived : Base
    {
        public override int Get() => 2;
    }

    public class Holder<T>
    {
        public static int Number = Environment.TickCount;
        public static T Value;
        [ThreadStatic] public static int PerThread;
        public static Type Kind() => typeof(T);
        public static List<T> Make() => new List<T>();
        public static Func<T, string> Describe() => item => item.ToString();
        public static int Count(IEnumerable<T> items) { int n = 0; foreach (T _ in items) n++; return n; }
    }

    public class PlainHolder<T>
    {
        public static int Number;
        [ThreadStatic] public static int PerThread;
    }

    public static class Cases
    {
        public static int LazyNumber() => LazyStatics.Number;
        public static object LazyReference() => LazyStatics.Reference;
        public static int PlainNumber() => PlainStatics.Number;
        public static object PlainReference() => PlainStatics.Reference;
        public static int ThreadNumber() => ThreadStatics.Number;
        public static object ThreadReference() => ThreadStatics.Reference;
        public static int LazyThreadNumber() => LazyThreadStatics.Number;
        public static Func<int> VirtualDelegate(Base b) => b.Get;
        public static Func<int> InterfaceDelegate(IShape shape) => shape.Area;
        public static Func<int> StaticDelegate() => PlainNumber;
        public static object Box(int side) => new Square { Side = side };
        public static int Generic<T>() => Holder<T>.Number + Holder<T>.PerThread + PlainHolder<T>.Number + PlainHolder<T>.PerThread;
        public static object GenericValue<T>() => Holder<T>.Value;
        public static Type GenericKind<T>() => Holder<T>.Kind();
        public static T[] GenericArray<T>(int length) => new T[length];
        public static IShape Shape(int side) => new Square { Side = side };

        public static int Instantiate()
        {
            int sum = Generic<string>() + Generic<object>() + Holder<string>.Count(Holder<string>.Make());
            sum += GenericValue<string>() is null ? 1 : 0;
            sum += GenericKind<string>().Name.Length + GenericArray<string>(2).Length;
            sum += Holder<object>.Describe()(sum).Length;
            return sum;
        }
    }
}
