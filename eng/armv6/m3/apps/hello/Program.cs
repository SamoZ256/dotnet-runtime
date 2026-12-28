// The first output through System.Console: the terminal and signal handling setup of its first
// write, a synchronized StreamWriter with the UTF-8 encoder, and the SafeFileHandle of stdout.
static class Program
{
    static void Main() => System.Console.WriteLine("Hello, World!");
}
