// The exports used by each check are declared with the signatures of the managed
// LibraryImport declarations rather than taken from the native headers, so that the
// harness calls the libraries through the same ABI as NativeAOT-compiled code.

#pragma once

#include <stdbool.h>
#include <stdint.h>

// 2038-01-19T03:14:08Z, the first second a 32-bit time_t cannot represent.
#define Time2038 2147483648LL

void check(bool passed, const char* name, const char* format, ...) __attribute__((format(printf, 3, 4)));

void check_system_native(const char* directory);
void check_compression(void);
void check_globalization(int expectedIcuMajor);
void check_crypto(int libSslTimeBits);
void check_net_security(void);
