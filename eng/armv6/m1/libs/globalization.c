#include <string.h>
#include <uchar.h>

#include "harness.h"

int32_t GlobalizationNative_LoadICU(void);
int32_t GlobalizationNative_GetICUVersion(void);
int32_t GlobalizationNative_GetSortHandle(const char* localeName, void** sortHandle);
void GlobalizationNative_CloseSortHandle(void* sortHandle);
int32_t GlobalizationNative_CompareString(void* sortHandle, const char16_t* str1, int32_t str1Length, const char16_t* str2, int32_t str2Length, int32_t options);
void GlobalizationNative_ChangeCase(const char16_t* src, int32_t srcLength, char16_t* dst, int32_t dstLength, int32_t toUpper);
void GlobalizationNative_ChangeCaseTurkish(const char16_t* src, int32_t srcLength, char16_t* dst, int32_t dstLength, int32_t toUpper);

// Returns 2 if the locale could not be opened.
static int32_t compare(const char* locale, const char16_t* left, const char16_t* right)
{
    void* sortHandle = NULL;
    if (GlobalizationNative_GetSortHandle(locale, &sortHandle) != 0)
    {
        return 2;
    }

    int32_t result = GlobalizationNative_CompareString(sortHandle, left, 1, right, 1, 0);
    GlobalizationNative_CloseSortHandle(sortHandle);
    return result;
}

void check_globalization(int expectedIcuMajor)
{
    int32_t loaded = GlobalizationNative_LoadICU();
    int32_t version = loaded ? GlobalizationNative_GetICUVersion() : 0;
    check(loaded == 1 && version >> 24 == expectedIcuMajor, "GlobalizationNative_LoadICU", "ICU %d.%d, expected %d",
        version >> 24, version >> 16 & 0xff, expectedIcuMajor);
    if (!loaded)
    {
        return;
    }

    // Swedish sorts a-umlaut after z, German next to a.
    int32_t swedish = compare("sv-SE", u"\u00e4", u"z");
    int32_t german = compare("de-DE", u"\u00e4", u"z");
    check(swedish == 1 && german == -1, "GlobalizationNative_CompareString", "a-umlaut vs z: sv-SE %d, de-DE %d", swedish, german);

    // i, dotless i, a-umlaut, Cyrillic zhe, Greek sigma
    static const char16_t source[] = u"i\u0131\u00e4\u0436\u03c3";
    static const char16_t upper[] = u"II\u00c4\u0416\u03a3";
    static const char16_t turkishUpper[] = u"\u0130I\u00c4\u0416\u03a3";
    const int32_t length = sizeof(source) / sizeof(source[0]) - 1;
    char16_t result[sizeof(source) / sizeof(source[0])] = { 0 };
    char16_t turkishResult[sizeof(source) / sizeof(source[0])] = { 0 };
    GlobalizationNative_ChangeCase(source, length, result, length, 1);
    GlobalizationNative_ChangeCaseTurkish(source, length, turkishResult, length, 1);
    check(memcmp(result, upper, sizeof(upper)) == 0 && memcmp(turkishResult, turkishUpper, sizeof(turkishUpper)) == 0,
        "GlobalizationNative_ChangeCase/ChangeCaseTurkish", "first letter U+%04X, tr-TR U+%04X",
        (unsigned)result[0], (unsigned)turkishResult[0]);
}
