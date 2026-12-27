// Drives ILC's ARM emitter and ARM stub nodes for the ARMv6 target in process, with the ILCompiler
// assemblies of a linux-arm build, and writes what they emit for check.py:
//
//   StubHost ILC_DIR AOTSDK_DIR FRAMEWORK_DIR STUBCASES_DLL OUT_DIR
//
// OUT_DIR/emitter.tsv has a line per call of an emitter operation: the case, the instructions it must
// encode (';' separated), its words and its relocations. OUT_DIR/nodes.tsv has a line per stub: its kind,
// its symbol, its words and its relocations. The stubs are those of the scan of STUBCASES_DLL (as ILC
// scans a library) and some made directly: the ReadyToRun helpers of each kind, a tentative method and a
// jump stub to a method and to an indirection cell. OUT_DIR/stubs.o is the object that ILC's object
// writer makes of the stubs. A relocation is OFFSET:TYPE:SYMBOL. OUT_DIR/relocations.tsv has a line
// per object that the object writer must write ('accept') or refuse ('reject'), with what it did.
using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Loader;

using ILCompiler;
using ILCompiler.DependencyAnalysis;
using ILCompiler.DependencyAnalysis.ARM;
using ILCompiler.DependencyAnalysisFramework;
using Internal.IL;
using Internal.ReadyToRunConstants;
using Internal.Text;
using Internal.TypeSystem;
using Internal.TypeSystem.Ecma;

namespace M3
{
    public static class StubHost
    {
        public static int Main(string[] args)
        {
            if (args.Length != 5)
            {
                Console.Error.WriteLine("Usage: StubHost ILC_DIR AOTSDK_DIR FRAMEWORK_DIR STUBCASES_DLL OUT_DIR");
                return 2;
            }

            string ilcDirectory = args[0];
            AssemblyLoadContext.Default.Resolving += (context, name) =>
            {
                string path = Path.Combine(ilcDirectory, name.Name + ".dll");
                return File.Exists(path) ? context.LoadFromAssemblyPath(path) : null;
            };
            return Run(args[1], args[2], args[3], args[4]);
        }

        // Kept out of Main, so that the ILCompiler assemblies load after the resolver is in place.
        [MethodImpl(MethodImplOptions.NoInlining)]
        private static int Run(string aotsdk, string framework, string cases, string output)
        {
            var target = new TargetDetails(TargetArchitecture.ARM, TargetOS.Linux, TargetAbi.NativeAotArmV6);
            if (!target.IsArmV6)
                throw new InvalidOperationException("The ILCompiler assemblies have no ARMv6 target");

            var context = new CompilerTypeSystemContext(target, SharedGenericsMode.CanonicalReferenceTypes, DelegateFeature.All);
            var references = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string path in Directory.GetFiles(framework, "*.dll").Concat(Directory.GetFiles(aotsdk, "*.dll")))
                references[Path.GetFileNameWithoutExtension(path)] = path;
            context.InputFilePaths = new Dictionary<string, string> { [Path.GetFileNameWithoutExtension(cases)] = cases };
            context.ReferenceFilePaths = references;
            context.SetSystemModule(context.GetModuleForSimpleName("System.Private.CoreLib"));
            EcmaModule module = context.GetModuleFromPath(cases);

            var group = new SingleFileCompilationModuleGroup();
            ILProvider ilProvider = new NativeAotILProvider();
            var builder = new RyuJitCompilationBuilder(context, group);
            builder.UseILProvider(ilProvider);
            builder.UsePreinitializationManager(new PreinitializationManager(context, group, ilProvider,
                new TypePreinit.DisabledPreinitializationPolicy(), new StaticReadOnlyFieldPolicy(), null));
            var interop = new UsageBasedInteropStubManager(new InteropStateManager(context.GeneratedAssembly), new LazyPInvokePolicy(), Logger.Null);
            IILScanner scanner = builder.GetILScannerBuilder()
                .UseCompilationRoots(new ICompilationRootProvider[] { new LibraryRootProvider(module) })
                .UseInteropStubManager(interop)
                .ToILScanner();
            ILScanResults results = scanner.Scan();
            NodeFactory factory = ((Compilation)(object)scanner).NodeFactory;

            Directory.CreateDirectory(output);
            WriteEmitterCases(factory, Path.Combine(output, "emitter.tsv"));

            // The scan results keep their marked nodes to their subclasses.
            var marked = (IEnumerable)typeof(CompilationResults)
                .GetProperty("MarkedNodes", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(results);
            var stubs = new List<AssemblyStubNode>();
            foreach (object node in marked)
            {
                if (node is AssemblyStubNode stub)
                    stubs.Add(stub);
            }
            stubs.AddRange(MakeStubs(factory, module));
            stubs = stubs.Distinct().ToList();

            using (var writer = new StreamWriter(Path.Combine(output, "nodes.tsv")))
            {
                foreach (AssemblyStubNode stub in stubs)
                {
                    ObjectNode.ObjectData data = stub.GetData(factory, relocsOnly: false);
                    writer.WriteLine($"{Kind(stub)}\t{stub.GetMangledName(factory.NameMangler)}\t{Words(data.Data)}\t{Relocations(data.Relocs, factory)}");
                }
            }

            ILCompiler.ObjectWriter.ObjectWriter.EmitObject(Path.Combine(output, "stubs.o"), stubs.Cast<DependencyNode>().ToList(),
                factory, ILCompiler.ObjectWriter.ObjectWritingOptions.None, null, Logger.Null, null);
            WriteRelocationCases(factory, output);
            Console.WriteLine($"{stubs.Count} stubs; {string.Join(", ", stubs.GroupBy(Kind).OrderBy(g => g.Key).Select(g => $"{g.Key} {g.Count()}"))}");
            return 0;
        }

        private static string Kind(AssemblyStubNode stub) => stub switch
        {
            ReadyToRunHelperNode helper => $"ReadyToRunHelper.{helper.Id}",
            ReadyToRunGenericHelperNode helper => $"{stub.GetType().Name}.{helper.Id}",
            _ => stub.GetType().Name,
        };

        private static string Words(byte[] data)
        {
            if (data.Length % 4 != 0)
                throw new InvalidOperationException($"{data.Length} bytes are not whole A32 words");
            return string.Join(" ", Enumerable.Range(0, data.Length / 4).Select(i => BitConverter.ToUInt32(data, 4 * i).ToString("x8")));
        }

        private static string Relocations(Relocation[] relocs, NodeFactory factory)
            => relocs is null ? "" : string.Join(" ", relocs.Select(r =>
                $"{r.Offset}:{r.RelocType}:{r.Target.GetMangledName(factory.NameMangler)}{(r.Target.RepresentsIndirectionCell ? "(cell)" : "")}"));

        // The stubs that the scan of a library does not make: a helper of each kind for each case, a
        // tentative method, and a jump stub to a method and to an indirection cell.
        private static IEnumerable<AssemblyStubNode> MakeStubs(NodeFactory factory, EcmaModule module)
        {
            MetadataType Type(string name) => module.GetType("M3"u8, new Utf8String(name));
            MethodDesc Method(string type, string name) => Type(type).GetMethod(new Utf8String(name), null);

            foreach (string name in new[] { "LazyStatics", "PlainStatics" })
            {
                yield return (AssemblyStubNode)factory.ReadyToRunHelper(ReadyToRunHelperId.GetNonGCStaticBase, Type(name));
                yield return (AssemblyStubNode)factory.ReadyToRunHelper(ReadyToRunHelperId.GetGCStaticBase, Type(name));
            }
            foreach (string name in new[] { "ThreadStatics", "LazyThreadStatics" })
                yield return (AssemblyStubNode)factory.ReadyToRunHelper(ReadyToRunHelperId.GetThreadStaticBase, Type(name));

            TypeDesc func = factory.TypeSystemContext.SystemModule.GetType("System"u8, "Func`1"u8)
                .MakeInstantiatedType(factory.TypeSystemContext.GetWellKnownType(WellKnownType.Int32));
            foreach ((string type, string method, bool virtualDispatch) in new[] { ("Base", "Get", true), ("Cases", "PlainNumber", false) })
            {
                DelegateCreationInfo info = DelegateCreationInfo.Create(func, Method(type, method), null, factory, virtualDispatch);
                yield return (AssemblyStubNode)factory.ReadyToRunHelper(ReadyToRunHelperId.DelegateCtor, info);
            }
            yield return (AssemblyStubNode)factory.ReadyToRunHelper(ReadyToRunHelperId.ResolveVirtualFunction, Method("Base", "Get"));
            yield return (AssemblyStubNode)factory.ReadyToRunHelper(ReadyToRunHelperId.ResolveVirtualFunction, Method("IShape", "Area"));

            if (factory.TentativeMethodEntrypoint(Method("Cases", "PlainNumber")) is AssemblyStubNode tentative)
                yield return tentative;
            yield return (AssemblyStubNode)factory.MethodEntrypoint(Method("Square", "Area"), unboxingStub: true);
            yield return new TestJumpStub(factory.MethodEntrypoint(Method("Cases", "PlainNumber")), "m3_jump_method");
            yield return new TestJumpStub(factory.ExternIndirectFunctionSymbol(new Utf8String("m3_cell")), "m3_jump_cell");
        }

        // ARMv6 code must not hold absolute addresses, which would need text relocations, nor Thumb-2
        // relocations; data may hold absolute addresses.
        private static void WriteRelocationCases(NodeFactory factory, string output)
        {
            ISymbolNode data = factory.ExternDataSymbol(new Utf8String("m3_data"));
            using var writer = new StreamWriter(Path.Combine(output, "relocations.tsv"));
            foreach ((string name, ObjectNodeSection section, RelocType type, string expected) in new[]
            {
                ("m3_code_highlow", ObjectNodeSection.TextSection, RelocType.IMAGE_REL_BASED_HIGHLOW, "reject"),
                ("m3_code_thumb_branch", ObjectNodeSection.TextSection, RelocType.IMAGE_REL_BASED_THUMB_BRANCH24, "reject"),
                ("m3_code_thumb_mov32", ObjectNodeSection.TextSection, RelocType.IMAGE_REL_BASED_THUMB_MOV32_PCREL, "reject"),
                ("m3_code_relptr32", ObjectNodeSection.TextSection, RelocType.IMAGE_REL_BASED_RELPTR32, "accept"),
                ("m3_data_highlow", ObjectNodeSection.DataSection, RelocType.IMAGE_REL_BASED_HIGHLOW, "accept"),
            })
            {
                string result;
                try
                {
                    var nodes = new List<DependencyNode> { new TestRelocationNode(name, section, type, data) };
                    ILCompiler.ObjectWriter.ObjectWriter.EmitObject(Path.Combine(output, name + ".o"), nodes,
                        factory, ILCompiler.ObjectWriter.ObjectWritingOptions.None, null, Logger.Null, null);
                    result = "written";
                }
                catch (NotSupportedException e)
                {
                    result = "refused: " + e.Message;
                }
                writer.WriteLine($"{name}\t{expected}\t{result}");
            }
        }

        private sealed class TestRelocationNode : ObjectNode, ISymbolDefinitionNode
        {
            private readonly string _name;
            private readonly ObjectNodeSection _section;
            private readonly RelocType _type;
            private readonly ISymbolNode _target;

            public TestRelocationNode(string name, ObjectNodeSection section, RelocType type, ISymbolNode target)
                => (_name, _section, _type, _target) = (name, section, type, target);

            public override ObjectData GetData(NodeFactory factory, bool relocsOnly = false)
            {
                var builder = new ObjectDataBuilder(factory, relocsOnly);
                builder.RequireInitialAlignment(4);
                builder.AddSymbol(this);
                builder.EmitReloc(_target, _type);
                while (builder.CountBytes < Relocation.GetSize(_type))
                    builder.EmitByte(0);
                return builder.ToObjectData();
            }

            public override ObjectNodeSection GetSection(NodeFactory factory) => _section;
            public override bool IsShareable => false;
            public override bool StaticDependenciesAreComputed => true;
            public override int ClassCode => 0x4d33;
            public int Offset => 0;
            public void AppendMangledName(NameMangler nameMangler, Utf8StringBuilder sb) => sb.Append(_name);
            protected override string GetName(NodeFactory factory) => _name;
        }

        // P/Invokes resolve at run time, as without --directpinvoke.
        private sealed class LazyPInvokePolicy : PInvokeILEmitterConfiguration
        {
            public override LinkageMetadata GetLinkageMetadata(MethodDesc method) => null;
        }

        private sealed class TestJumpStub : JumpStubNode
        {
            private readonly string _name;

            public TestJumpStub(ISymbolNode target, string name) : base(target) => _name = name;

            public override MethodSignature Signature => null;
            public override bool IsUnmanagedCallersOnly => false;
            public override bool IsAsyncCall => false;
            public override bool HasGenericContextArg => false;
            public override void AppendMangledName(NameMangler nameMangler, Utf8StringBuilder sb) => sb.Append(_name);
            public override int CompareToImpl(ISortableNode other, CompilerComparer comparer) => string.CompareOrdinal(_name, ((TestJumpStub)other)._name);
        }

        // ---- Emitter operations ----

        private static readonly string[] s_registers = { "r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "r12", "lr" };

        private static Register Reg(string name) => name == "lr" ? Register.R14 : (Register)int.Parse(name.AsSpan(1));

        // Modified immediate constants: every rotation of a few 8-bit values, and values with several
        // encodings, of which the assembler picks the one with the smallest rotation.
        private static IEnumerable<uint> Immediates()
        {
            var values = new SortedSet<uint>();
            foreach (uint imm8 in new uint[] { 0x00, 0x01, 0x04, 0x3f, 0x81, 0xa5, 0xff })
            {
                for (int rotation = 0; rotation < 32; rotation += 2)
                    values.Add(BitOperations.RotateRight(imm8, rotation));
            }
            return values;
        }

        private delegate void EmitOperation(ref ARMEmitter emitter);

        private static void WriteEmitterCases(NodeFactory factory, string path)
        {
            using var writer = new StreamWriter(path);
            ISymbolNode data = factory.ExternDataSymbol(new Utf8String("m3_data"));
            ISymbolNode cell = factory.ExternIndirectFunctionSymbol(new Utf8String("m3_cell"));

            ObjectNode.ObjectData Emit(EmitOperation emit)
            {
                var emitter = new ARMEmitter(factory, relocsOnly: false);
                emit(ref emitter);
                return emitter.Builder.ToObjectData();
            }

            void Case(string name, EmitOperation emit, params string[] instructions)
            {
                ObjectNode.ObjectData result = Emit(emit);
                writer.WriteLine($"{name}\t{string.Join(";", instructions)}\t{Words(result.Data)}\t{Relocations(result.Relocs, factory)}");
            }

            // An operation that A32 cannot encode must throw, which the last field records.
            void Rejects(string name, EmitOperation emit)
            {
                try
                {
                    ObjectNode.ObjectData result = Emit(emit);
                    writer.WriteLine($"{name}\t!rejected\t{Words(result.Data)}\taccepted");
                }
                catch (NotSupportedException e)
                {
                    writer.WriteLine($"{name}\t!rejected\t\trejected: {e.Message}");
                }
            }

            foreach (string rd in s_registers)
            {
                foreach (uint imm in Immediates())
                {
                    int value = (int)imm;
                    Case($"mov-imm {rd} {imm:x}", (ref ARMEmitter e) => e.EmitMOV(Reg(rd), value), $"mov {rd}, #0x{imm:x}");
                    Case($"cmp-imm {rd} {imm:x}", (ref ARMEmitter e) => e.EmitCMP(Reg(rd), value), $"cmp {rd}, #0x{imm:x}");
                    Case($"add-imm {rd} {imm:x}", (ref ARMEmitter e) => e.EmitADD(Reg(rd), value), $"add {rd}, {rd}, #0x{imm:x}");
                    Case($"sub-imm {rd} {imm:x}", (ref ARMEmitter e) => e.EmitSUB(Reg(rd), value), $"sub {rd}, {rd}, #0x{imm:x}");
                }

                foreach (string rm in s_registers)
                {
                    Case($"mov-reg {rd} {rm}", (ref ARMEmitter e) => e.EmitMOV(Reg(rd), Reg(rm)), $"mov {rd}, {rm}");
                    Case($"ldr {rd} {rm}", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), Reg(rm)), $"ldr {rd}, [{rm}]");
                }

                Case($"ldr-pc {rd}", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), Register.R15), $"ldr {rd}, [pc]");
                Case($"push {rd}", (ref ARMEmitter e) => e.EmitPUSH(Reg(rd)), $"str {rd}, [sp, #-4]!");
                Case($"pop {rd}", (ref ARMEmitter e) => e.EmitPOP(Reg(rd)), $"ldr {rd}, [sp], #4");
                Case($"bx {rd}", (ref ARMEmitter e) => e.EmitJMP(Reg(rd)), $"bx {rd}");
                Case($"address {rd}", (ref ARMEmitter e) => e.EmitMOV(Reg(rd), data), $"ldr {rd}, [pc, #4]", $"add {rd}, pc, {rd}", "b .+8", ".word 0");
            }
            Case("pop pc", (ref ARMEmitter e) => e.EmitPOP(Register.R15), "ldr pc, [sp], #4");

            // Offsets of 4096 and more add their multiple of 4096 first, in modified immediate constants.
            foreach ((string rd, string rn) in new[] { ("r0", "r1"), ("r12", "r12"), ("lr", "r3"), ("r2", "sp") })
            {
                foreach (int offset in new[] { -4095, -256, -255, -4, 0, 4, 255, 256, 4092, 4095 })
                    Case($"ldr-offset {rd} {rn} {offset}", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), rn == "sp" ? Register.R13 : Reg(rn), offset), $"ldr {rd}, [{rn}, #{offset}]");

                Register source = rn == "sp" ? Register.R13 : Reg(rn);
                Case($"ldr-offset {rd} {rn} 0x1000", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), source, 0x1000), $"add {rd}, {rn}, #0x1000", $"ldr {rd}, [{rd}]");
                Case($"ldr-offset {rd} {rn} 0x12344", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), source, 0x12344), $"add {rd}, {rn}, #0x12000", $"ldr {rd}, [{rd}, #0x344]");
                Case($"ldr-offset {rd} {rn} 0xffffc", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), source, 0xffffc), $"add {rd}, {rn}, #0xff000", $"ldr {rd}, [{rd}, #0xffc]");
                Case($"ldr-offset {rd} {rn} 0x1234567", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), source, 0x1234567),
                    $"add {rd}, {rn}, #0x1200000", $"add {rd}, {rd}, #0x34000", $"ldr {rd}, [{rd}, #0x567]");
                Case($"ldr-offset {rd} {rn} 0x7ffff004", (ref ARMEmitter e) => e.EmitLDR(Reg(rd), source, 0x7ffff004),
                    $"add {rd}, {rn}, #0x7f000000", $"add {rd}, {rd}, #0xff0000", $"add {rd}, {rd}, #0xf000", $"ldr {rd}, [{rd}, #4]");
            }

            foreach (int offset in new[] { -0x1fffff8, -0x1000, -8, -4, 0, 4, 8, 12, 0x100, 0x2000004 })
            {
                string target = offset < 0 ? $".-{-offset}" : $".+{offset}";
                Case($"bne {offset}", (ref ARMEmitter e) => e.EmitBNE(offset), $"bne {target}");
                Case($"beq {offset}", (ref ARMEmitter e) => e.EmitBEQ(offset), $"beq {target}");
            }

            Case("ret", (ref ARMEmitter e) => e.EmitRET(), "bx lr");
            Case("ret-if-equal", (ref ARMEmitter e) => e.EmitRETIfEqual(), "bxeq lr");
            Case("ret-if-not-equal", (ref ARMEmitter e) => e.EmitRETIfNotEqual(), "bxne lr");
            Case("dmb", (ref ARMEmitter e) => e.EmitDMB(), "mov r12, #0", "mcr p15, #0, r12, c7, c10, #5");
            Case("nop", (ref ARMEmitter e) => e.EmitNOP(), "nop");
            Case("debug-break", (ref ARMEmitter e) => e.EmitDebugBreak(), "udf #16");
            Case("jump", (ref ARMEmitter e) => e.EmitJMP(data), "b .+8");
            Case("jump-cell", (ref ARMEmitter e) => e.EmitJMP(cell), "ldr r12, [pc, #4]", "add r12, pc, r12", "ldr pc, [r12]", ".word 0");

            Rejects("movw", (ref ARMEmitter e) => e.EmitMOV(Register.R0, (ushort)0x1234));
            Rejects("mov-imm r0 101", (ref ARMEmitter e) => e.EmitMOV(Register.R0, 0x101));
            Rejects("add-imm r0 102", (ref ARMEmitter e) => e.EmitADD(Register.R0, 0x102));
            Rejects("cmp-imm r0 1fe00001", (ref ARMEmitter e) => e.EmitCMP(Register.R0, 0x1fe00001));
        }
    }
}
