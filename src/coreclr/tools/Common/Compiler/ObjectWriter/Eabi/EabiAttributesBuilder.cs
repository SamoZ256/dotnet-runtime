// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;

using static ILCompiler.ObjectWriter.EabiNative;

namespace ILCompiler.ObjectWriter
{
    /// <summary>
    /// Builder class for constructing the .ARM.attributes table that
    /// describes the parameters of the emitted ARM code for use by the
    /// linker or debugger.
    /// </summary>
    internal sealed class EabiAttributesBuilder
    {
        private readonly SectionWriter _sectionWriter;
        private readonly bool _countSubsectionTag;
        private long _sectionSizePosition;
        private byte[] _sectionSize;
        private long _subsectionPosition;
        private long _subsectionSizePosition;
        private byte[] _subsectionSize;

        /// <param name="sectionWriter">The writer of the .ARM.attributes section.</param>
        /// <param name="countSubsectionTag">Whether the size of the file subsection counts its tag, as the ABI requires.</param>
        public EabiAttributesBuilder(SectionWriter sectionWriter, bool countSubsectionTag)
        {
            _sectionWriter = sectionWriter;
            _countSubsectionTag = countSubsectionTag;

            // Version
            _sectionWriter.WriteByte(0x41);
        }

        public void StartSection(string vendor)
        {
            Debug.Assert(_sectionSize is null);
            Debug.Assert(_subsectionSize is null);

            _sectionSizePosition = _sectionWriter.Position;
            _sectionSize = new byte[4];
            _sectionWriter.EmitData(_sectionSize);

            _sectionWriter.WriteUtf8String(vendor);

            _subsectionPosition = _sectionWriter.Position;
            _sectionWriter.WriteByte((byte)Tag_File);

            _subsectionSizePosition = _sectionWriter.Position;
            _subsectionSize = new byte[4];
            _sectionWriter.EmitData(_subsectionSize);
        }

        public void EndSection()
        {
            Debug.Assert(_sectionSize is not null);
            Debug.Assert(_subsectionSize is not null);

            long subsectionStart = _countSubsectionTag ? _subsectionPosition : _subsectionSizePosition;
            BinaryPrimitives.WriteUInt32LittleEndian(_subsectionSize, (uint)(_sectionWriter.Position - subsectionStart));
            BinaryPrimitives.WriteUInt32LittleEndian(_sectionSize, (uint)(_sectionWriter.Position - _sectionSizePosition));

            _sectionSize = null;
            _subsectionSize = null;
        }

        public void WriteAttribute(uint tag, ulong value)
        {
            Debug.Assert(_subsectionSize is not null);

            _sectionWriter.WriteULEB128(tag);
            _sectionWriter.WriteULEB128(value);
        }

        public void WriteAttribute(uint tag, string value)
        {
            Debug.Assert(_subsectionSize is not null);

            _sectionWriter.WriteULEB128(tag);
            _sectionWriter.WriteUtf8String(value);
        }
    }
}
