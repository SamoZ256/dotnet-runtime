// Runs the cases named on the command line against the fixtures linked into the executable,
// which exports their symbols (--export-dynamic), and prints a PASS or FAIL line for each.
// The exit status is the number of failed cases.
//
//   call FUNCTION ARGUMENT RESULT  FUNCTION(ARGUMENT) returns RESULT (hex)
//   address FUNCTION SYMBOL        FUNCTION() returns the address of SYMBOL, which the
//                                  dynamic loader computes from the symbol table
//   probe FUNCTION RETURN          FUNCTION() enters far_probe with rN = 0xa0 + N, and at
//                                  far_probe r0-r11, sp and lr (RETURN) must be as it set
//                                  them; r12 is reported
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Written by far_probe: r0-r12 and lr at its entry, sp at its entry, and the caller's sp
// after the return.
struct probe_record {
    uint32_t registers[13];
    uint32_t lr;
    uint32_t entry_sp;
    uint32_t caller_sp;
};

static int failures;

static void *lookup(const char *name)
{
    void *address = dlsym(RTLD_DEFAULT, name);
    if (address == NULL) {
        fprintf(stderr, "no symbol %s\n", name);
        exit(125);
    }
    return address;
}

// The address as in the executable's symbol table, relative to its load address.
static unsigned long link_address(uintptr_t address)
{
    Dl_info info;
    return dladdr((void *)address, &info) ? (unsigned long)(address - (uintptr_t)info.dli_fbase) : 0;
}

static void report(int ok, const char *text)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", text);
    failures += !ok;
}

static void run_call(const char *name, const char *argument, const char *result)
{
    uint32_t (*function)(uint32_t) = (uint32_t(*)(uint32_t))lookup(name);
    uint32_t expected = (uint32_t)strtoul(result, NULL, 16);
    uint32_t value = function((uint32_t)strtoul(argument, NULL, 16));
    char text[200];
    snprintf(text, sizeof(text), "call %s(%s) = %#x, expected %#x", name, argument, value, expected);
    report(value == expected, text);
}

static void run_address(const char *name, const char *symbol)
{
    uintptr_t (*function)(void) = (uintptr_t(*)(void))lookup(name);
    uintptr_t expected = (uintptr_t)lookup(symbol);
    uintptr_t value = function();
    char text[300];
    snprintf(text, sizeof(text), "address %s() = %s at %#lx, expected %#lx; %+ld bytes from %s", name, symbol,
             link_address(value), link_address(expected), (long)(expected - (uintptr_t)function), name);
    report(value == expected, text);
}

static void run_probe(const char *name, const char *return_label)
{
    void (*function)(void) = (void (*)(void))lookup(name);
    struct probe_record *record = lookup("probe_record");
    uintptr_t probe = (uintptr_t)lookup("far_probe");
    uintptr_t expected_lr = (uintptr_t)lookup(return_label);
    char text[400], r12[64];
    int intact = 1;
    memset(record, 0, sizeof(*record));
    function();
    for (uint32_t i = 0; i < 12; i++) {
        intact &= record->registers[i] == 0xa0 + i;
    }
    if (record->registers[12] == 0xac) {
        snprintf(r12, sizeof(r12), "unchanged");
    } else if (record->registers[12] == probe) {
        snprintf(r12, sizeof(r12), "the address of far_probe");
    } else {
        snprintf(r12, sizeof(r12), "%#x", record->registers[12]);
    }
    int sp = record->entry_sp == record->caller_sp, lr = record->lr == expected_lr;
    snprintf(text, sizeof(text), "probe %s: r0-r11 %s, sp %s, lr %s; r12 %s; far_probe is %+ld bytes from %s", name,
             intact ? "intact" : "changed", sp ? "intact" : "changed", lr ? "intact" : "changed", r12,
             (long)(probe - (uintptr_t)function), name);
    report(intact && sp && lr, text);
}

int main(int argc, char **argv)
{
    for (int i = 1; i < argc;) {
        if (strcmp(argv[i], "call") == 0 && i + 3 < argc) {
            run_call(argv[i + 1], argv[i + 2], argv[i + 3]);
            i += 4;
        } else if (strcmp(argv[i], "address") == 0 && i + 2 < argc) {
            run_address(argv[i + 1], argv[i + 2]);
            i += 3;
        } else if (strcmp(argv[i], "probe") == 0 && i + 2 < argc) {
            run_probe(argv[i + 1], argv[i + 2]);
            i += 3;
        } else {
            fprintf(stderr, "bad case at argument %d: %s\n", i, argv[i]);
            return 125;
        }
    }
    return failures;
}
