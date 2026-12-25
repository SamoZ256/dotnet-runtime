#include <stdio.h>
#include <string.h>

#include "harness.h"

// Generated at build time: g_certificate (a self-signed DER certificate) and its validity
// period CertificateNotBefore and CertificateNotAfter in Unix time.
#include "certificate.h"

int32_t CryptoNative_EnsureOpenSslInitialized(void);
int64_t CryptoNative_OpenSslVersionNumber(void);
const void* CryptoNative_EvpSha256(void);
int32_t CryptoNative_EvpDigestOneShot(const void* type, const void* source, int32_t sourceSize, uint8_t* md, uint32_t* mdSize);
int32_t CryptoNative_HmacOneShot(const void* type, const uint8_t* key, int32_t keySize, const uint8_t* source, int32_t sourceSize, uint8_t* md, int32_t* mdSize);
void* CryptoNative_DecodeX509(const uint8_t* buf, int32_t len);
void* CryptoNative_X509UpRef(void* x509);
void CryptoNative_X509Destroy(void* x509);
void* CryptoNative_NewX509Stack(void);
int32_t CryptoNative_PushX509StackField(void* stack, void* x509);
void CryptoNative_RecursiveFreeX509Stack(void* stack);
void* CryptoNative_X509ChainNew(void* systemTrust, void* userTrust);
int32_t CryptoNative_X509StoreSetVerifyTime(void* store, int64_t unixTime);
void CryptoNative_X509StoreDestroy(void* store);
void* CryptoNative_X509StoreCtxCreate(void);
int32_t CryptoNative_X509StoreCtxInit(void* ctx, void* store, void* x509, void* extraStore);
int32_t CryptoNative_X509VerifyCert(void* ctx);
int32_t CryptoNative_X509StoreCtxGetError(void* ctx);
void CryptoNative_X509StoreCtxDestroy(void* ctx);

enum
{
    X509_V_OK = 0,
    X509_V_ERR_CERT_NOT_YET_VALID = 9,
    X509_V_ERR_CERT_HAS_EXPIRED = 10,
};

#define SecondsPerDay 86400

static bool is_hex(const uint8_t* digest, size_t length, const char* expected)
{
    char hex[129] = { 0 };
    for (size_t i = 0; i < length && i < 64; i++)
    {
        snprintf(hex + 2 * i, 3, "%02x", digest[i]);
    }

    return strcmp(hex, expected) == 0;
}

// Builds and verifies a chain for the certificate with itself as the only trust anchor,
// as X509Chain does with X509ChainTrustMode.CustomRootTrust, and returns the X509_V_*
// status. *timeSet receives the result of setting the verification time.
static int32_t verify_at(void* certificate, int64_t time, int32_t* timeSet)
{
    void* trust = CryptoNative_NewX509Stack();
    CryptoNative_PushX509StackField(trust, CryptoNative_X509UpRef(certificate));
    void* store = CryptoNative_X509ChainNew(trust, NULL);
    CryptoNative_RecursiveFreeX509Stack(trust);
    void* untrusted = CryptoNative_NewX509Stack();
    void* ctx = CryptoNative_X509StoreCtxCreate();
    int32_t status = -1;
    *timeSet = 0;
    if (store != NULL && untrusted != NULL && ctx != NULL)
    {
        *timeSet = CryptoNative_X509StoreSetVerifyTime(store, time);
        if (CryptoNative_X509StoreCtxInit(ctx, store, certificate, untrusted) == 1)
        {
            CryptoNative_X509VerifyCert(ctx);
            status = CryptoNative_X509StoreCtxGetError(ctx);
        }
    }

    CryptoNative_X509StoreCtxDestroy(ctx);
    CryptoNative_RecursiveFreeX509Stack(untrusted);
    CryptoNative_X509StoreDestroy(store);
    return status;
}

static void check_x509(int libSslTimeBits)
{
    void* certificate = CryptoNative_DecodeX509(g_certificate, sizeof(g_certificate));
    if (certificate == NULL)
    {
        check(false, "CryptoNative_DecodeX509", "%zu bytes", sizeof(g_certificate));
        return;
    }

    int32_t timeSet[3];
    int32_t early = verify_at(certificate, CertificateNotBefore - SecondsPerDay, &timeSet[0]);
    int32_t valid = verify_at(certificate, CertificateNotBefore + SecondsPerDay, &timeSet[1]);
    int32_t expired = verify_at(certificate, CertificateNotAfter + SecondsPerDay, &timeSet[2]);
    check(timeSet[0] == 1 && timeSet[1] == 1 && timeSet[2] == 1 &&
        early == X509_V_ERR_CERT_NOT_YET_VALID && valid == X509_V_OK && expired == X509_V_ERR_CERT_HAS_EXPIRED,
        "CryptoNative_X509StoreSetVerifyTime", "%d-bit time_t libssl: before, within, after validity: %d, %d, %d",
        libSslTimeBits, early, valid, expired);

    // The shim refuses times that a 32-bit time_t libssl cannot represent.
    int32_t time2038Set;
    int32_t status2038 = verify_at(certificate, Time2038, &time2038Set);
    bool expected = libSslTimeBits == 32 ? time2038Set == 0 : time2038Set == 1 && status2038 == X509_V_ERR_CERT_HAS_EXPIRED;
    check(expected, "CryptoNative_X509StoreSetVerifyTime after 2038", "%d-bit time_t libssl: set %d, status %d",
        libSslTimeBits, time2038Set, status2038);

    CryptoNative_X509Destroy(certificate);
}

void check_crypto(int libSslTimeBits)
{
    int32_t initialized = CryptoNative_EnsureOpenSslInitialized();
    int64_t version = initialized == 0 ? CryptoNative_OpenSslVersionNumber() : 0;
    check(initialized == 0 && version >> 28 == 3, "CryptoNative_EnsureOpenSslInitialized", "OpenSSL 0x%llx", (long long)version);
    if (initialized != 0)
    {
        return;
    }

    uint8_t digest[64];
    uint32_t digestSize = sizeof(digest);
    int32_t result = CryptoNative_EvpDigestOneShot(CryptoNative_EvpSha256(), "abc", 3, digest, &digestSize);
    check(result == 1 && digestSize == 32 &&
        is_hex(digest, digestSize, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        "CryptoNative_EvpDigestOneShot", "SHA-256 of abc: %d, %u bytes", result, digestSize);

    static const uint8_t key[] = "Jefe";
    static const uint8_t data[] = "what do ya want for nothing?";
    int32_t macSize = sizeof(digest);
    result = CryptoNative_HmacOneShot(CryptoNative_EvpSha256(), key, sizeof(key) - 1, data, sizeof(data) - 1, digest, &macSize);
    check(result == 1 && macSize == 32 &&
        is_hex(digest, (size_t)macSize, "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"),
        "CryptoNative_HmacOneShot", "HMAC-SHA256, RFC 4231 test case 2: %d, %d bytes", result, macSize);

    check_x509(libSslTimeBits);
}
