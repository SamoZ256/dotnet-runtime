#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "harness.h"

_Static_assert(sizeof(time_t) == 8 && sizeof(off_t) == 8, "Build with _TIME_BITS=64 and _FILE_OFFSET_BITS=64");

typedef struct
{
    int32_t Flags;
    int32_t Mode;
    uint32_t Uid;
    uint32_t Gid;
    int64_t Size;
    int64_t ATime;
    int64_t ATimeNsec;
    int64_t MTime;
    int64_t MTimeNsec;
    int64_t CTime;
    int64_t CTimeNsec;
    int64_t BirthTime;
    int64_t BirthTimeNsec;
    int64_t Dev;
    int64_t RDev;
    int64_t Ino;
    uint32_t UserFlags;
    uint32_t HardLinkCount;
} FileStatus;

typedef struct
{
    int64_t Seconds;
    int64_t Nanoseconds;
} TimeSpec;

enum
{
    PAL_O_RDWR = 0x0002,
    PAL_O_CLOEXEC = 0x0010,
    PAL_O_CREAT = 0x0020,
    PAL_O_EXCL = 0x0040,
};

enum
{
    PAL_SEEK_SET = 0,
    PAL_SEEK_END = 2,
};

int32_t SystemNative_GetPid(void);
int64_t SystemNative_GetSystemTimeAsTicks(void);
int64_t SystemNative_GetTimestamp(void);
char* SystemNative_MkdTemp(char* pathTemplate);
intptr_t SystemNative_Open(const char* path, int32_t flags, int32_t mode);
int32_t SystemNative_Write(intptr_t fd, const void* buffer, int32_t bufferSize);
int64_t SystemNative_LSeek(intptr_t fd, int64_t offset, int32_t whence);
int32_t SystemNative_Read(intptr_t fd, void* buffer, int32_t bufferSize);
int32_t SystemNative_PRead(intptr_t fd, void* buffer, int32_t bufferSize, int64_t fileOffset);
int32_t SystemNative_FTruncate(intptr_t fd, int64_t length);
int32_t SystemNative_FStat(intptr_t fd, FileStatus* output);
int32_t SystemNative_UTimensat(const char* path, TimeSpec* times);
int32_t SystemNative_Close(intptr_t fd);
int32_t SystemNative_Unlink(const char* path);
int32_t SystemNative_RmDir(const char* path);

#define TicksPerSecond 10000000LL

// Past 4 GiB, so that the size and offsets need 64 bits.
#define LargeSize (5LL << 30)

// 2100-01-01T00:00:00Z
#define Time2100 4102444800LL

// The clock the export reads. glibc's time() reads CLOCK_REALTIME_COARSE, which lags behind it.
static int64_t realtime_ticks(void)
{
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    return (int64_t)now.tv_sec * TicksPerSecond + now.tv_nsec / 100;
}

static void check_clock(void)
{
    int64_t before = realtime_ticks();
    int64_t ticks = SystemNative_GetSystemTimeAsTicks();
    int64_t after = realtime_ticks();
    check(ticks >= before && ticks <= after, "SystemNative_GetSystemTimeAsTicks", "%lld ticks, CLOCK_REALTIME %lld to %lld",
        (long long)ticks, (long long)before, (long long)after);

    int64_t first = SystemNative_GetTimestamp();
    int64_t second = SystemNative_GetTimestamp();
    check(first > 0 && second >= first, "SystemNative_GetTimestamp", "%lld then %lld", (long long)first, (long long)second);
}

static bool same_status(const FileStatus* status, const struct stat* expected)
{
    return status->Mode == (int32_t)expected->st_mode && status->Uid == expected->st_uid &&
        status->Gid == expected->st_gid && status->Size == expected->st_size &&
        status->ATime == expected->st_atim.tv_sec && status->ATimeNsec == expected->st_atim.tv_nsec &&
        status->MTime == expected->st_mtim.tv_sec && status->MTimeNsec == expected->st_mtim.tv_nsec &&
        status->CTime == expected->st_ctim.tv_sec && status->CTimeNsec == expected->st_ctim.tv_nsec &&
        status->Dev == (int64_t)expected->st_dev && status->RDev == (int64_t)expected->st_rdev &&
        status->Ino == (int64_t)expected->st_ino && status->HardLinkCount == expected->st_nlink &&
        status->Flags == 0 && status->BirthTime == 0 && status->BirthTimeNsec == 0 && status->UserFlags == 0;
}

static void check_file(intptr_t fd, const char* path)
{
    uint8_t data[4096];
    uint8_t buffer[sizeof(data)];
    for (size_t i = 0; i < sizeof(data); i++)
    {
        data[i] = (uint8_t)(i * 31 + 7);
    }

    int32_t bytesWritten = SystemNative_Write(fd, data, sizeof(data));
    int64_t position = SystemNative_LSeek(fd, 0, PAL_SEEK_SET);
    int32_t bytesRead = SystemNative_Read(fd, buffer, sizeof(buffer));
    check(bytesWritten == sizeof(data) && position == 0 && bytesRead == sizeof(data) && memcmp(data, buffer, sizeof(data)) == 0,
        "SystemNative_Open/Write/LSeek/Read", "wrote %d, sought to %lld, read %d bytes", bytesWritten, (long long)position, bytesRead);

    FileStatus status;
    struct stat expected;
    int32_t result = SystemNative_FStat(fd, &status);
    check(result == 0 && fstat((int)fd, &expected) == 0 && same_status(&status, &expected) &&
        status.Mode == (S_IFREG | 0640) && status.Size == sizeof(data) && status.HardLinkCount == 1 &&
        status.Uid == geteuid(),
        "SystemNative_FStat", "mode %o, size %lld, inode %lld, links %u", (unsigned)status.Mode,
        (long long)status.Size, (long long)status.Ino, status.HardLinkCount);

    static const char tail[] = "tail";
    result = SystemNative_FTruncate(fd, LargeSize);
    int64_t end = SystemNative_LSeek(fd, 0, PAL_SEEK_END);
    bytesWritten = SystemNative_Write(fd, tail, sizeof(tail));
    bytesRead = SystemNative_PRead(fd, buffer, sizeof(tail), LargeSize);
    int32_t statResult = SystemNative_FStat(fd, &status);
    check(result == 0 && end == LargeSize && bytesWritten == sizeof(tail) && bytesRead == sizeof(tail) &&
        memcmp(buffer, tail, sizeof(tail)) == 0 && statResult == 0 && status.Size == LargeSize + (int64_t)sizeof(tail),
        "64-bit file size and offsets", "end at %lld, size %lld", (long long)end, (long long)status.Size);

    TimeSpec times[2] = { { Time2038, 0 }, { Time2100, 123456789 } };
    result = SystemNative_UTimensat(path, times);
    statResult = SystemNative_FStat(fd, &status);
    check(result == 0 && statResult == 0 && status.ATime == Time2038 && status.ATimeNsec == 0 &&
        status.MTime == Time2100 && status.MTimeNsec == 123456789,
        "SystemNative_UTimensat after 2038", "atime %lld.%09lld, mtime %lld.%09lld", (long long)status.ATime,
        (long long)status.ATimeNsec, (long long)status.MTime, (long long)status.MTimeNsec);
}

void check_system_native(const char* directory)
{
    check(SystemNative_GetPid() == getpid(), "SystemNative_GetPid", "%d", SystemNative_GetPid());
    check_clock();

    char root[PATH_MAX];
    char path[PATH_MAX];
    snprintf(root, sizeof(root), "%s/system-native.XXXXXX", directory);
    if (SystemNative_MkdTemp(root) == NULL)
    {
        check(false, "SystemNative_MkdTemp", "%s: %s", root, strerror(errno));
        return;
    }

    snprintf(path, sizeof(path), "%s/file", root);
    umask(022);
    intptr_t fd = SystemNative_Open(path, PAL_O_RDWR | PAL_O_CREAT | PAL_O_EXCL | PAL_O_CLOEXEC, 0640);
    if (fd < 0)
    {
        check(false, "SystemNative_Open", "%s: %s", path, strerror(errno));
        return;
    }

    check_file(fd, path);
    check(SystemNative_Close(fd) == 0 && SystemNative_Unlink(path) == 0 && SystemNative_RmDir(root) == 0,
        "SystemNative_Close/Unlink/RmDir", "%s", root);
}
