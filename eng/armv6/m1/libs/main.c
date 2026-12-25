#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

#include "harness.h"

static int s_passed;
static int s_failed;

void check(bool passed, const char* name, const char* format, ...)
{
    va_list args;
    va_start(args, format);
    printf("%s %s: ", passed ? "PASS" : "FAIL", name);
    vprintf(format, args);
    printf("\n");
    va_end(args);

    if (passed)
    {
        s_passed++;
    }
    else
    {
        s_failed++;
    }
}

int main(int argc, char** argv)
{
    if (argc != 4)
    {
        fprintf(stderr, "Usage: %s DIRECTORY ICU_MAJOR LIBSSL_TIME_BITS\n", argv[0]);
        return 2;
    }

    setvbuf(stdout, NULL, _IOLBF, 0);

    check_system_native(argv[1]);
    check_compression();
    check_globalization(atoi(argv[2]));
    check_crypto(atoi(argv[3]));
    check_net_security();

    printf("%d passed, %d failed\n", s_passed, s_failed);
    return s_failed == 0 ? 0 : 1;
}
