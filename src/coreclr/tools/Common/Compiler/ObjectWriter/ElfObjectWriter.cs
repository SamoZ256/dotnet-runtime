// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Collections.Generic;
using System.IO;
using System.Diagnostics;
using System.Buffers.Binary;
using System.Numerics;
using System.Reflection;

using ILCompiler.DependencyAnalysis;
using ILCompiler.DependencyAnalysisFramework;

using Internal.Text;
using Internal.TypeSystem;

using static ILCompiler.DependencyAnalysis.RelocType;
using static ILCompiler.ObjectWriter.EabiNative;
using static ILCompiler.ObjectWriter.ElfNative;

namespace ILCompiler.ObjectWriter
{
    /// <summary>
    /// ELF object file format writer for Linux/Unix targets.
    /// </summary>
    /// <remarks>
    /// ELF object format is described by the official specification hosted
    /// at https://refspecs.linuxfoundation.org/elf/elf.pdf. Different
    /// architectures specify the details in the ABI specification.
    ///
    /// Like COFF there are several quirks related to large number of sections
    /// (> 65279). Some of the fields in the ELF file header are moved to the
    /// first (NULL) section header. The symbol table that is normally a single
    /// section in the file is extended with a second .symtab_shndx section
    /// to accommodate the section indexes that don't fit within the regular
    /// section number field.
    /// </remarks>
    internal sealed partial class ElfObjectWriter : UnixObjectWriter
    {
        private readonly bool _useInlineRelocationAddends;
        private readonly ushort _machine;
        private readonly bool _useSoftFPAbi;
        private readonly List<ElfSectionDefinition> _sections = new();
        private readonly List<ElfSymbol> _symbols = new();
        private uint _localSymbolCount;
        private readonly Dictionary<Utf8String, ElfSectionDefinition> _comdatNameToElfSection = new();
        private Dictionary<int, SortedSet<long>> _armLiteralOffsets;
        private HashSet<Utf8String> _armFunctionSymbols;

        // Symbol table
        private readonly Dictionary<Utf8String, uint> _symbolNameToIndex = new();

        private static readonly ObjectNodeSection ArmAttributesSection = new ObjectNodeSection(".ARM.attributes", SectionType.ReadOnly);
        private static readonly ObjectNodeSection ArmTextThunkSection = new ObjectNodeSection(".text.thunks", SectionType.Executable);
        private static readonly ObjectNodeSection CommentSection = new ObjectNodeSection(".comment", SectionType.ReadOnly);

        public ElfObjectWriter(NodeFactory factory, ObjectWritingOptions options)
            : base(factory, options)
        {
            _machine = factory.Target.Architecture switch
            {
                TargetArchitecture.X86 => EM_386,
                TargetArchitecture.X64 => EM_X86_64,
                TargetArchitecture.ARM => EM_ARM,
                TargetArchitecture.ARM64 => EM_AARCH64,
                TargetArchitecture.LoongArch64 => EM_LOONGARCH,
                TargetArchitecture.RiscV64 => EM_RISCV,
                _ => throw new NotSupportedException("Unsupported architecture")
            };
            _useInlineRelocationAddends = _machine is EM_386 or EM_ARM;
            _useSoftFPAbi = _machine is EM_ARM && factory.Target.Abi == TargetAbi.NativeAotArmel;

            // By convention the symbol table starts with empty symbol
            _symbols.Add(new ElfSymbol {});
        }

        private protected override void CreateSection(ObjectNodeSection section, Utf8String comdatName, Utf8String symbolName, int sectionIndex, Stream sectionStream)
        {
            string sectionName =
                section.Name == "rdata" ? ".rodata" :
                (section.Name.StartsWith('_') || section.Name.StartsWith('.') ? section.Name : "." + section.Name);
            uint type = 0;
            uint flags = 0;
            ElfSectionDefinition groupSection = null;

            if (section.Type == SectionType.Uninitialized)
            {
                type = SHT_NOBITS;
                flags = SHF_ALLOC | SHF_WRITE;
            }
            else if (section == ObjectNodeSection.TLSSection)
            {
                type = SHT_PROGBITS;
                flags = SHF_ALLOC | SHF_WRITE | SHF_TLS;
            }
            else if (section == ArmAttributesSection)
            {
                type = SHT_ARM_ATTRIBUTES;
            }
            else if (section == CommentSection)
            {
                type = SHT_PROGBITS;
                flags = SHF_MERGE | SHF_STRINGS;
            }
            else if (_machine == EM_ARM && section.Type == SectionType.UnwindData)
            {
                type = SHT_ARM_EXIDX;
                flags = SHF_ALLOC | SHF_LINK_ORDER;
            }
            else
            {
                type = section.Type == SectionType.UnwindData && _machine == EM_X86_64 ? SHT_IA_64_UNWIND : SHT_PROGBITS;
                flags = section.Type switch
                {
                    SectionType.Executable => SHF_ALLOC | SHF_EXECINSTR,
                    SectionType.Writeable => SHF_ALLOC | SHF_WRITE,
                    SectionType.Debug => sectionName == ".debug_str" ? SHF_MERGE | SHF_STRINGS : 0,
                    _ => SHF_ALLOC,
                };
            }

            if (!comdatName.IsNull)
            {
                flags |= SHF_GROUP;
                if (!_comdatNameToElfSection.TryGetValue(comdatName, out groupSection))
                {
                    Span<byte> tempBuffer = stackalloc byte[sizeof(uint)];
                    groupSection = new ElfSectionDefinition
                    {
                        SectionHeader = new ElfSectionHeader
                        {
                            Type = SHT_GROUP,
                            Alignment = 4,
                            EntrySize = (uint)sizeof(uint),
                        },
                        Name = ".group",
                        Stream = new MemoryStream(5 * sizeof(uint)),
                    };

                    // Write group flags
                    BinaryPrimitives.WriteUInt32LittleEndian(tempBuffer, GRP_COMDAT);
                    groupSection.Stream.Write(tempBuffer);

                    _comdatNameToElfSection.Add(comdatName, groupSection);
                }
            }

            _sections.Add(new ElfSectionDefinition
            {
                SectionHeader = new ElfSectionHeader
                {
                    Type = type,
                    Flags = flags,
                    Alignment = 1
                },
                Name = sectionName,
                Stream = sectionStream,
                GroupSection = groupSection,
            });

            // Emit section symbol into symbol table (for COMDAT the defining symbol is section symbol)
            Utf8String sectionNameUtf8 = new(sectionName);
            if (comdatName.IsNull)
            {
                // A split code section repeats its name, so each part after the first gets its own
                // key for the section symbol that debug information relocates against.
                if (_symbolNameToIndex.ContainsKey(sectionNameUtf8))
                    sectionNameUtf8 = new Utf8StringBuilder().Append(sectionNameUtf8).Append('$').Append(sectionIndex).ToUtf8String();
                _symbolNameToIndex[sectionNameUtf8] = (uint)_symbols.Count;
                _symbols.Add(new ElfSymbol
                {
                    Section = _sections[sectionIndex],
                    Info = STT_SECTION,
                });
            }

            if (_machine is EM_ARM && section.Type is SectionType.Executable)
            {
                _symbols.Add(new ElfSymbol
                {
                    Section = _sections[sectionIndex],
                    Info = STT_NOTYPE,
                    Name = new Utf8StringBuilder().Append(_nodeFactory.Target.IsArmV6 ? "$a."u8 : "$t."u8).Append(sectionIndex).ToUtf8String()
                });
            }

            base.CreateSection(section, comdatName, symbolName.IsNull ? sectionNameUtf8 : symbolName, sectionIndex, sectionStream);
        }

        protected internal override void UpdateSectionAlignment(int sectionIndex, int alignment)
        {
            ElfSectionDefinition elfSection = _sections[sectionIndex];
            elfSection.SectionHeader.Alignment = Math.Max(elfSection.SectionHeader.Alignment, (ulong)alignment);
        }

        protected internal override unsafe void EmitRelocation(
            int sectionIndex,
            long offset,
            Span<byte> data,
            RelocType relocType,
            Utf8String symbolName,
            long addend)
        {
            fixed (byte *pData = data)
            {
                addend -= relocType switch
                {
                    IMAGE_REL_BASED_REL32 => 4,
                    IMAGE_REL_BASED_THUMB_BRANCH24 => 4,
                    IMAGE_REL_BASED_THUMB_MOV32_PCREL => 12,
                    IMAGE_REL_BASED_ARM_BRANCH24 => 8,
                    _ => 0
                };

                if (!_useInlineRelocationAddends)
                {
                    // We read the addend from the data and clear it. This is necessary
                    // to produce correct addends in the `.rela` sections which override
                    // the destination with the addend from relocation table.
                    long inlineValue = Relocation.ReadValue(relocType, (void*)pData);
                    if (inlineValue != 0)
                    {
                        addend += inlineValue;
                        Relocation.WriteValue(relocType, (void*)pData, 0);
                    }
                }
                else
                {
                    if (relocType is IMAGE_REL_BASED_THUMB_MOV32_PCREL or IMAGE_REL_BASED_THUMB_MOV32)
                    {
                        long inlineValue = Relocation.ReadValue(relocType, (void*)pData);
                        addend += inlineValue;
                        Debug.Assert(addend >= short.MinValue && addend <= short.MaxValue);
                        // This expands into two relocations where each of them has to have the
                        // same base 16-bit addend + PC difference between the two instructions.
                        addend = relocType is IMAGE_REL_BASED_THUMB_MOV32_PCREL ?
                             (long)((((uint)(addend + 4) & 0xffff) << 16) + (ushort)addend) :
                             (long)((((uint)(addend) & 0xffff) << 16) + (ushort)addend);
                        Relocation.WriteValue(relocType, (void*)pData, addend);
                    }
                    else if (addend != 0)
                    {
                        long inlineValue = Relocation.ReadValue(relocType, (void*)pData);
                        Relocation.WriteValue(relocType, (void*)pData, inlineValue + addend);
                    }
                    addend = 0;

                    // Determine if this is call (BL[X]) or jump (B) since they use different
                    // relocation codes in ELF.
                    // B.W     1111 0Sii iiii iiii  10J1 Jiii iiii iiii
                    // BL      1111 0Sii iiii iiii  11J1 Jiii iiii iiii
                    // BLX     1111 0Sii iiii iiii  11J0 Jiii iiii iii0
                    if (relocType is IMAGE_REL_BASED_THUMB_BRANCH24 && (pData[3] & 0x40) != 0x40)
                    {
                        relocType = IMAGE_REL_ARM_JUMP24;
                    }

                    // An A32 unconditional BL or a BLX is a call (R_ARM_CALL). B, B<cond> and BL<cond> are
                    // jumps (R_ARM_JUMP24), since linkers write R_ARM_CALL as an unconditional BL or BLX.
                    // B<c>, BL<c> cccc 101L iiii iiii iiii iiii iiii iiii
                    // BLX         1111 101H iiii iiii iiii iiii iiii iiii
                    if (relocType is IMAGE_REL_BASED_ARM_BRANCH24 && (pData[3] == 0xEB || (pData[3] & 0xFE) == 0xFA))
                    {
                        relocType = IMAGE_REL_ARM_CALL;
                    }
                }
            }

            if (relocType is IMAGE_REL_BASED_RISCV64_PCREL_I or IMAGE_REL_BASED_RISCV64_PCREL_S)
            {
                // Native RISC-V ELF for a PC-relative load/store/addi is 2 instructions and 2 relocations, e.g.:
                //
                // .Lpcrel_hi:
                //     auipc reg,      pcrel_hi20(symbol)
                //     ld    reg, reg, pcrel_lo12(.Lpcrel_hi)    # note that this points at the label for 'auipc'
                //
                // Add a symbol for the auipc instruction so it can be pointed at by the LO12 relocation
                Utf8String name = new(GetRiscV64SymbolNameForPcrelRelocation(sectionIndex, offset));
                EmitSymbolDefinition(sectionIndex, name, offset, 2 * 4);
            }

            base.EmitRelocation(sectionIndex, offset, data, relocType, symbolName, addend);
        }

        private static string GetRiscV64SymbolNameForPcrelRelocation(int sectionIndex, long offset) => $".Lpcrel_hi{sectionIndex}_{offset:x}";

        private protected override void RecordRelocation(int sectionIndex, long offset, RelocType relocType, ISymbolNode target, Utf8String symbolName)
        {
            if (!_nodeFactory.Target.IsArmV6)
                return;

            if (target is IPCodeSymbolNode or ShadowMethodNode or ExternFunctionSymbolNode { RepresentsIndirectionCell: false })
            {
                _armFunctionSymbols ??= new();
                _armFunctionSymbols.Add(symbolName);
            }

            // ARMv6 code loads addresses from literal words placed between its instructions:
            // REL32 in JIT code, RELPTR32 in stubs.
            if (relocType is IMAGE_REL_BASED_REL32 or IMAGE_REL_BASED_RELPTR32 &&
                (_sections[sectionIndex].SectionHeader.Flags & SHF_EXECINSTR) != 0)
            {
                Debug.Assert(offset % 4 == 0);
                _armLiteralOffsets ??= new();
                if (!_armLiteralOffsets.TryGetValue(sectionIndex, out SortedSet<long> offsets))
                {
                    offsets = new SortedSet<long>();
                    _armLiteralOffsets.Add(sectionIndex, offsets);
                }
                offsets.Add(offset);
            }
        }

        /// <summary>
        /// Marks each run of literal words in ARMv6 code with a $d mapping symbol and the
        /// instruction after it with $a, so that disassemblers and the ISA checks do not decode
        /// the words as instructions.
        /// </summary>
        private void EmitArmLiteralMappingSymbols()
        {
            if (_armLiteralOffsets is null)
                return;

            Utf8String dataMappingSymbol = new("$d"u8);
            Utf8String codeMappingSymbol = new("$a"u8);
            foreach ((int sectionIndex, SortedSet<long> offsets) in _armLiteralOffsets)
            {
                foreach (long offset in offsets)
                {
                    if (!offsets.Contains(offset - 4))
                    {
                        _symbols.Add(new ElfSymbol
                        {
                            Name = dataMappingSymbol,
                            Value = (ulong)offset,
                            Section = _sections[sectionIndex],
                            Info = STT_NOTYPE,
                        });
                    }

                    if (!offsets.Contains(offset + 4))
                    {
                        _symbols.Add(new ElfSymbol
                        {
                            Name = codeMappingSymbol,
                            Value = (ulong)(offset + 4),
                            Section = _sections[sectionIndex],
                            Info = STT_NOTYPE,
                        });
                    }
                }
            }
        }

        /// <summary>
        /// Whether the relocations against an undefined symbol go to a thunk that branches to it. On
        /// ARMv6 only functions do: the address of a thunk is not the address of data.
        /// </summary>
        private bool NeedsArmThunk(Utf8String symbolName)
        {
            return !_nodeFactory.Target.IsArmV6 || (_armFunctionSymbols?.Contains(symbolName) ?? false);
        }

        private protected override void EmitSymbolTable(
            IDictionary<Utf8String, SymbolDefinition> definedSymbols,
            SortedSet<Utf8String> undefinedSymbols)
        {
            EmitArmLiteralMappingSymbols();

            List<ElfSymbol> sortedSymbols = new(definedSymbols.Count + undefinedSymbols.Count);
            foreach ((Utf8String name, SymbolDefinition definition) in definedSymbols)
            {
                var section = _sections[definition.SectionIndex];
                var type =
                    (section.SectionHeader.Flags & SHF_TLS) == SHF_TLS ? STT_TLS :
                    (section.SectionHeader.Flags & SHF_EXECINSTR) != SHF_EXECINSTR ? STT_OBJECT :
                    definition.Size > 0 ? STT_FUNC : STT_NOTYPE;
                sortedSymbols.Add(new ElfSymbol
                {
                    Name = name,
                    Value = (ulong)definition.Value,
                    Size = (ulong)definition.Size,
                    Section = _sections[definition.SectionIndex],
                    Info = (byte)(type | (STB_GLOBAL << 4)),
                    Other = definition.Global ? STV_DEFAULT : STV_HIDDEN,
                });
            }

            bool useArmThunks = _machine is EM_ARM && undefinedSymbols.Count > 0;
            int thunkSectionIndex = useArmThunks ? GetOrCreateSection(ArmTextThunkSection).SectionIndex : 0;
            int thunkSymbolsIndex = 0;
            if (useArmThunks && _nodeFactory.Target.IsArmV6)
            {
                UpdateSectionAlignment(thunkSectionIndex, 4);
            }

            foreach (Utf8String externSymbol in undefinedSymbols)
            {
                if (!_symbolNameToIndex.ContainsKey(externSymbol))
                {
                    sortedSymbols.Add(new ElfSymbol
                    {
                        Name = externSymbol,
                        Info = (STB_GLOBAL << 4),
                    });

                    if (useArmThunks && NeedsArmThunk(externSymbol))
                    {
                        sortedSymbols.Add(new ElfSymbol
                        {
                            Name = Utf8String.Concat(externSymbol.AsSpan(), "$thunk"u8),
                            Value = (ulong)((thunkSymbolsIndex * 4) | _nodeFactory.Target.CodeDelta),
                            Size = 4u,
                            Section = _sections[thunkSectionIndex],
                            Info = (byte)(STT_FUNC | (STB_GLOBAL << 4)),
                            Other = STV_HIDDEN,
                        });
                        thunkSymbolsIndex++;
                    }
                }
            }

            sortedSymbols.Sort((symA, symB) => Comparer<Utf8String>.Default.Compare(symA.Name, symB.Name));
            _localSymbolCount = (uint)_symbols.Count;
            _symbols.AddRange(sortedSymbols);
            uint symbolIndex = _localSymbolCount;
            foreach (ElfSymbol definedSymbol in sortedSymbols)
            {
                _symbolNameToIndex[definedSymbol.Name] = symbolIndex;
                symbolIndex++;
            }

            if (useArmThunks)
            {
                // For ARM32 we use MOVW/MOVT for branch relocations. That cannot be done for
                // external code since the MOVW/MOVT relocations are static only and equivalents
                // don't exist for the dynamic linker. In order to circumvent this issue we
                // create thunks in the .text.thunk section that contain BL.W jumps to the external
                // code. Our MOVW/MOVT relocations are then redirected to point to those thunks.
                // ARMv6 code loads addresses from REL32 literal words in the code, which would
                // equally need text relocations for a symbol the dynamic linker resolves.
                SectionWriter thunkSectionWriter = GetOrCreateSection(ArmTextThunkSection);
                Span<byte> relocationEntry = stackalloc byte[8];
                var relocationStream = new MemoryStream(8 * undefinedSymbols.Count);
                _sections[thunkSectionWriter.SectionIndex].RelocationStream = relocationStream;
                foreach (Utf8String externSymbol in undefinedSymbols)
                {
                    if (_symbolNameToIndex.TryGetValue(Utf8String.Concat(externSymbol.AsSpan(), "$thunk"u8), out uint thunkSymbolIndex))
                    {
                        // Write the relocation to external symbol for the thunk
                        BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry, (uint)thunkSectionWriter.Position);
                        BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry.Slice(4), ((uint)_symbolNameToIndex[externSymbol] << 8) | (_nodeFactory.Target.IsArmV6 ? R_ARM_JUMP24 : R_ARM_THM_JUMP24));
                        relocationStream.Write(relocationEntry);
                        // Write the thunk code:
                        if (_nodeFactory.Target.IsArmV6)
                        {
                            // B <offset>, A32, with the -8 of the PC bias as its inline addend
                            thunkSectionWriter.WriteLittleEndian<uint>(0xEAFFFFFE);
                        }
                        else
                        {
                            // B.W <offset>
                            thunkSectionWriter.WriteLittleEndian<uint>(0xBFFEF7FF);
                        }
                        // Redirect the extern symbol to our thunk to make our relocations point
                        // to the thunk
                        _symbolNameToIndex[externSymbol] = thunkSymbolIndex;
                    }
                }
            }

            // Update group sections links
            foreach ((Utf8String comdatName, ElfSectionDefinition groupSection) in _comdatNameToElfSection)
            {
                groupSection.SectionHeader.Info = (uint)_symbolNameToIndex[comdatName];
            }
        }

        private protected override void EmitRelocations(int sectionIndex, List<SymbolicRelocation> relocationList)
        {
            switch (_machine)
            {
                case EM_386:
                    EmitRelocationsX86(sectionIndex, relocationList);
                    break;
                case EM_X86_64:
                    EmitRelocationsX64(sectionIndex, relocationList);
                    break;
                case EM_ARM:
                    EmitRelocationsARM(sectionIndex, relocationList);
                    break;
                case EM_AARCH64:
                    EmitRelocationsARM64(sectionIndex, relocationList);
                    break;
                case EM_LOONGARCH:
                    EmitRelocationsLoongArch64(sectionIndex, relocationList);
                    break;
                case EM_RISCV:
                    EmitRelocationsRiscV64(sectionIndex, relocationList);
                    break;
                default:
                    Debug.Fail("Unsupported architecture");
                    break;
            }
        }

        private void EmitRelocationsX86(int sectionIndex, List<SymbolicRelocation> relocationList)
        {
            if (relocationList.Count > 0)
            {
                Span<byte> relocationEntry = stackalloc byte[8];
                var relocationStream = new MemoryStream(8 * relocationList.Count);
                _sections[sectionIndex].RelocationStream = relocationStream;
                foreach (SymbolicRelocation symbolicRelocation in relocationList)
                {
                    uint symbolIndex = _symbolNameToIndex[symbolicRelocation.SymbolName];
                    uint type = symbolicRelocation.Type switch
                    {
                        IMAGE_REL_BASED_HIGHLOW => R_386_32,
                        IMAGE_REL_BASED_RELPTR32 => R_386_PC32,
                        IMAGE_REL_BASED_REL32 => R_386_PLT32,
                        IMAGE_REL_TLSGD => R_386_TLS_GD,
                        IMAGE_REL_TPOFF => R_386_TLS_TPOFF,
                        _ => throw new NotSupportedException("Unknown relocation type: " + symbolicRelocation.Type)
                    };

                    BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry, (uint)symbolicRelocation.Offset);
                    BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry.Slice(4), ((uint)symbolIndex << 8) | type);
                    relocationStream.Write(relocationEntry);
                }
            }
        }

        private void EmitRelocationsX64(int sectionIndex, List<SymbolicRelocation> relocationList)
        {
            if (relocationList.Count > 0)
            {
                Span<byte> relocationEntry = stackalloc byte[24];
                var relocationStream = new MemoryStream(24 * relocationList.Count);
                _sections[sectionIndex].RelocationStream = relocationStream;
                foreach (SymbolicRelocation symbolicRelocation in relocationList)
                {
                    uint symbolIndex = _symbolNameToIndex[symbolicRelocation.SymbolName];
                    uint type = symbolicRelocation.Type switch
                    {
                        IMAGE_REL_BASED_HIGHLOW => R_X86_64_32,
                        IMAGE_REL_BASED_DIR64 => R_X86_64_64,
                        IMAGE_REL_BASED_RELPTR32 => R_X86_64_PC32,
                        IMAGE_REL_BASED_REL32 => R_X86_64_PLT32,
                        IMAGE_REL_TLSGD => R_X86_64_TLSGD,
                        IMAGE_REL_TPOFF => R_X86_64_TPOFF32,
                        _ => throw new NotSupportedException("Unknown relocation type: " + symbolicRelocation.Type)
                    };

                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry, (ulong)symbolicRelocation.Offset);
                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry.Slice(8), ((ulong)symbolIndex << 32) | type);
                    BinaryPrimitives.WriteInt64LittleEndian(relocationEntry.Slice(16), symbolicRelocation.Addend);
                    relocationStream.Write(relocationEntry);
                }
            }
        }

        private void EmitRelocationsARM(int sectionIndex, List<SymbolicRelocation> relocationList)
        {
            if (relocationList.Count > 0)
            {
                Span<byte> relocationEntry = stackalloc byte[8];
                var relocationStream = new MemoryStream(8 * relocationList.Count);
                _sections[sectionIndex].RelocationStream = relocationStream;
                foreach (SymbolicRelocation symbolicRelocation in relocationList)
                {
                    uint symbolIndex = _symbolNameToIndex[symbolicRelocation.SymbolName];
                    uint type = symbolicRelocation.Type switch
                    {
                        IMAGE_REL_BASED_ABSOLUTE => R_ARM_NONE,
                        IMAGE_REL_BASED_HIGHLOW => R_ARM_ABS32,
                        IMAGE_REL_BASED_RELPTR32 => R_ARM_REL32,
                        IMAGE_REL_BASED_REL32 => R_ARM_REL32,
                        IMAGE_REL_BASED_THUMB_MOV32 => R_ARM_THM_MOVW_ABS_NC,
                        IMAGE_REL_BASED_THUMB_MOV32_PCREL => R_ARM_THM_MOVW_PREL_NC,
                        IMAGE_REL_BASED_THUMB_BRANCH24 => R_ARM_THM_CALL,
                        IMAGE_REL_ARM_JUMP24 => R_ARM_THM_JUMP24,
                        IMAGE_REL_BASED_ARM_BRANCH24 => R_ARM_JUMP24,
                        IMAGE_REL_ARM_CALL => R_ARM_CALL,
                        IMAGE_REL_ARM_PREL31 => R_ARM_PREL31,
                        _ => throw new NotSupportedException("Unknown relocation type: " + symbolicRelocation.Type)
                    };

                    BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry, (uint)symbolicRelocation.Offset);
                    BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry.Slice(4), ((uint)symbolIndex << 8) | type);
                    relocationStream.Write(relocationEntry);

                    if (symbolicRelocation.Type is IMAGE_REL_BASED_THUMB_MOV32 or IMAGE_REL_BASED_THUMB_MOV32_PCREL)
                    {
                        BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry, (uint)(symbolicRelocation.Offset + 4));
                        BinaryPrimitives.WriteUInt32LittleEndian(relocationEntry.Slice(4), ((uint)symbolIndex << 8) | (type + 1));
                        relocationStream.Write(relocationEntry);
                    }
                }
            }
        }

        private void EmitRelocationsARM64(int sectionIndex, List<SymbolicRelocation> relocationList)
        {
            if (relocationList.Count > 0)
            {
                Span<byte> relocationEntry = stackalloc byte[24];
                var relocationStream = new MemoryStream(24 * relocationList.Count);
                _sections[sectionIndex].RelocationStream = relocationStream;
                foreach (SymbolicRelocation symbolicRelocation in relocationList)
                {
                    uint symbolIndex = _symbolNameToIndex[symbolicRelocation.SymbolName];
                    uint type = symbolicRelocation.Type switch
                    {
                        IMAGE_REL_BASED_DIR64 => R_AARCH64_ABS64,
                        IMAGE_REL_BASED_HIGHLOW => R_AARCH64_ABS32,
                        IMAGE_REL_BASED_RELPTR32 => R_AARCH64_PREL32,
                        IMAGE_REL_BASED_ARM64_BRANCH26 => R_AARCH64_CALL26,
                        IMAGE_REL_BASED_ARM64_PAGEBASE_REL21 => R_AARCH64_ADR_PREL_PG_HI21,
                        IMAGE_REL_BASED_ARM64_PAGEOFFSET_12A => R_AARCH64_ADD_ABS_LO12_NC,
                        IMAGE_REL_BASED_ARM64_PAGEOFFSET_12L => R_AARCH64_LDST64_ABS_LO12_NC,
                        IMAGE_REL_AARCH64_TLSLE_ADD_TPREL_HI12 => R_AARCH64_TLSLE_ADD_TPREL_HI12,
                        IMAGE_REL_AARCH64_TLSLE_ADD_TPREL_LO12_NC => R_AARCH64_TLSLE_ADD_TPREL_LO12_NC,
                        IMAGE_REL_AARCH64_TLSDESC_ADR_PAGE21 => R_AARCH64_TLSDESC_ADR_PAGE21,
                        IMAGE_REL_AARCH64_TLSDESC_LD64_LO12 => R_AARCH64_TLSDESC_LD64_LO12,
                        IMAGE_REL_AARCH64_TLSDESC_ADD_LO12 => R_AARCH64_TLSDESC_ADD_LO12,
                        IMAGE_REL_AARCH64_TLSDESC_CALL => R_AARCH64_TLSDESC_CALL,
                        _ => throw new NotSupportedException("Unknown relocation type: " + symbolicRelocation.Type)
                    };

                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry, (ulong)symbolicRelocation.Offset);
                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry.Slice(8), ((ulong)symbolIndex << 32) | type);
                    BinaryPrimitives.WriteInt64LittleEndian(relocationEntry.Slice(16), symbolicRelocation.Addend);
                    relocationStream.Write(relocationEntry);
                }
            }
        }

        private void EmitRelocationsLoongArch64(int sectionIndex, List<SymbolicRelocation> relocationList)
        {
            if (relocationList.Count > 0)
            {
                Span<byte> relocationEntry = stackalloc byte[24];
                var relocationStream = new MemoryStream(24 * relocationList.Count);
                _sections[sectionIndex].RelocationStream = relocationStream;
                foreach (SymbolicRelocation symbolicRelocation in relocationList)
                {
                    uint symbolIndex = _symbolNameToIndex[symbolicRelocation.SymbolName];
                    uint type = symbolicRelocation.Type switch
                    {
                        IMAGE_REL_BASED_DIR64 => R_LARCH_64,
                        IMAGE_REL_BASED_HIGHLOW => R_LARCH_32,
                        IMAGE_REL_BASED_RELPTR32 => R_LARCH_32_PCREL,
                        IMAGE_REL_BASED_LOONGARCH64_PC => R_LARCH_PCALA_HI20,
                        IMAGE_REL_BASED_LOONGARCH64_JIR => R_LARCH_CALL36,
                        _ => throw new NotSupportedException("Unknown relocation type: " + symbolicRelocation.Type)
                    };

                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry, (ulong)symbolicRelocation.Offset);
                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry.Slice(8), ((ulong)symbolIndex << 32) | type);
                    BinaryPrimitives.WriteInt64LittleEndian(relocationEntry.Slice(16), symbolicRelocation.Addend);
                    relocationStream.Write(relocationEntry);

                    if (symbolicRelocation.Type is IMAGE_REL_BASED_LOONGARCH64_PC)
                    {
                        BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry, (ulong)symbolicRelocation.Offset + 4);
                        BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry.Slice(8), ((ulong)symbolIndex << 32) | type + 1);
                        BinaryPrimitives.WriteInt64LittleEndian(relocationEntry.Slice(16), symbolicRelocation.Addend);
                        relocationStream.Write(relocationEntry);
                    }
                }
            }
        }

        private void EmitRelocationsRiscV64(int sectionIndex, List<SymbolicRelocation> relocationList)
        {
            if (relocationList.Count > 0)
            {
                Span<byte> relocationEntry = stackalloc byte[24];
                var relocationStream = new MemoryStream(24 * relocationList.Count);
                _sections[sectionIndex].RelocationStream = relocationStream;

                foreach (SymbolicRelocation symbolicRelocation in relocationList)
                {
                    uint symbolIndex = _symbolNameToIndex[symbolicRelocation.SymbolName];
                    uint type = symbolicRelocation.Type switch
                    {
                        IMAGE_REL_BASED_DIR64 => R_RISCV_64,
                        IMAGE_REL_BASED_HIGHLOW => R_RISCV_32,
                        IMAGE_REL_BASED_RELPTR32 => R_RISCV_32_PCREL,
                        IMAGE_REL_BASED_RISCV64_CALL_PLT => R_RISCV_CALL_PLT,
                        IMAGE_REL_BASED_RISCV64_PCREL_I => R_RISCV_PCREL_HI20,
                        IMAGE_REL_BASED_RISCV64_PCREL_S => R_RISCV_PCREL_HI20,
                        _ => throw new NotSupportedException("Unknown relocation type: " + symbolicRelocation.Type)
                    };

                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry, (ulong)symbolicRelocation.Offset);
                    BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry.Slice(8), ((ulong)symbolIndex << 32) | type);
                    BinaryPrimitives.WriteInt64LittleEndian(relocationEntry.Slice(16), symbolicRelocation.Addend);
                    relocationStream.Write(relocationEntry);

                    if (symbolicRelocation.Type is IMAGE_REL_BASED_RISCV64_PCREL_I or IMAGE_REL_BASED_RISCV64_PCREL_S)
                    {
                        // Emit another relocation which points at the previous instruction
                        Utf8String symbolName = new(GetRiscV64SymbolNameForPcrelRelocation(sectionIndex, symbolicRelocation.Offset));
                        symbolIndex = _symbolNameToIndex[symbolName];
                        type = symbolicRelocation.Type is IMAGE_REL_BASED_RISCV64_PCREL_I
                            ? R_RISCV_PCREL_LO12_I
                            : R_RISCV_PCREL_LO12_S;

                        BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry, (ulong)symbolicRelocation.Offset + 4);
                        BinaryPrimitives.WriteUInt64LittleEndian(relocationEntry.Slice(8), ((ulong)symbolIndex << 32) | type);
                        BinaryPrimitives.WriteInt64LittleEndian(relocationEntry.Slice(16), 0);
                        relocationStream.Write(relocationEntry);
                    }
                }
            }
        }

        private protected override void EmitSectionsAndLayout()
        {
            SectionWriter commentSectionWriter = GetOrCreateSection(CommentSection);
            commentSectionWriter.WriteUtf8String($".NET: ilc {Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>().InformationalVersion}");

            if (_machine == EM_ARM)
            {
                // Emit EABI attributes section
                // (Addenda to, and Errata in, the ABI for the Arm Architecture, 2023Q3)
                SectionWriter sectionWriter = GetOrCreateSection(ArmAttributesSection);
                // ILC has written the size of the subsection without its tag for the other ARM
                // targets, which GNU ld and lld accept; their objects stay as they are.
                EabiAttributesBuilder attributesBuilder = new EabiAttributesBuilder(sectionWriter, countSubsectionTag: _nodeFactory.Target.IsArmV6);
                attributesBuilder.StartSection("aeabi");
                attributesBuilder.WriteAttribute(Tag_conformance, "2.09");
                if (_nodeFactory.Target.IsArmV6)
                {
                    // ARM1176JZF-S, and nothing above it: one input tagged ARMv6T2 or later makes
                    // lld write MOVW/MOVT range extension thunks, which ARM1176 cannot run, and
                    // GNU ld merges the attributes of its inputs into those of its output.
                    attributesBuilder.WriteAttribute(Tag_CPU_name, "arm1176jzf-s");
                    attributesBuilder.WriteAttribute(Tag_CPU_arch, 7); // Arm v6KZ
                    attributesBuilder.WriteAttribute(Tag_ARM_ISA_use, 1); // Yes
                    attributesBuilder.WriteAttribute(Tag_THUMB_ISA_use, 1); // Thumb-1
                    attributesBuilder.WriteAttribute(Tag_FP_arch, 2); // VFPv2
                }
                else
                {
                    attributesBuilder.WriteAttribute(Tag_CPU_name, "arm7tdmi");
                    attributesBuilder.WriteAttribute(Tag_CPU_arch, 2); // Arm v4T / Arm7TDMI
                    attributesBuilder.WriteAttribute(Tag_ARM_ISA_use, 1); // Yes
                    attributesBuilder.WriteAttribute(Tag_THUMB_ISA_use, 3); // Yes, determined by Tag_CPU_arch / Tag_CPU_arch_profile
                }
                attributesBuilder.WriteAttribute(Tag_ABI_PCS_R9_use, 0); // R9 is callee-saved register
                attributesBuilder.WriteAttribute(Tag_ABI_PCS_RW_data, 1); // PC-relative
                attributesBuilder.WriteAttribute(Tag_ABI_PCS_RO_data, 1); // PC-relative
                attributesBuilder.WriteAttribute(Tag_ABI_PCS_GOT_use, 2); // indirect
                attributesBuilder.WriteAttribute(Tag_ABI_FP_denormal, 1);
                attributesBuilder.WriteAttribute(Tag_ABI_FP_exceptions, 0); // Unused
                attributesBuilder.WriteAttribute(Tag_ABI_FP_number_model, 3); // IEEE 754
                attributesBuilder.WriteAttribute(Tag_ABI_align_needed, 1); // 8-byte
                attributesBuilder.WriteAttribute(Tag_ABI_align_preserved, 1); // 8-byte
                attributesBuilder.WriteAttribute(Tag_ABI_VFP_args, _useSoftFPAbi ? 0ul : 1ul); // FP parameters passes in VFP registers
                attributesBuilder.WriteAttribute(Tag_CPU_unaligned_access, 0); // None
                attributesBuilder.EndSection();
            }
        }

        private protected override void EmitObjectFile(Stream outputFileStream)
        {
            switch (_machine)
            {
                case EM_386:
                case EM_ARM:
                    EmitObjectFile<uint>(outputFileStream);
                    break;
                default:
                    EmitObjectFile<ulong>(outputFileStream);
                    break;
            }
        }

        private void EmitObjectFile<TSize>(Stream outputFileStream)
            where TSize : struct, IBinaryInteger<TSize>
        {
            ElfStringTable _stringTable = new();
            uint sectionCount = 1; // NULL section
            bool hasSymTabExtendedIndices = false;
            Span<byte> tempBuffer = stackalloc byte[sizeof(uint)];

            // Merge the group sections at the end of the section lists
            _sections.AddRange(_comdatNameToElfSection.Values);

            // Add marker for non-executable stack
            _sections.Add(new ElfSectionDefinition
            {
                SectionHeader = new ElfSectionHeader { Type = SHT_PROGBITS },
                Name = ".note.GNU-stack",
                Stream = Stream.Null,
            });

            // Reserve all symbol names
            foreach (var symbol in _symbols)
            {
                if (!symbol.Name.IsNull)
                {
                    _stringTable.ReserveString(symbol.Name);
                }
            }

            // Layout the section content in the output file
            ulong currentOffset = (ulong)ElfHeader.GetSize<TSize>();
            foreach (var section in _sections)
            {
                _stringTable.ReserveString(new Utf8String(section.Name));

                if (section.SectionHeader.Alignment > 1)
                {
                    currentOffset = (ulong)((currentOffset + (ulong)section.SectionHeader.Alignment - 1) & ~(ulong)(section.SectionHeader.Alignment - 1));
                }

                // Update section layout
                section.SectionIndex = (uint)sectionCount;
                section.SectionHeader.Offset = currentOffset;
                section.SectionHeader.Size = (ulong)section.Stream.Length;

                // Record the section layout
                _outputSectionLayout.Add(new OutputSection(section.Name, currentOffset, currentOffset, (ulong)section.Stream.Length));

                if (section.SectionHeader.Type != SHT_NOBITS)
                {
                    currentOffset += (ulong)section.Stream.Length;
                }
                currentOffset += (ulong)section.RelocationStream.Length;
                sectionCount++;

                if (section.RelocationStream != Stream.Null)
                {
                    _stringTable.ReserveString(new Utf8String((_useInlineRelocationAddends ? ".rel" : ".rela") + section.Name));
                    sectionCount++;
                }

                // Write the section index into the section's group. We store all the groups
                // at the end so we can modify their contents in this loop safely.
                if (section.GroupSection is not null)
                {
                    BinaryPrimitives.WriteUInt32LittleEndian(tempBuffer, section.SectionIndex);
                    section.GroupSection.Stream.Write(tempBuffer);
                }
            }

            // Reserve names for the predefined sections
            _stringTable.ReserveString(new Utf8String(".strtab"u8));
            _stringTable.ReserveString(new Utf8String(".symtab"u8));
            if (sectionCount >= SHN_LORESERVE)
            {
                _stringTable.ReserveString(new Utf8String(".symtab_shndx"u8));
                hasSymTabExtendedIndices = true;
            }

            // Layout the string and symbol table
            uint strTabSectionIndex = sectionCount;
            currentOffset += _stringTable.Size;
            sectionCount++;
            uint symTabSectionIndex = sectionCount;
            currentOffset += (ulong)(_symbols.Count * ElfSymbol.GetSize<TSize>());
            sectionCount++;
            if (hasSymTabExtendedIndices)
            {
                currentOffset += (ulong)(_symbols.Count * sizeof(uint));
                sectionCount++;
            }

            // Update group section links
            foreach (ElfSectionDefinition groupSection in _comdatNameToElfSection.Values)
            {
                groupSection.SectionHeader.Link = symTabSectionIndex;
            }

            // Write the ELF file header
            ElfHeader elfHeader = new ElfHeader
            {
                Type = ET_REL,
                Machine = _machine,
                Version = EV_CURRENT,
                SegmentHeaderEntrySize = 0x38,
                SectionHeaderOffset = currentOffset,
                SectionHeaderEntrySize = (ushort)ElfSectionHeader.GetSize<TSize>(),
                SectionHeaderEntryCount = sectionCount < SHN_LORESERVE ? (ushort)sectionCount : (ushort)0u,
                StringTableIndex = strTabSectionIndex < SHN_LORESERVE ? (ushort)strTabSectionIndex : (ushort)SHN_XINDEX,
                Flags = _machine switch
                {
                    // For ARM32 claim conformance with the EABI specification, and for ARMv6 the hard-float ABI (EF_ARM_ABI_FLOAT_HARD)
                    EM_ARM => _nodeFactory.Target.IsArmV6 ? 0x05000400u : 0x05000000u,
                    EM_LOONGARCH => 0x43u, // For LoongArch ELF psABI specify the ABI version (1) and modifiers (64-bit GPRs, 64-bit FPRs)
                    EM_RISCV => 0x0005u, // EF_RISCV_RVC (RVC ABI) | EF_RISCV_FLOAT_ABI_DOUBLE (double precision floating-point ABI).
                    _ => 0u
                },
            };
            elfHeader.Write<TSize>(outputFileStream);

            // Write the section contents and relocations
            foreach (var section in _sections)
            {
                if (section.SectionHeader.Type != SHT_NOBITS)
                {
                    outputFileStream.Position = (long)section.SectionHeader.Offset;
                    section.Stream.Position = 0;
                    section.Stream.CopyTo(outputFileStream);
                    if (section.RelocationStream != Stream.Null)
                    {
                        section.RelocationStream.Position = 0;
                        section.RelocationStream.CopyTo(outputFileStream);
                    }
                }
            }

            // Write the string and symbol table contents
            ulong stringTableOffset = (ulong)outputFileStream.Position;
            _stringTable.Write(outputFileStream);

            ulong symbolTableOffset = (ulong)outputFileStream.Position;
            foreach (var symbol in _symbols)
            {
                symbol.Write<TSize>(outputFileStream, _stringTable);
            }

            ulong symbolTableExtendedIndicesOffset = (ulong)outputFileStream.Position;
            if (hasSymTabExtendedIndices)
            {
                foreach (var symbol in _symbols)
                {
                    uint index = symbol.Section?.SectionIndex ?? 0;
                    BinaryPrimitives.WriteUInt32LittleEndian(tempBuffer, index >= SHN_LORESERVE ? index : 0);
                    outputFileStream.Write(tempBuffer);
                }
            }

            // Finally, write the section headers

            // Null section
            ElfSectionHeader nullSectionHeader = new ElfSectionHeader
            {
                NameIndex = 0,
                Type = SHT_NULL,
                Flags = 0u,
                Address = 0u,
                Offset = 0u,
                Size = sectionCount >= SHN_LORESERVE ? sectionCount : 0u,
                Link = strTabSectionIndex >= SHN_LORESERVE ? strTabSectionIndex : 0u,
                Info = 0u,
                Alignment = 0u,
                EntrySize = 0u,
            };
            nullSectionHeader.Write<TSize>(outputFileStream);

            // User sections and their relocations
            foreach (var section in _sections)
            {
                if (section.LinkSection != null)
                {
                    section.SectionHeader.Link = section.LinkSection.SectionIndex;
                }
                section.SectionHeader.NameIndex = _stringTable.GetStringOffset(new Utf8String(section.Name));
                section.SectionHeader.Write<TSize>(outputFileStream);

                if (section.SectionHeader.Type != SHT_NOBITS &&
                    section.RelocationStream != Stream.Null)
                {
                    ElfSectionHeader relaSectionHeader = new ElfSectionHeader
                    {
                        NameIndex = _stringTable.GetStringOffset(new Utf8String((_useInlineRelocationAddends ? ".rel" : ".rela") + section.Name)),
                        Type = _useInlineRelocationAddends ? SHT_REL : SHT_RELA,
                        Flags = (section.GroupSection is not null ? SHF_GROUP : 0u) | SHF_INFO_LINK,
                        Address = 0u,
                        Offset = section.SectionHeader.Offset + section.SectionHeader.Size,
                        Size = (ulong)section.RelocationStream.Length,
                        Link = symTabSectionIndex,
                        Info = section.SectionIndex,
                        Alignment = 8u,
                        EntrySize = (ulong)default(TSize).GetByteCount() * (_useInlineRelocationAddends ? 2u : 3u),
                    };
                    relaSectionHeader.Write<TSize>(outputFileStream);
                }
            }

            // String table section
            ElfSectionHeader stringTableSectionHeader = new ElfSectionHeader
            {
                NameIndex = _stringTable.GetStringOffset(new Utf8String(".strtab"u8)),
                Type = SHT_STRTAB,
                Flags = 0u,
                Address = 0u,
                Offset = stringTableOffset,
                Size = _stringTable.Size,
                Link = 0u,
                Info = 0u,
                Alignment = 0u,
                EntrySize = 0u,
            };
            stringTableSectionHeader.Write<TSize>(outputFileStream);

            // Symbol table section
            ElfSectionHeader symbolTableSectionHeader = new ElfSectionHeader
            {
                NameIndex = _stringTable.GetStringOffset(new Utf8String(".symtab"u8)),
                Type = SHT_SYMTAB,
                Flags = 0u,
                Address = 0u,
                Offset = symbolTableOffset,
                Size = (ulong)(_symbols.Count * ElfSymbol.GetSize<TSize>()),
                Link = strTabSectionIndex,
                Info = _localSymbolCount,
                Alignment = 0u,
                EntrySize = (uint)ElfSymbol.GetSize<TSize>(),
            };
            symbolTableSectionHeader.Write<TSize>(outputFileStream);

            // If the symbol table has references to sections with indexes higher than
            // SHN_LORESERVE (0xFF00) we need to write them down in a separate table
            // in the .symtab_shndx section.
            if (hasSymTabExtendedIndices)
            {
                ElfSectionHeader sectionHeader = new ElfSectionHeader
                {
                    NameIndex = _stringTable.GetStringOffset(new Utf8String(".symtab_shndx"u8)),
                    Type = SHT_SYMTAB_SHNDX,
                    Flags = 0u,
                    Address = 0u,
                    Offset = symbolTableExtendedIndicesOffset,
                    Size = (ulong)(_symbols.Count * sizeof(uint)),
                    Link = symTabSectionIndex,
                    Info = 0u,
                    Alignment = 0u,
                    EntrySize = (uint)sizeof(uint),
                };
                sectionHeader.Write<TSize>(outputFileStream);
            }
        }

        private sealed class ElfSectionDefinition
        {
            public required ElfSectionHeader SectionHeader { get; init; }
            public uint SectionIndex { get; set; }
            public required string Name { get; init; }
            public required Stream Stream { get; init; }
            public Stream RelocationStream { get; set; } = Stream.Null;
            public ElfSectionDefinition GroupSection { get; init; }
            public ElfSectionDefinition LinkSection { get; set; }
        }

        private sealed class ElfHeader
        {
            private static ReadOnlySpan<byte> Magic => new byte[] { 0x7F, 0x45, 0x4C, 0x46 };

            public ushort Type { get; set; }
            public ushort Machine { get; set; }
            public uint Version { get; set; }
            public ulong EntryPoint { get; set; }
            public ulong SegmentHeaderOffset { get; set; }
            public ulong SectionHeaderOffset { get; set; }
            public uint Flags { get; set; }
            public ushort SegmentHeaderEntrySize { get; set; }
            public ushort SegmentHeaderEntryCount { get; set; }
            public ushort SectionHeaderEntrySize { get; set; }
            public ushort SectionHeaderEntryCount { get; set; }
            public ushort StringTableIndex { get; set; }

            public static int GetSize<TSize>()
                where TSize : struct, IBinaryInteger<TSize>
            {
                return
                    Magic.Length +
                    1 + // Class
                    1 + // Endianness
                    1 + // Header version
                    1 + // ABI
                    1 + // ABI version
                    7 + // Padding
                    sizeof(ushort) + // Type
                    sizeof(ushort) + // Machine
                    sizeof(uint) + // Version
                    default(TSize).GetByteCount() + // Entry point
                    default(TSize).GetByteCount() + // Segment header offset
                    default(TSize).GetByteCount() + // Section header offset
                    sizeof(uint) + // Flags
                    sizeof(ushort) + // ELF Header size
                    sizeof(ushort) + // Segment header entry size
                    sizeof(ushort) + // Segment header entry count
                    sizeof(ushort) + // Section header entry size
                    sizeof(ushort) + // Section header entry count
                    sizeof(ushort); // String table index
            }

            public void Write<TSize>(Stream stream)
                where TSize : struct, IBinaryInteger<TSize>
            {
                Span<byte> buffer = stackalloc byte[GetSize<TSize>()];

                buffer.Clear();
                Magic.CopyTo(buffer.Slice(0, Magic.Length));
                buffer[4] = typeof(TSize) == typeof(uint) ? ELFCLASS32 : ELFCLASS64;
                buffer[5] = ELFDATA2LSB;
                buffer[6] = 1;
                var tempBuffer = buffer.Slice(16);
                tempBuffer = tempBuffer.Slice(((IBinaryInteger<ushort>)Type).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(((IBinaryInteger<ushort>)Machine).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(((IBinaryInteger<uint>)Version).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(EntryPoint).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(SegmentHeaderOffset).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(SectionHeaderOffset).WriteLittleEndian(tempBuffer));
                BinaryPrimitives.WriteUInt32LittleEndian(tempBuffer, Flags);
                BinaryPrimitives.WriteUInt16LittleEndian(tempBuffer.Slice(4), (ushort)buffer.Length);
                BinaryPrimitives.WriteUInt16LittleEndian(tempBuffer.Slice(6), SegmentHeaderEntrySize);
                BinaryPrimitives.WriteUInt16LittleEndian(tempBuffer.Slice(8), SegmentHeaderEntryCount);
                BinaryPrimitives.WriteUInt16LittleEndian(tempBuffer.Slice(10), SectionHeaderEntrySize);
                BinaryPrimitives.WriteUInt16LittleEndian(tempBuffer.Slice(12), SectionHeaderEntryCount);
                BinaryPrimitives.WriteUInt16LittleEndian(tempBuffer.Slice(14), StringTableIndex);

                stream.Write(buffer);
            }
        }

        private sealed class ElfSectionHeader
        {
            public uint NameIndex { get; set; }
            public uint Type { get; set; }
            public ulong Flags { get; set; }
            public ulong Address { get; set; }
            public ulong Offset { get; set; }
            public ulong Size { get; set; }
            public uint Link { get; set; }
            public uint Info { get; set; }
            public ulong Alignment { get; set; }
            public ulong EntrySize { get; set; }

            public static int GetSize<TSize>()
                where TSize : struct, IBinaryInteger<TSize>
            {
                return
                    sizeof(uint) + // Name index
                    sizeof(uint) + // Type
                    default(TSize).GetByteCount() + // Flags
                    default(TSize).GetByteCount() + // Address
                    default(TSize).GetByteCount() + // Offset
                    default(TSize).GetByteCount() + // Size
                    sizeof(uint) + // Link
                    sizeof(uint) + // Info
                    default(TSize).GetByteCount() + // Alignment
                    default(TSize).GetByteCount(); // Entry size
            }

            public void Write<TSize>(Stream stream)
                where TSize : struct, IBinaryInteger<TSize>
            {
                Span<byte> buffer = stackalloc byte[GetSize<TSize>()];
                var tempBuffer = buffer;

                tempBuffer = tempBuffer.Slice(((IBinaryInteger<uint>)NameIndex).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(((IBinaryInteger<uint>)Type).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(Flags).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(Address).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(Offset).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(Size).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(((IBinaryInteger<uint>)Link).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(((IBinaryInteger<uint>)Info).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(Alignment).WriteLittleEndian(tempBuffer));
                tempBuffer = tempBuffer.Slice(TSize.CreateChecked(EntrySize).WriteLittleEndian(tempBuffer));

                stream.Write(buffer);
            }
        }

        private sealed class ElfSymbol
        {
            public Utf8String Name { get; init; }
            public ulong Value { get; init; }
            public ulong Size { get; init; }
            public ElfSectionDefinition Section { get; init; }
            public byte Info { get; init; }
            public byte Other { get; init; }

            public static int GetSize<TSize>()
                where TSize : struct, IBinaryInteger<TSize>
            {
                return typeof(TSize) == typeof(uint) ? 16 : 24;
            }

            public void Write<TSize>(Stream stream, ElfStringTable stringTable)
                where TSize : struct, IBinaryInteger<TSize>
            {
                Span<byte> buffer = stackalloc byte[GetSize<TSize>()];
                ushort sectionIndex;

                sectionIndex = Section is { SectionIndex: >= SHN_LORESERVE } ?
                    (ushort)SHN_XINDEX :
                    (Section is not null ? (ushort)Section.SectionIndex : (ushort)0u);

                BinaryPrimitives.WriteUInt32LittleEndian(buffer, !Name.IsNull ? stringTable.GetStringOffset(Name) : 0);
                if (typeof(TSize) == typeof(uint))
                {
                    TSize.CreateChecked(Value).WriteLittleEndian(buffer.Slice(4));
                    TSize.CreateChecked(Size).WriteLittleEndian(buffer.Slice(8));
                    buffer[12] = Info;
                    buffer[13] = Other;
                    BinaryPrimitives.WriteUInt16LittleEndian(buffer.Slice(14), sectionIndex);
                }
                else
                {
                    buffer[4] = Info;
                    buffer[5] = Other;
                    BinaryPrimitives.WriteUInt16LittleEndian(buffer.Slice(6), sectionIndex);
                    BinaryPrimitives.WriteUInt64LittleEndian(buffer.Slice(8), Value);
                    BinaryPrimitives.WriteUInt64LittleEndian(buffer.Slice(16), Size);
                }

                stream.Write(buffer);
            }
        }

        private sealed class ElfStringTable : StringTableBuilder
        {
            public ElfStringTable()
            {
                // Always start the table with empty string
                GetStringOffset(Utf8String.Empty);
            }
        }
    }
}
