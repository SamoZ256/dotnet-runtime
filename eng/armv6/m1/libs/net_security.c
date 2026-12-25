#include "harness.h"

int32_t NetSecurityNative_EnsureGssInitialized(void);

void check_net_security(void)
{
    // Loads libgssapi_krb5.so.2 and resolves every GSSAPI function the shim calls.
    int32_t result = NetSecurityNative_EnsureGssInitialized();
    check(result == 0, "NetSecurityNative_EnsureGssInitialized", "%d", result);
}
