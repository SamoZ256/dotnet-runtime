// Greets the board it runs on and prints what the device tree, the kernel and the C library say
// about it, through System.Console. With arguments, it prints them in place of the greeting.
// Files are read only if they exist and numbers parsed with TryParse, so that no exception is
// thrown on any machine.
using System;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;

static unsafe class Program
{
    const nuint AT_PLATFORM = 15, AT_HWCAP = 16;
    const int SC_CLK_TCK = 2, UtsFieldLength = 65;

    // The bits of AT_HWCAP on 32-bit ARM, named as /proc/cpuinfo names them (asm/hwcap.h).
    static readonly string[] s_hwcaps =
    {
        "swp", "half", "thumb", "26bit", "fastmult", "fpa", "vfp", "edsp", "java", "iwmmxt", "crunch", "thumbee",
        "neon", "vfpv3", "vfpv3d16", "tls", "vfpv4", "idiva", "idivt", "vfpd32", "lpae", "evtstrm",
    };

    [DllImport("libc")]
    static extern nuint getauxval(nuint type);

    [DllImport("libc")]
    static extern byte* gnu_get_libc_version();

    [DllImport("libc")]
    static extern int uname(byte* name);

    [DllImport("libc")]
    static extern nint sysconf(int name);

    static int Main(string[] args)
    {
        string board = ReadText("/proc/device-tree/model")?.TrimEnd('\0', '\n') ?? "an unknown board";
        Console.WriteLine(args.Length > 0 ? string.Join(' ', args) : $"Hello from .NET on {board}!");
        Console.WriteLine();
        Line("Board", board);
        Line("CPU", $"{Marshal.PtrToStringUTF8((nint)getauxval(AT_PLATFORM)) ?? "unknown"}: {HwcapNames(getauxval(AT_HWCAP))}");
        Line("Processors", Environment.ProcessorCount.ToString(CultureInfo.InvariantCulture));
        Line("Memory", MemTotal());
        Line("OS", RuntimeInformation.OSDescription);
        Line("Kernel", Kernel());
        Line("C library", $"glibc {Marshal.PtrToStringUTF8((nint)gnu_get_libc_version())}");
        Line("Runtime", $"{RuntimeInformation.FrameworkDescription}, NativeAOT, {RuntimeInformation.ProcessArchitecture}");
        Line("Started", SinceExec());
        Line("GCs", GC.CollectionCount(0).ToString(CultureInfo.InvariantCulture));
        return 0;
    }

    static void Line(string label, string value) => Console.WriteLine($"{label,-11} {value}");

    static string ReadText(string path) => File.Exists(path) ? File.ReadAllText(path) : null;

    static string HwcapNames(nuint hwcap)
    {
        var names = new System.Text.StringBuilder();
        for (int bit = 0; bit < 32; bit++)
        {
            if ((hwcap & ((nuint)1 << bit)) == 0)
                continue;
            if (names.Length > 0)
                names.Append(' ');
            names.Append(bit < s_hwcaps.Length ? s_hwcaps[bit] : $"bit{bit}");
        }
        return names.Length > 0 ? names.ToString() : "none";
    }

    static string Kernel()
    {
        byte* name = stackalloc byte[6 * UtsFieldLength];
        if (uname(name) != 0)
            return "unknown";
        static string Field(byte* name, int index) => Marshal.PtrToStringUTF8((nint)(name + index * UtsFieldLength));
        return $"{Field(name, 0)} {Field(name, 2)} {Field(name, 4)}";
    }

    static string MemTotal()
    {
        string meminfo = ReadText("/proc/meminfo");
        int start = meminfo?.IndexOf("MemTotal:", StringComparison.Ordinal) ?? -1;
        if (start < 0)
            return "unknown";
        int end = meminfo.IndexOf('\n', start);
        string value = meminfo.Substring(start + 9, (end < 0 ? meminfo.Length : end) - start - 9).Trim();
        return value.EndsWith(" kB", StringComparison.Ordinal) &&
            long.TryParse(value.AsSpan(0, value.Length - 3), NumberStyles.None, CultureInfo.InvariantCulture, out long kb)
            ? $"{kb / 1024} MB"
            : value;
    }

    // The time from exec to now: the start time of the process in /proc/self/stat, in clock ticks
    // since boot, against the time since boot in /proc/uptime.
    static string SinceExec()
    {
        string stat = ReadText("/proc/self/stat"), uptime = ReadText("/proc/uptime");
        int comm = stat?.LastIndexOf(')') ?? -1;
        if (comm < 0 || uptime is null)
            return "unknown";
        string[] fields = stat.Substring(comm + 2).Split(' ');
        string[] seconds = uptime.Split(' ');
        long ticks = sysconf(SC_CLK_TCK);
        if (fields.Length < 20 || ticks <= 0 ||
            !long.TryParse(fields[19], NumberStyles.None, CultureInfo.InvariantCulture, out long start) ||
            !double.TryParse(seconds[0], NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out double now))
            return "unknown";
        long milliseconds = (long)(now * 1000) - start * 1000 / ticks;
        return milliseconds >= 0 ? $"{milliseconds} ms after exec" : "unknown";
    }
}
