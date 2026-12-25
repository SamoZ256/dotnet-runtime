/* Built with the runtime's -D_FILE_OFFSET_BITS=64 -D_TIME_BITS=64. */
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>

_Static_assert(sizeof(time_t) == 8, "time_t is not 64-bit");
_Static_assert(sizeof(off_t) == 8, "off_t is not 64-bit");

int main(int argc, char **argv)
{
    struct timespec now;
    struct stat st;
    struct tm tm;
    time_t later = (time_t)1 << 32;

    (void)argc;
    if (clock_gettime(CLOCK_REALTIME, &now) != 0 || stat(argv[0], &st) != 0 || gmtime_r(&later, &tm) == NULL)
        return 1;
    printf("time_t=%zu off_t=%zu year=%d\n", sizeof(time_t), sizeof(off_t), tm.tm_year + 1900);
    return now.tv_sec > 0 && st.st_size > 0 && tm.tm_year + 1900 == 2106 ? 0 : 1;
}
