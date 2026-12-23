using System.Runtime.InteropServices;
using System.Threading;
Console.WriteLine($"NativeAOT smoke: {RuntimeInformation.ProcessArchitecture}");
if (RuntimeInformation.ProcessArchitecture != Architecture.Arm) return 1;
long n = 0;
Parallel.For(0, 1000, _ => Interlocked.Increment(ref n));
if (n != 1000) return 2;
var values = Enumerable.Range(0, 128).Select(x => new byte[x + 1]).ToArray();
GC.Collect();
if (values[127].Length != 128) return 3;
try { throw new InvalidOperationException("expected"); }
catch (InvalidOperationException ex) when (ex.Message == "expected") { }
Console.WriteLine("PASS managed smoke");
return 0;
