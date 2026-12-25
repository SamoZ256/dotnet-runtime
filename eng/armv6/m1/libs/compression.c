#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "harness.h"

typedef struct
{
    uint8_t* nextIn;
    uint8_t* nextOut;
    char* msg;
    void* internalState;
    uint32_t availIn;
    uint32_t availOut;
} PAL_ZStream;

enum
{
    PAL_Z_FINISH = 4,
    PAL_Z_OK = 0,
    PAL_Z_STREAMEND = 1,
    PAL_Z_DEFAULTCOMPRESSION = -1,
    PAL_Z_DEFLATED = 8,
    PAL_Z_DEFAULTSTRATEGY = 0,
};

int32_t CompressionNative_DeflateInit2_(PAL_ZStream* stream, int32_t level, int32_t method, int32_t windowBits, int32_t memLevel, int32_t strategy);
int32_t CompressionNative_Deflate(PAL_ZStream* stream, int32_t flush);
int32_t CompressionNative_DeflateEnd(PAL_ZStream* stream);
int32_t CompressionNative_InflateInit2_(PAL_ZStream* stream, int32_t windowBits);
int32_t CompressionNative_Inflate(PAL_ZStream* stream, int32_t flush);
int32_t CompressionNative_InflateEnd(PAL_ZStream* stream);
uint32_t CompressionNative_Crc32(uint32_t crc, uint8_t* buffer, int32_t len);
uint32_t CompressionNative_CompressBound(uint32_t sourceLen);

enum
{
    BrotliEncoderParameterQuality = 1,
    BrotliEncoderParameterLGWin = 2,
    BrotliEncoderOperationFinish = 2,
    BrotliDecoderResultSuccess = 1,
    BrotliDecoderResultNeedsMoreInput = 2,
    BrotliQuality = 4,
    BrotliWindow = 22,
    BrotliModeGeneric = 0,
};

void* BrotliEncoderCreateInstance(void* allocFunc, void* freeFunc, void* opaque);
int32_t BrotliEncoderSetParameter(void* state, int32_t parameter, uint32_t value);
int32_t BrotliEncoderCompressStream(void* state, int32_t op, size_t* availableIn, uint8_t** nextIn, size_t* availableOut, uint8_t** nextOut, size_t* totalOut);
int32_t BrotliEncoderHasMoreOutput(void* state);
size_t BrotliEncoderMaxCompressedSize(size_t inputSize);
void BrotliEncoderDestroyInstance(void* state);
int32_t BrotliEncoderCompress(int32_t quality, int32_t window, int32_t mode, size_t availableInput, uint8_t* inBytes, size_t* availableOutput, uint8_t* outBytes);
void* BrotliDecoderCreateInstance(void* allocFunc, void* freeFunc, void* opaque);
int32_t BrotliDecoderDecompressStream(void* state, size_t* availableIn, uint8_t** nextIn, size_t* availableOut, uint8_t** nextOut, size_t* totalOut);
int32_t BrotliDecoderDecompress(size_t availableInput, uint8_t* inBytes, size_t* availableOutput, uint8_t* outBytes);
int32_t BrotliDecoderIsFinished(void* state);
void BrotliDecoderDestroyInstance(void* state);

typedef struct
{
    uint8_t* src;
    size_t size;
    size_t pos;
} ZstdInBuffer;

typedef struct
{
    uint8_t* dst;
    size_t size;
    size_t pos;
} ZstdOutBuffer;

enum
{
    ZSTD_c_compressionLevel = 100,
    ZSTD_e_end = 2,
};

void* ZSTD_createCCtx(void);
size_t ZSTD_freeCCtx(void* cctx);
void* ZSTD_createDCtx(void);
size_t ZSTD_freeDCtx(void* dctx);
size_t ZSTD_compressBound(size_t srcSize);
size_t ZSTD_compress2(void* cctx, uint8_t* dst, size_t dstCapacity, uint8_t* src, size_t srcSize);
size_t ZSTD_CCtx_setParameter(void* cctx, int32_t param, int32_t value);
size_t ZSTD_compressStream2(void* cctx, ZstdOutBuffer* output, ZstdInBuffer* input, int32_t endOp);
size_t ZSTD_decompressDCtx(void* dctx, uint8_t* dst, size_t dstCapacity, uint8_t* src, size_t srcSize);
uint64_t ZSTD_decompressBound(uint8_t* src, size_t srcSize);
size_t ZSTD_decompressStream(void* dctx, ZstdOutBuffer* output, ZstdInBuffer* input);
int32_t ZSTD_defaultCLevel(void);
uint32_t ZSTD_isError(size_t result);

// The Brotli and Zstandard streams pass through buffers smaller than the data, so that
// those codecs have to suspend and resume.
#define Chunk 4096

static uint8_t s_data[65536];

// Text with varying numbers: compressible, but not trivially.
static void fill_data(void)
{
    uint32_t state = 1;
    size_t length = 0;
    while (length < sizeof(s_data))
    {
        char line[64];
        state = state * 1103515245 + 12345;
        int count = snprintf(line, sizeof(line), "line %zu: value %u\n", length, state >> 16);
        size_t copy = sizeof(s_data) - length < (size_t)count ? sizeof(s_data) - length : (size_t)count;
        memcpy(s_data + length, line, copy);
        length += copy;
    }
}

static bool is_data(const uint8_t* buffer, size_t length)
{
    return length == sizeof(s_data) && memcmp(buffer, s_data, sizeof(s_data)) == 0;
}

static uint32_t read_le32(const uint8_t* p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void check_zlib(const char* name, int32_t windowBits, uint8_t* compressed, size_t capacity, uint8_t* output)
{
    PAL_ZStream stream = { 0 };
    int32_t init = CompressionNative_DeflateInit2_(&stream, PAL_Z_DEFAULTCOMPRESSION, PAL_Z_DEFLATED, windowBits, 8, PAL_Z_DEFAULTSTRATEGY);
    if (init != PAL_Z_OK)
    {
        check(false, name, "CompressionNative_DeflateInit2_ returned %d", init);
        return;
    }

    stream.nextIn = s_data;
    stream.availIn = sizeof(s_data);
    stream.nextOut = compressed;
    stream.availOut = (uint32_t)capacity;
    int32_t deflate = CompressionNative_Deflate(&stream, PAL_Z_FINISH);
    size_t compressedLength = capacity - stream.availOut;
    int32_t deflateEnd = CompressionNative_DeflateEnd(&stream);

    bool trailer = true;
    if (windowBits > 15)
    {
        // gzip: magic, then CRC-32 and size of the input at the end.
        trailer = compressedLength > 18 && compressed[0] == 0x1f && compressed[1] == 0x8b &&
            read_le32(compressed + compressedLength - 8) == CompressionNative_Crc32(0, s_data, sizeof(s_data)) &&
            read_le32(compressed + compressedLength - 4) == sizeof(s_data);
    }

    memset(&stream, 0, sizeof(stream));
    init = CompressionNative_InflateInit2_(&stream, windowBits);
    if (init != PAL_Z_OK)
    {
        check(false, name, "CompressionNative_InflateInit2_ returned %d", init);
        return;
    }

    stream.nextIn = compressed;
    stream.availIn = (uint32_t)compressedLength;
    stream.nextOut = output;
    stream.availOut = sizeof(s_data) + 1;
    int32_t inflate = CompressionNative_Inflate(&stream, PAL_Z_FINISH);
    size_t outputLength = sizeof(s_data) + 1 - stream.availOut;
    int32_t inflateEnd = CompressionNative_InflateEnd(&stream);

    check(deflate == PAL_Z_STREAMEND && deflateEnd == PAL_Z_OK && trailer && compressedLength < sizeof(s_data) / 2 &&
        inflate == PAL_Z_STREAMEND && inflateEnd == PAL_Z_OK && is_data(output, outputLength),
        name, "%zu -> %zu -> %zu bytes, deflate %d, inflate %d", sizeof(s_data), compressedLength, outputLength, deflate, inflate);
}

static void check_brotli(uint8_t* compressed, size_t capacity, uint8_t* output)
{
    size_t compressedLength = capacity;
    size_t outputLength = sizeof(s_data);
    int32_t encoded = BrotliEncoderCompress(BrotliQuality, BrotliWindow, BrotliModeGeneric, sizeof(s_data), s_data, &compressedLength, compressed);
    int32_t decoded = BrotliDecoderDecompress(compressedLength, compressed, &outputLength, output);
    check(encoded == 1 && decoded == BrotliDecoderResultSuccess && compressedLength < sizeof(s_data) / 2 && is_data(output, outputLength),
        "Brotli one-shot round trip", "%zu -> %zu -> %zu bytes", sizeof(s_data), compressedLength, outputLength);

    void* encoder = BrotliEncoderCreateInstance(NULL, NULL, NULL);
    bool parameters = encoder != NULL && BrotliEncoderSetParameter(encoder, BrotliEncoderParameterQuality, BrotliQuality) &&
        BrotliEncoderSetParameter(encoder, BrotliEncoderParameterLGWin, BrotliWindow);
    uint8_t* nextIn = s_data;
    size_t availableIn = sizeof(s_data);
    uint8_t* nextOut = compressed;
    size_t totalOut;
    bool encodedStream = parameters;
    // Like the managed encoder, finish once a call has neither input to consume nor output to write.
    while (encodedStream)
    {
        size_t availableOut = Chunk;
        encodedStream = (size_t)(nextOut - compressed) + Chunk <= capacity &&
            BrotliEncoderCompressStream(encoder, BrotliEncoderOperationFinish, &availableIn, &nextIn, &availableOut, &nextOut, &totalOut);
        if (availableOut == Chunk && availableIn == 0 && !BrotliEncoderHasMoreOutput(encoder))
        {
            break;
        }
    }
    compressedLength = (size_t)(nextOut - compressed);
    if (encoder != NULL)
    {
        BrotliEncoderDestroyInstance(encoder);
    }

    void* decoder = BrotliDecoderCreateInstance(NULL, NULL, NULL);
    nextIn = compressed;
    nextOut = output;
    size_t availableOut = sizeof(s_data);
    int32_t result = BrotliDecoderResultNeedsMoreInput;
    size_t offset = 0;
    while (decoder != NULL && result == BrotliDecoderResultNeedsMoreInput && offset < compressedLength)
    {
        availableIn = compressedLength - offset < Chunk ? compressedLength - offset : Chunk;
        nextIn = compressed + offset;
        result = BrotliDecoderDecompressStream(decoder, &availableIn, &nextIn, &availableOut, &nextOut, &totalOut);
        offset = (size_t)(nextIn - compressed);
    }
    bool finished = decoder != NULL && BrotliDecoderIsFinished(decoder);
    if (decoder != NULL)
    {
        BrotliDecoderDestroyInstance(decoder);
    }

    outputLength = (size_t)(nextOut - output);
    check(encodedStream && result == BrotliDecoderResultSuccess && finished && is_data(output, outputLength),
        "Brotli streaming round trip", "%zu -> %zu -> %zu bytes in %d-byte chunks", sizeof(s_data), compressedLength, outputLength, Chunk);
}

static void check_zstd(uint8_t* compressed, size_t capacity, uint8_t* output)
{
    void* cctx = ZSTD_createCCtx();
    void* dctx = ZSTD_createDCtx();
    if (cctx == NULL || dctx == NULL)
    {
        check(false, "ZSTD_createCCtx/ZSTD_createDCtx", "%p %p", cctx, dctx);
        return;
    }

    int32_t level = ZSTD_defaultCLevel();
    size_t setLevel = ZSTD_CCtx_setParameter(cctx, ZSTD_c_compressionLevel, level);
    size_t compressedLength = ZSTD_compress2(cctx, compressed, capacity, s_data, sizeof(s_data));
    bool encoded = !ZSTD_isError(setLevel) && !ZSTD_isError(compressedLength) && compressedLength < sizeof(s_data) / 2 &&
        read_le32(compressed) == 0xfd2fb528;
    uint64_t bound = encoded ? ZSTD_decompressBound(compressed, compressedLength) : 0;
    size_t outputLength = encoded ? ZSTD_decompressDCtx(dctx, output, sizeof(s_data), compressed, compressedLength) : 0;
    check(level == 3 && encoded && bound == sizeof(s_data) && !ZSTD_isError(outputLength) && is_data(output, outputLength),
        "Zstandard one-shot round trip", "level %d, %zu -> %zu -> %zu bytes, bound %llu", level, sizeof(s_data),
        compressedLength, outputLength, (unsigned long long)bound);

    ZstdInBuffer input = { s_data, sizeof(s_data), 0 };
    ZstdOutBuffer out = { compressed, 0, 0 };
    size_t remaining = 1;
    while (remaining != 0 && !ZSTD_isError(remaining) && out.size < capacity)
    {
        out.size = out.size + Chunk < capacity ? out.size + Chunk : capacity;
        remaining = ZSTD_compressStream2(cctx, &out, &input, ZSTD_e_end);
    }
    bool encodedStream = remaining == 0;
    compressedLength = out.pos;

    input = (ZstdInBuffer){ compressed, 0, 0 };
    out = (ZstdOutBuffer){ output, sizeof(s_data), 0 };
    remaining = 1;
    while (remaining != 0 && !ZSTD_isError(remaining) && input.size < compressedLength)
    {
        input.size = input.size + Chunk < compressedLength ? input.size + Chunk : compressedLength;
        remaining = ZSTD_decompressStream(dctx, &out, &input);
    }
    check(encodedStream && remaining == 0 && is_data(output, out.pos),
        "Zstandard streaming round trip", "%zu -> %zu -> %zu bytes in %d-byte chunks", sizeof(s_data), compressedLength, out.pos, Chunk);

    ZSTD_freeCCtx(cctx);
    ZSTD_freeDCtx(dctx);
}

void check_compression(void)
{
    static uint8_t digits[] = "123456789";
    uint32_t crc = CompressionNative_Crc32(0, digits, 9);
    check(crc == 0xcbf43926, "CompressionNative_Crc32", "check value %08x", crc);

    fill_data();
    size_t capacity = CompressionNative_CompressBound(sizeof(s_data)) + 64;
    if (BrotliEncoderMaxCompressedSize(sizeof(s_data)) > capacity)
    {
        capacity = BrotliEncoderMaxCompressedSize(sizeof(s_data));
    }
    if (ZSTD_compressBound(sizeof(s_data)) > capacity)
    {
        capacity = ZSTD_compressBound(sizeof(s_data));
    }

    uint8_t* compressed = malloc(capacity);
    uint8_t* output = malloc(sizeof(s_data) + 1);
    if (compressed == NULL || output == NULL)
    {
        check(false, "compression buffers", "%zu bytes", capacity);
        return;
    }

    check_zlib("zlib raw deflate round trip", -15, compressed, capacity, output);
    check_zlib("zlib round trip", 15, compressed, capacity, output);
    check_zlib("gzip round trip", 31, compressed, capacity, output);
    check_brotli(compressed, capacity, output);
    check_zstd(compressed, capacity, output);

    free(compressed);
    free(output);
}
