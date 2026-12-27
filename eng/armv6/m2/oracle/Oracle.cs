// Runs the M2 corpus methods on the host runtime to produce the expected results of the
// execution harness, and lists the methods of the corpus with the IL features that decide
// whether the ARMv6 JIT can compile them in M2.
//
//   Oracle list ASSEMBLY...
//       One JSON object per line for each method declared in ASSEMBLY. 'visible' methods can be
//       called from another assembly: they, their types and their parameter types are public.
//   Oracle run MANIFEST CORPUS_DIR OUTPUT [SEED]
//       Runs every row of MANIFEST that compiles at some optimization level ('ok',
//       'ok:...' or 'nyi:.../ok') and whose vectors are not 'none:...' on its input
//       vectors and writes them with the results to OUTPUT (JSON). Values are the bit
//       patterns of the managed values in hex: integers zero-extended to their width,
//       floats as their IEEE encoding.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.InteropServices;
using System.Text;

static class Oracle
{
    static int Main(string[] args)
    {
        if (args.Length >= 2 && args[0] == "list")
        {
            foreach (string path in args.Skip(1))
            {
                List(Assembly.LoadFrom(Path.GetFullPath(path)));
            }
            return 0;
        }
        if (args.Length is 4 or 5 && args[0] == "run")
        {
            ulong seed = args.Length == 5 ? ulong.Parse(args[4], CultureInfo.InvariantCulture) : 1;
            return Run(args[1], args[2], args[3], seed);
        }
        Console.Error.WriteLine("Usage: Oracle list ASSEMBLY... | Oracle run MANIFEST CORPUS_DIR OUTPUT [SEED]");
        return 2;
    }

    const BindingFlags Declared = BindingFlags.DeclaredOnly | BindingFlags.Public | BindingFlags.NonPublic |
                                  BindingFlags.Static | BindingFlags.Instance;

    static void List(Assembly assembly)
    {
        string name = assembly.GetName().Name!;
        foreach (Type type in assembly.GetTypes().OrderBy(t => t.MetadataToken))
        {
            var methods = type.GetMethods(Declared).Cast<MethodBase>()
                .Concat(type.GetConstructors(Declared))
                .Where(m => m.GetMethodBody() != null)
                .OrderBy(m => m.MetadataToken)
                .ToList();
            var overloads = new Dictionary<string, int>();
            foreach (MethodBase method in methods)
            {
                overloads[method.Name] = overloads.GetValueOrDefault(method.Name) + 1;
                var json = new Json();
                json.Add("assembly", name);
                json.Add("type", type.FullName!);
                json.Add("method", method.Name);
                json.Add("overload", overloads[method.Name]);
                json.Add("signature", Signature(method));
                json.Add("generic", method.ContainsGenericParameters);
                json.Add("visible", method.IsPublic && type.IsVisible && method.GetParameters()
                    .All(p => (p.ParameterType.IsByRef ? p.ParameterType.GetElementType()! : p.ParameterType).IsVisible));
                json.Add("features", IlScanner.Scan(method));
                Console.WriteLine(json);
            }
        }
    }

    // Signature tokens: bool, char, int8, uint8, int16, uint16, int32, uint32, int64, uint64,
    // float32, float64, nint, nuint, void; 'ref T' for byrefs, 'ptr T' for pointers; other
    // types by name. Instance methods start with 'instance '.
    static string Signature(MethodBase method)
    {
        Type returnType = method is MethodInfo info ? info.ReturnType : typeof(void);
        string parameters = string.Join(",", method.GetParameters().Select(p => TypeToken(p.ParameterType)));
        return (method.IsStatic ? "" : "instance ") + TypeToken(returnType) + "(" + parameters + ")";
    }

    static string TypeToken(Type type)
    {
        if (type.IsByRef)
            return "ref " + TypeToken(type.GetElementType()!);
        if (type.IsPointer)
            return "ptr " + TypeToken(type.GetElementType()!);
        if (type == typeof(void)) return "void";
        if (type == typeof(bool)) return "bool";
        if (type == typeof(char)) return "char";
        if (type == typeof(sbyte)) return "int8";
        if (type == typeof(byte)) return "uint8";
        if (type == typeof(short)) return "int16";
        if (type == typeof(ushort)) return "uint16";
        if (type == typeof(int)) return "int32";
        if (type == typeof(uint)) return "uint32";
        if (type == typeof(long)) return "int64";
        if (type == typeof(ulong)) return "uint64";
        if (type == typeof(float)) return "float32";
        if (type == typeof(double)) return "float64";
        if (type == typeof(IntPtr)) return "nint";
        if (type == typeof(UIntPtr)) return "nuint";
        return (type.IsValueType ? "valuetype " : "class ") + type.FullName;
    }

    sealed class Row
    {
        public string Id = "", Type = "", Method = "", Signature = "", Status = "", Vectors = "";
    }

    static List<Row> ReadManifest(string path)
    {
        var rows = new List<Row>();
        string[] header = Array.Empty<string>();
        foreach (string line in File.ReadLines(path))
        {
            if (line.Length == 0 || line.StartsWith('#'))
                continue;
            string[] cells = line.Split('\t');
            if (header.Length == 0)
            {
                header = cells;
                continue;
            }
            string Cell(string name) => cells[Array.IndexOf(header, name)];
            rows.Add(new Row
            {
                Id = Cell("id"), Type = Cell("type"), Method = Cell("method"), Signature = Cell("signature"),
                Status = Cell("status"), Vectors = Cell("vectors"),
            });
        }
        return rows;
    }

    static int Run(string manifestPath, string corpus, string output, ulong seed)
    {
        var assemblies = new Dictionary<string, Assembly>();
        var json = new StringBuilder();
        json.Append("{\"seed\": ").Append(seed).Append(", \"methods\": {");
        int errors = 0, methods = 0, vectors = 0;
        foreach (Row row in ReadManifest(manifestPath))
        {
            bool compiles = row.Status == "ok" || row.Status.StartsWith("ok:", StringComparison.Ordinal) ||
                            row.Status.EndsWith("/ok", StringComparison.Ordinal);
            if (!compiles || row.Vectors.StartsWith("none", StringComparison.Ordinal))
                continue;
            int comma = row.Type.LastIndexOf(',');
            string assemblyName = row.Type[(comma + 1)..].Trim();
            if (!assemblies.TryGetValue(assemblyName, out Assembly? assembly))
            {
                assembly = Assembly.LoadFrom(Path.GetFullPath(Path.Combine(corpus, assemblyName + ".dll")));
                assemblies.Add(assemblyName, assembly);
            }
            Type type = assembly.GetType(row.Type[..comma].Trim(), throwOnError: true)!;
            MethodInfo? method = type.GetMethods(Declared)
                .FirstOrDefault(m => m.Name == row.Method && Signature(m) == row.Signature);
            if (method == null)
            {
                Console.Error.WriteLine($"{row.Id}: no method {row.Method} with signature {row.Signature} in {row.Type}");
                errors++;
                continue;
            }
            try
            {
                string results = RunMethod(row, method, seed, ref vectors);
                json.Append(methods++ == 0 ? "\n" : ",\n").Append(Json.Quote(row.Id)).Append(": ").Append(results);
            }
            catch (Exception e)
            {
                Console.Error.WriteLine($"{row.Id}: {e.Message}");
                errors++;
            }
        }
        json.Append("\n}}\n");
        File.WriteAllText(output, json.ToString());
        Console.WriteLine($"{methods} methods, {vectors} vectors, {errors} errors");
        return errors == 0 ? 0 : 1;
    }

    static string RunMethod(Row row, MethodInfo method, ulong seed, ref int total)
    {
        ParameterInfo[] parameters = method.GetParameters();
        Type[] types = parameters.Select(p => p.ParameterType.IsByRef ? p.ParameterType.GetElementType()! : p.ParameterType).ToArray();
        for (int i = 0; i < types.Length; i++)
        {
            if (!Values.IsSupported(types[i]) && !(parameters[i].ParameterType.IsByRef && Values.IsBlittableStruct(types[i])))
                throw new NotSupportedException($"unsupported parameter type {types[i]}; mark the row 'none:<reason>'");
        }
        if (method.ReturnType != typeof(void) && !Values.IsSupported(method.ReturnType))
            throw new NotSupportedException($"unsupported return type {method.ReturnType}; mark the row 'none:<reason>'");
        (long lo, long hi)? range = null;
        if (row.Vectors.StartsWith("range:", StringComparison.Ordinal))
        {
            string[] bounds = row.Vectors["range:".Length..].Split("..");
            range = (long.Parse(bounds[0], CultureInfo.InvariantCulture), long.Parse(bounds[1], CultureInfo.InvariantCulture));
        }
        else if (row.Vectors != "auto")
        {
            throw new FormatException($"unknown vectors '{row.Vectors}'");
        }
        var random = new SplitMix64(seed ^ Fnv1a(row.Id));
        var json = new StringBuilder();
        json.Append("{\"signature\": ").Append(Json.Quote(row.Signature)).Append(", \"vectors\": [");
        int count = 0;
        foreach (object[] vector in Values.Vectors(types, range, random))
        {
            object[] arguments = vector.Select(Values.Copy).ToArray();
            string[] inputs = arguments.Select(Values.Hex).ToArray();
            object? result;
            try
            {
                result = method.Invoke(null, arguments);
            }
            catch (TargetInvocationException e)
            {
                throw new InvalidOperationException($"threw {e.InnerException!.GetType().Name} for ({string.Join(", ", inputs)})");
            }
            json.Append(count++ == 0 ? "\n  " : ",\n  ");
            json.Append("{\"args\": [").Append(string.Join(", ", inputs)).Append(']');
            json.Append(", \"ret\": ").Append(method.ReturnType == typeof(void) ? "null" : Values.Hex(result!));
            var outs = parameters.Select((p, i) => p.ParameterType.IsByRef ? Values.Out(arguments[i]) : "null");
            json.Append(", \"out\": [").Append(string.Join(", ", outs)).Append("]}");
        }
        json.Append("]}");
        total += count;
        return json.ToString();
    }

    static ulong Fnv1a(string text)
    {
        ulong hash = 14695981039346656037;
        foreach (char c in text)
        {
            hash = (hash ^ c) * 1099511628211;
        }
        return hash;
    }
}

// Finds the IL features that make the ARM32 JIT emit a call, a helper call, a relocation, a
// throw block or a memory barrier. A stack simulation gives the operand types where they
// matter: integer division and remainder, long multiplications that are not widening, long
// shifts by a variable count and conversions between long and floating point all become
// helper calls.
static class IlScanner
{
    enum Kind { I4, I8, F, Ptr, Other }

    readonly record struct Slot(Kind Kind, bool Widened = false, bool Constant = false);

    static readonly Dictionary<short, OpCode> s_opcodes = typeof(OpCodes)
        .GetFields(BindingFlags.Public | BindingFlags.Static)
        .Select(f => (OpCode)f.GetValue(null)!)
        .ToDictionary(o => o.Value);

    static Kind KindOf(Type t)
    {
        if (t.IsGenericParameter)
            return Kind.Other;
        if (t.IsEnum)
            t = Enum.GetUnderlyingType(t);
        if (t.IsByRef || t.IsPointer || !t.IsValueType || t == typeof(IntPtr) || t == typeof(UIntPtr))
            return Kind.Ptr;
        if (t == typeof(long) || t == typeof(ulong))
            return Kind.I8;
        if (t == typeof(float) || t == typeof(double))
            return Kind.F;
        return t.IsPrimitive ? Kind.I4 : Kind.Other;
    }

    static Kind SuffixKind(string op)
    {
        string suffix = op[(op.LastIndexOf('.') + 1)..];
        return suffix switch
        {
            "i8" or "u8" => Kind.I8,
            "r4" or "r8" => Kind.F,
            "i" or "ref" => Kind.Ptr,
            _ => Kind.I4,
        };
    }

    public static List<string> Scan(MethodBase method)
    {
        var features = new SortedSet<string>(StringComparer.Ordinal);
        MethodBody body = method.GetMethodBody()!;
        byte[] il = body.GetILAsByteArray()!;
        Module module = method.Module;
        Type[] typeArgs = method.DeclaringType!.IsGenericType ? method.DeclaringType.GetGenericArguments() : Type.EmptyTypes;
        Type[] methodArgs = method.IsGenericMethod ? method.GetGenericArguments() : Type.EmptyTypes;
        ParameterInfo[] parameters = method.GetParameters();
        bool returns = method is MethodInfo info && info.ReturnType != typeof(void);
        var saved = new Dictionary<int, Slot[]>();
        foreach (ExceptionHandlingClause clause in body.ExceptionHandlingClauses)
        {
            features.Add("eh");
            bool catches = clause.Flags is ExceptionHandlingClauseOptions.Clause or ExceptionHandlingClauseOptions.Filter;
            saved[clause.HandlerOffset] = catches ? [new Slot(Kind.Ptr)] : [];
            if (clause.Flags == ExceptionHandlingClauseOptions.Filter)
                saved[clause.FilterOffset] = [new Slot(Kind.Ptr)];
        }
        var stack = new List<Slot>();
        bool reachable = true;
        Slot Pop()
        {
            if (stack.Count == 0)
                return new Slot(Kind.Other);
            Slot top = stack[^1];
            stack.RemoveAt(stack.Count - 1);
            return top;
        }
        void Push(Slot slot) => stack.Add(slot);
        void PopN(int n)
        {
            for (int i = 0; i < n; i++)
                Pop();
        }
        void Branch(int target) => saved.TryAdd(target, stack.ToArray());

        for (int pos = 0; pos < il.Length;)
        {
            if (!reachable)
            {
                stack = saved.TryGetValue(pos, out Slot[]? state) ? state.ToList() : new List<Slot>();
                reachable = true;
            }
            short value = il[pos] == 0xFE ? (short)(0xFE00 | il[pos + 1]) : il[pos];
            OpCode opcode = s_opcodes[value];
            pos += opcode.Size;
            int operand = 0;
            var switchTargets = new List<int>();
            switch (opcode.OperandType)
            {
                case OperandType.InlineNone:
                    break;
                case OperandType.ShortInlineBrTarget:
                    operand = pos + 1 + (sbyte)il[pos];
                    pos += 1;
                    break;
                case OperandType.ShortInlineI:
                case OperandType.ShortInlineVar:
                    operand = il[pos];
                    pos += 1;
                    break;
                case OperandType.InlineVar:
                    operand = BitConverter.ToUInt16(il, pos);
                    pos += 2;
                    break;
                case OperandType.InlineI8:
                case OperandType.InlineR:
                    pos += 8;
                    break;
                case OperandType.InlineSwitch:
                    int count = BitConverter.ToInt32(il, pos);
                    int next = pos + 4 + 4 * count;
                    for (int i = 0; i < count; i++)
                        switchTargets.Add(next + BitConverter.ToInt32(il, pos + 4 + 4 * i));
                    pos = next;
                    break;
                case OperandType.InlineBrTarget:
                    operand = pos + 4 + BitConverter.ToInt32(il, pos);
                    pos += 4;
                    break;
                default:
                    operand = BitConverter.ToInt32(il, pos);
                    pos += 4;
                    break;
            }
            string op = opcode.Name!;
            if (op.Contains(".ovf", StringComparison.Ordinal) || op == "ckfinite")
                features.Add("checked");
            if (op.StartsWith("ldelem", StringComparison.Ordinal) || op.StartsWith("stelem", StringComparison.Ordinal))
                features.Add("array");
            string? feature = op switch
            {
                "call" or "callvirt" or "calli" or "jmp" or "newobj" or "ldftn" or "ldvirtftn" => "call",
                "ldsfld" or "stsfld" or "ldsflda" => "static",
                "newarr" or "ldlen" => "array",
                "throw" or "rethrow" => "throw",
                "switch" => "switch",
                "localloc" => "localloc",
                "box" or "unbox" or "unbox.any" or "castclass" or "isinst" or "ldstr" or "ldtoken" or "mkrefany"
                    or "refanyval" or "refanytype" => "object",
                _ => null,
            };
            if (feature != null)
                features.Add(feature);

            if (op == "volatile.")
                features.Add("volatile");
            if (opcode.OpCodeType == OpCodeType.Prefix || op is "nop" or "break" or "ckfinite")
                continue;
            if (op.StartsWith("ldarga", StringComparison.Ordinal) || op.StartsWith("ldloca", StringComparison.Ordinal))
            {
                Push(new Slot(Kind.Ptr));
            }
            else if (op.StartsWith("ldarg", StringComparison.Ordinal))
            {
                int index = char.IsDigit(op[^1]) ? op[^1] - '0' : operand;
                if (!method.IsStatic)
                    index--;
                Push(new Slot(index < 0 ? Kind.Ptr : KindOf(parameters[index].ParameterType)));
            }
            else if (op.StartsWith("ldloc", StringComparison.Ordinal))
            {
                int index = char.IsDigit(op[^1]) ? op[^1] - '0' : operand;
                Push(new Slot(KindOf(body.LocalVariables[index].LocalType)));
            }
            else if (op.StartsWith("starg", StringComparison.Ordinal) || op.StartsWith("stloc", StringComparison.Ordinal) || op == "pop")
            {
                Pop();
            }
            else if (op.StartsWith("ldc.i4", StringComparison.Ordinal))
            {
                Push(new Slot(Kind.I4, Constant: true));
            }
            else if (op == "ldc.i8")
            {
                Push(new Slot(Kind.I8, Constant: true));
            }
            else if (op.StartsWith("ldc.r", StringComparison.Ordinal))
            {
                Push(new Slot(Kind.F, Constant: true));
            }
            else if (op is "ldnull" or "ldstr" or "ldftn" or "arglist" or "ldtoken")
            {
                Push(new Slot(Kind.Ptr));
            }
            else if (op == "dup")
            {
                Slot top = Pop();
                Push(top);
                Push(top);
            }
            else if (op.StartsWith("add", StringComparison.Ordinal) || op.StartsWith("sub", StringComparison.Ordinal) ||
                     op is "and" or "or" or "xor")
            {
                Slot b = Pop(), a = Pop();
                Kind kind = a.Kind == Kind.Ptr || b.Kind == Kind.Ptr ? Kind.Ptr : a.Kind;
                Push(new Slot(kind, Constant: a.Constant && b.Constant));
            }
            else if (op.StartsWith("mul", StringComparison.Ordinal))
            {
                Slot b = Pop(), a = Pop();
                if (a.Kind == Kind.I8 && !(a.Widened && b.Widened))
                    features.Add("lmul");
                Push(new Slot(a.Kind == Kind.Ptr || b.Kind == Kind.Ptr ? Kind.Ptr : a.Kind));
            }
            else if (op.StartsWith("div", StringComparison.Ordinal) || op.StartsWith("rem", StringComparison.Ordinal))
            {
                Slot b = Pop(), a = Pop();
                if (a.Kind != Kind.F || op.StartsWith("rem", StringComparison.Ordinal))
                    features.Add(op[..3]);
                Push(new Slot(a.Kind));
            }
            else if (op is "shl" or "shr" or "shr.un")
            {
                Slot count = Pop(), operandValue = Pop();
                if (operandValue.Kind == Kind.I8 && !count.Constant)
                    features.Add("lshift");
                Push(new Slot(operandValue.Kind));
            }
            else if (op is "neg" or "not")
            {
                Push(new Slot(Pop().Kind));
            }
            else if (op.StartsWith("conv.", StringComparison.Ordinal))
            {
                Slot source = Pop();
                string target = op.Replace(".ovf", "", StringComparison.Ordinal).Replace(".un", "", StringComparison.Ordinal);
                Kind kind = target switch
                {
                    "conv.i8" or "conv.u8" => Kind.I8,
                    "conv.r4" or "conv.r8" or "conv.r" => Kind.F,
                    "conv.i" or "conv.u" => Kind.Ptr,
                    _ => Kind.I4,
                };
                if ((kind == Kind.I8 && source.Kind == Kind.F) || (kind == Kind.F && source.Kind == Kind.I8))
                    features.Add("lconv");
                Push(new Slot(kind, Widened: kind == Kind.I8 && source.Kind == Kind.I4));
            }
            else if (op is "ceq" or "cgt" or "cgt.un" or "clt" or "clt.un")
            {
                PopN(2);
                Push(new Slot(Kind.I4));
            }
            else if (op is "br" or "br.s" or "leave" or "leave.s")
            {
                if (op.StartsWith("leave", StringComparison.Ordinal))
                    stack.Clear();
                Branch(operand);
                reachable = false;
            }
            else if (op.StartsWith("brtrue", StringComparison.Ordinal) || op.StartsWith("brfalse", StringComparison.Ordinal))
            {
                Pop();
                Branch(operand);
            }
            else if (opcode.FlowControl == FlowControl.Cond_Branch && op != "switch")
            {
                PopN(2);
                Branch(operand);
            }
            else if (op == "switch")
            {
                Pop();
                switchTargets.ForEach(Branch);
            }
            else if (op is "ret" or "throw" or "rethrow" or "endfinally" or "endfilter" or "jmp")
            {
                if ((op == "ret" && returns) || op is "throw" or "endfilter")
                    Pop();
                reachable = false;
            }
            else if (op.StartsWith("ldind", StringComparison.Ordinal))
            {
                Pop();
                Push(new Slot(SuffixKind(op)));
            }
            else if (op.StartsWith("stind", StringComparison.Ordinal))
            {
                PopN(2);
            }
            else if (op is "ldfld" or "ldsfld")
            {
                if (op == "ldfld")
                    Pop();
                Push(new Slot(KindOf(module.ResolveField(operand, typeArgs, methodArgs)!.FieldType)));
            }
            else if (op is "ldflda" or "ldsflda")
            {
                if (op == "ldflda")
                    Pop();
                Push(new Slot(Kind.Ptr));
            }
            else if (op is "stfld" or "stsfld")
            {
                PopN(op == "stfld" ? 2 : 1);
            }
            else if (op is "ldobj" or "unbox.any")
            {
                Pop();
                Push(new Slot(KindOf(module.ResolveType(operand, typeArgs, methodArgs))));
            }
            else if (op is "stobj" or "cpobj")
            {
                PopN(2);
            }
            else if (op is "initobj")
            {
                Pop();
            }
            else if (op is "cpblk" or "initblk")
            {
                PopN(3);
            }
            else if (op is "call" or "callvirt" or "newobj")
            {
                MethodBase callee = module.ResolveMethod(operand, typeArgs, methodArgs)!;
                PopN(callee.GetParameters().Length + (op != "newobj" && !callee.IsStatic ? 1 : 0));
                if (op == "newobj")
                    Push(new Slot(KindOf(callee.DeclaringType!)));
                else if (callee is MethodInfo m && m.ReturnType != typeof(void))
                    Push(new Slot(KindOf(m.ReturnType)));
            }
            else if (op is "box" or "unbox" or "castclass" or "isinst" or "newarr" or "ldlen" or "localloc" or "ldvirtftn"
                     or "refanyval")
            {
                Pop();
                Push(new Slot(Kind.Ptr));
            }
            else if (op is "sizeof")
            {
                Push(new Slot(Kind.I4));
            }
            else if (op is "ldelema")
            {
                PopN(2);
                Push(new Slot(Kind.Ptr));
            }
            else if (op.StartsWith("ldelem", StringComparison.Ordinal))
            {
                PopN(2);
                Push(new Slot(op == "ldelem" ? KindOf(module.ResolveType(operand, typeArgs, methodArgs)) : SuffixKind(op)));
            }
            else if (op.StartsWith("stelem", StringComparison.Ordinal))
            {
                PopN(3);
            }
            else if (op == "calli")
            {
                return features.ToList();
            }
            else if (op is "mkrefany" or "refanytype")
            {
                Pop();
                Push(new Slot(Kind.Other));
            }
            else
            {
                throw new NotSupportedException($"{method.DeclaringType}.{method.Name}: IL opcode {op}");
            }
        }
        return features.ToList();
    }
}

sealed class SplitMix64(ulong state)
{
    public ulong Next()
    {
        ulong z = state += 0x9E3779B97F4A7C15;
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    public int Below(int n) => (int)(Next() % (ulong)n);
}

static class Values
{
    static readonly long[] s_int32 =
    [
        0, 1, -1, 2, -2, 3, 7, 31, 32, 33, 63, 64, 0x7F, 0x80, 0xFF, 0x100, 0x101, 0xFFF, 0x1000, 0x7FFF, 0x8000,
        0xFFFF, 0x10000, 0x12345678, 0x55555555, unchecked((int)0xAAAAAAAA), 0x0F0F0F0F, 0x7FFFFFFE, int.MaxValue,
        int.MinValue, int.MinValue + 1, -0x80, -0x81, -0x8000, -0x10000, unchecked((int)0xFFFF0000), unchecked((int)0xFF000000),
    ];

    static readonly long[] s_int64 =
    [
        0, 1, -1, 2, -2, 31, 32, 33, 63, 64, 0xFF, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x100000000, 0x100000001,
        -0x80000000L, -0x80000001L, -0x100000000L, 0x123456789ABCDEF0, 0x5555555555555555, unchecked((long)0xAAAAAAAAAAAAAAAA),
        unchecked((long)0xFFFFFFFF00000000), 0x7FFFFFFFFFFFFFFE, long.MaxValue, long.MinValue,
        long.MinValue + 1,
    ];

    static readonly double[] s_float64 =
    [
        0.0, -0.0, 1.0, -1.0, 0.5, -0.5, 1.5, -1.5, 2.0, 3.0, 0.1, 1.0 / 3, 100.25, -123456.789, 1e10, -1e10, 1e300,
        -1e300, double.MaxValue, double.MinValue, double.Epsilon, -double.Epsilon, 2.2250738585072014e-308,
        double.PositiveInfinity, double.NegativeInfinity, double.NaN, 2147483647.0, 2147483647.5, 2147483648.0,
        -2147483648.0, -2147483648.5, -2147483649.0, 4294967295.0, 4294967295.5, 4294967296.0, 255.5, 256.0, -0.75,
    ];

    static readonly float[] s_float32 =
    [
        0.0f, -0.0f, 1.0f, -1.0f, 0.5f, -0.5f, 1.5f, -1.5f, 2.0f, 3.0f, 0.1f, 1.0f / 3, 100.25f, -123456.79f, 1e10f,
        -1e10f, 1e30f, float.MaxValue, float.MinValue, float.Epsilon, -float.Epsilon, 1.17549435e-38f,
        float.PositiveInfinity, float.NegativeInfinity, float.NaN, 2147483520.0f, 2147483648.0f, -2147483648.0f,
        -2147483904.0f, 4294967040.0f, 4294967296.0f, 255.5f, 256.0f, 65535.5f, -0.75f,
    ];

    public static bool IsSupported(Type t) =>
        t == typeof(bool) || t == typeof(char) || t == typeof(sbyte) || t == typeof(byte) || t == typeof(short) ||
        t == typeof(ushort) || t == typeof(int) || t == typeof(uint) || t == typeof(long) || t == typeof(ulong) ||
        t == typeof(float) || t == typeof(double);

    public static bool IsBlittableStruct(Type t) =>
        t.IsValueType && !t.IsPrimitive && !t.IsEnum && t.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic)
            .All(f => IsSupported(f.FieldType));

    // The initial contents of a struct passed by reference. The execution harness fills its
    // buffers with the same bytes.
    public static byte[] Pattern(int size)
    {
        var bytes = new byte[size];
        for (int i = 0; i < size; i++)
            bytes[i] = (byte)((i * 0x9D) ^ (i >> 7) ^ 0xA5);
        return bytes;
    }

    static object StructFromBytes(Type t, byte[] bytes)
    {
        IntPtr memory = Marshal.AllocHGlobal(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, memory, bytes.Length);
            return Marshal.PtrToStructure(memory, t)!;
        }
        finally
        {
            Marshal.FreeHGlobal(memory);
        }
    }

    static byte[] StructToBytes(object value)
    {
        int size = Marshal.SizeOf(value.GetType());
        IntPtr memory = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(value, memory, false);
            var bytes = new byte[size];
            Marshal.Copy(memory, bytes, 0, size);
            return bytes;
        }
        finally
        {
            Marshal.FreeHGlobal(memory);
        }
    }

    // A boxed copy, so that a byref argument written by one call does not change the pool.
    public static object Copy(object value) =>
        IsSupported(value.GetType()) ? System.Runtime.CompilerServices.RuntimeHelpers.GetObjectValue(value)
            : StructFromBytes(value.GetType(), StructToBytes(value));

    // A struct argument is the pattern; its result is the list of byte runs that differ
    // from the pattern, as [offset, "hex"].
    public static string Out(object value)
    {
        if (IsSupported(value.GetType()))
            return Hex(value);
        byte[] bytes = StructToBytes(value), pattern = Pattern(bytes.Length);
        var runs = new List<string>();
        for (int i = 0; i < bytes.Length;)
        {
            if (bytes[i] == pattern[i])
            {
                i++;
                continue;
            }
            int start = i;
            while (i < bytes.Length && bytes[i] != pattern[i])
                i++;
            runs.Add($"[{start}, \"{Convert.ToHexString(bytes, start, i - start)}\"]");
        }
        return "[" + string.Join(", ", runs) + "]";
    }

    static int Width(Type t) => t == typeof(bool) || t == typeof(sbyte) || t == typeof(byte) ? 8
        : t == typeof(char) || t == typeof(short) || t == typeof(ushort) ? 16
        : t == typeof(long) || t == typeof(ulong) || t == typeof(double) ? 64 : 32;

    public static string Hex(object value)
    {
        if (!IsSupported(value.GetType()))
            return $"\"pattern:{Marshal.SizeOf(value.GetType())}\"";
        ulong bits = value switch
        {
            bool b => b ? 1u : 0u,
            char c => c,
            sbyte v => (byte)v,
            byte v => v,
            short v => (ushort)v,
            ushort v => v,
            int v => (uint)v,
            uint v => v,
            long v => (ulong)v,
            ulong v => v,
            float v => BitConverter.SingleToUInt32Bits(v),
            double v => BitConverter.DoubleToUInt64Bits(v),
            _ => throw new NotSupportedException(value.GetType().ToString()),
        };
        return "\"0x" + bits.ToString(Width(value.GetType()) == 64 ? "X16" : Width(value.GetType()) == 16 ? "X4"
            : Width(value.GetType()) == 8 ? "X2" : "X8", CultureInfo.InvariantCulture) + "\"";
    }

    static object FromInteger(Type t, long v) =>
        t == typeof(bool) ? (v & 1) != 0 :
        t == typeof(char) ? (char)v :
        t == typeof(sbyte) ? (sbyte)v :
        t == typeof(byte) ? (byte)v :
        t == typeof(short) ? (short)v :
        t == typeof(ushort) ? (ushort)v :
        t == typeof(int) ? (int)v :
        t == typeof(uint) ? (uint)v :
        t == typeof(long) ? v :
        t == typeof(ulong) ? (object)(ulong)v :
        t == typeof(float) ? (float)v :
        (double)v;

    static IReadOnlyList<object> Pool(Type t, (long lo, long hi)? range)
    {
        IEnumerable<object> values;
        if (!IsSupported(t))
            return [StructFromBytes(t, Pattern(Marshal.SizeOf(t)))];
        if (t == typeof(float))
            values = s_float32.Cast<object>();
        else if (t == typeof(double))
            values = s_float64.Cast<object>();
        else if (Width(t) == 64)
            values = s_int64.Select(v => FromInteger(t, v));
        else
            values = s_int32.Select(v => FromInteger(t, v));
        if (range is (long lo, long hi))
        {
            values = values.Where(v => ToInteger(v) is long x && x >= lo && x <= hi);
        }
        return values.Distinct().ToList();
    }

    static long? ToInteger(object v) => v switch
    {
        float or double => null,
        ulong u => u > long.MaxValue ? null : (long)u,
        _ => Convert.ToInt64(v, CultureInfo.InvariantCulture),
    };

    static object Random(Type t, (long lo, long hi)? range, SplitMix64 random)
    {
        if (!IsSupported(t))
            return Pool(t, range)[0];
        ulong bits = random.Next();
        if (range is (long lo, long hi))
            return FromInteger(t, lo + (long)(bits % (ulong)(hi - lo + 1)));
        if (t == typeof(float))
        {
            return (bits >> 62) == 0 ? BitConverter.UInt32BitsToSingle((uint)bits)
                : (float)((int)(bits >> 32) >> random.Below(31)) / (1 << random.Below(12));
        }
        if (t == typeof(double))
        {
            return (bits >> 62) == 0 ? BitConverter.UInt64BitsToDouble(bits)
                : (double)((long)bits >> random.Below(63)) / (1L << random.Below(40));
        }
        // Small values are as interesting as large ones for shifts, compares and loops.
        long value = (bits & 1) == 0 ? (long)bits : (long)bits >> (32 + random.Below(31));
        return FromInteger(t, value);
    }

    // Every pool value in every argument position (with the other arguments at the same
    // index, then at neighbouring ones, so that equal and adjacent values meet), then
    // seeded random vectors.
    public static IEnumerable<object[]> Vectors(Type[] types, (long lo, long hi)? range, SplitMix64 random)
    {
        if (types.Length == 0)
        {
            yield return [];
            yield break;
        }
        var pools = types.Select(t => Pool(t, range)).ToArray();
        int longest = pools.Min(p => p.Count) == 0 ? 0 : pools.Max(p => p.Count);
        foreach (int stride in new[] { 0, 1, 5 })
        {
            for (int i = 0; i < longest; i++)
            {
                yield return pools.Select((p, j) => p[(i + j * stride) % p.Count]).ToArray();
            }
        }
        for (int i = 0; i < 24; i++)
        {
            yield return types.Select(t => Random(t, range, random)).ToArray();
        }
    }
}

sealed class Json
{
    readonly StringBuilder _text = new("{");

    public void Add(string name, object value)
    {
        if (_text.Length > 1)
            _text.Append(", ");
        _text.Append(Quote(name)).Append(": ").Append(value switch
        {
            string s => Quote(s),
            bool b => b ? "true" : "false",
            int i => i.ToString(CultureInfo.InvariantCulture),
            IEnumerable<string> list => "[" + string.Join(", ", list.Select(Quote)) + "]",
            _ => throw new NotSupportedException(),
        });
    }

    public override string ToString() => _text + "}";

    public static string Quote(string s)
    {
        var sb = new StringBuilder("\"");
        foreach (char c in s)
        {
            if (c is '"' or '\\')
                sb.Append('\\').Append(c);
            else if (c < 0x20)
                sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
            else
                sb.Append(c);
        }
        return sb.Append('"').ToString();
    }
}
