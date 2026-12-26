// Lets the CodeGenBringUpTests sources compile without the xunit package. The corpus only
// compiles the tests, so the stubs do nothing.
namespace Xunit;

[System.AttributeUsage(System.AttributeTargets.Method)]
internal sealed class FactAttribute : System.Attribute
{
}

[System.AttributeUsage(System.AttributeTargets.Method)]
internal sealed class TheoryAttribute : System.Attribute
{
}

[System.AttributeUsage(System.AttributeTargets.Method, AllowMultiple = true)]
internal sealed class InlineDataAttribute : System.Attribute
{
    public InlineDataAttribute(params object[] data)
    {
    }
}

internal static class Assert
{
    public static void Equal<T>(T expected, T actual)
    {
    }

    public static void Throws<T>(System.Action action)
        where T : System.Exception
    {
    }
}
