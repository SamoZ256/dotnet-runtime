// Runs methods compiled by the JIT on the argument vectors of a job file and prints the
// registers and memory they returned:
//
//   harness JOBFILE
//
// The job file, written by vectors.py, is a list of methods, each with its vectors:
//
//   M <id> <opt> <thumb> <code hex>
//   V <index> <fpscr> <r0> <r1> <r2> <r3> <d0> ... <d7> <stack words> <word>... <buffers> (<slot> <size> <init hex>|-)...
//   E
//
// Numbers are hex. A buffer slot is a core register (0-3) or 100 plus a stack word index;
// the buffer is filled with the corpus pattern, then with its initial bytes. Each method
// runs in a child process. Output, one line each:
//
//   R <id> <opt> <index> <r0> <r1> <d0> <buffer>...   results; a buffer of up to 16 bytes
//                                                    as hex, a larger one as the runs that
//                                                    differ from the pattern (off:hex,...)
//   A <id> <opt> <index> <message>                   state the method had to preserve
//   D <id> <opt> <vectors>                           the method ran all its vectors
//   X <id> <opt> <message>                           the method crashed or timed out
#define _GNU_SOURCE
#include <errno.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <ucontext.h>
#include <unistd.h>

#include "harness.h"

struct call *harness_current;

#define STACK_SIZE (256 * 1024)
// Bytes above the stack arguments, which belong to the caller.
#define GUARD 256
#define BUFFER_GUARD 64
#define MAX_BUFFERS 8
#define MAX_STACK_WORDS 64
#define PATTERN(i) ((uint8_t)(((i) * 0x9D) ^ ((i) >> 7) ^ 0xA5))
// FPSCR bits a method may change: NZCV, QC and the cumulative exception flags.
#define FPSCR_STATUS 0xF800009Fu
#define TIMEOUT_SECONDS 30

static uint8_t stack_area[STACK_SIZE] __attribute__((aligned(16)));

static const uint32_t callee_values[8] = {
    0x4A4A0404, 0x5B5B0505, 0x6C6C0606, 0x7D7D0707, 0x8E8E0808, 0x9F9F0909, 0xA0A00A0A, 0xB1B10B0B,
};
static const uint64_t d8_values[8] = {
    0x4008000000000808ull, 0xC010000000000909ull, 0x7FF8000000000A0Aull, 0x3FF0000000000B0Bull,
    0x8000000000000C0Cull, 0x0000000000000D0Dull, 0x40C3880000000E0Eull, 0xFFF0000000000F0Full,
};

static const char *method_id, *method_opt;
static uintptr_t code_start;
static unsigned current_vector;

static void out(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void out(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    vprintf(format, args);
    va_end(args);
    fflush(stdout);
}

static void on_signal(int sig, siginfo_t *info, void *context)
{
    char text[200];
    ucontext_t *uc = context;
    uintptr_t pc = uc->uc_mcontext.arm_pc;
    int n = snprintf(text, sizeof(text), "X %s %s vector %u: signal %d (%s) at pc %s0x%lx, fault address 0x%lx\n",
                     method_id, method_opt, current_vector, sig, strsignal(sig), pc >= code_start ? "code+" : "",
                     (unsigned long)(pc >= code_start ? pc - code_start : pc), (unsigned long)(uintptr_t)info->si_addr);
    ssize_t written = write(STDOUT_FILENO, text, (size_t)n);
    (void)written;
    _exit(3);
}

static uint8_t *hex_bytes(const char *hex, size_t *length)
{
    size_t n = strlen(hex) / 2;
    uint8_t *bytes = malloc(n ? n : 1);
    for (size_t i = 0; i < n; i++) {
        unsigned value;
        sscanf(hex + 2 * i, "%2x", &value);
        bytes[i] = (uint8_t)value;
    }
    *length = n;
    return bytes;
}

static void print_hex(const uint8_t *bytes, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        printf("%02X", bytes[i]);
    }
}

struct buffer {
    unsigned slot;
    size_t size;
    uint8_t *memory;   // BUFFER_GUARD bytes, the buffer, BUFFER_GUARD bytes
};

static uint64_t next_value(char **cursor)
{
    char *token = strtok_r(NULL, " \n", cursor);
    if (token == NULL) {
        fprintf(stderr, "malformed vector\n");
        exit(2);
    }
    return strtoull(token, NULL, 16);
}

static uint32_t next_word(char **cursor)
{
    return (uint32_t)next_value(cursor);
}

static void run_vector(char *line, uintptr_t fn)
{
    char *cursor;
    strtok_r(line, " \n", &cursor);
    struct call c = {0};
    struct buffer buffers[MAX_BUFFERS];
    uint32_t stack_words[MAX_STACK_WORDS];
    current_vector = next_word(&cursor);
    c.fn = (uint32_t)fn;
    c.fpscr_in = next_word(&cursor);
    for (int i = 0; i < 4; i++) {
        c.r[i] = next_word(&cursor);
    }
    for (int i = 0; i < 8; i++) {
        c.d[i] = next_value(&cursor);
    }
    unsigned stack_count = next_word(&cursor);
    if (stack_count > MAX_STACK_WORDS) {
        fprintf(stderr, "too many stack words\n");
        exit(2);
    }
    for (unsigned i = 0; i < stack_count; i++) {
        stack_words[i] = next_word(&cursor);
    }
    unsigned buffer_count = next_word(&cursor);
    if (buffer_count > MAX_BUFFERS) {
        fprintf(stderr, "too many buffers\n");
        exit(2);
    }
    for (unsigned b = 0; b < buffer_count; b++) {
        struct buffer *buf = &buffers[b];
        buf->slot = next_word(&cursor);
        buf->size = next_word(&cursor);
        char *init = strtok_r(NULL, " \n", &cursor);
        buf->memory = malloc(buf->size + 2 * BUFFER_GUARD);
        memset(buf->memory, 0xA5, buf->size + 2 * BUFFER_GUARD);
        uint8_t *data = buf->memory + BUFFER_GUARD;
        for (size_t i = 0; i < buf->size; i++) {
            data[i] = PATTERN(i);
        }
        if (init != NULL && strcmp(init, "-") != 0) {
            size_t n;
            uint8_t *bytes = hex_bytes(init, &n);
            memcpy(data, bytes, n < buf->size ? n : buf->size);
            free(bytes);
        }
        uint32_t address = (uint32_t)(uintptr_t)data;
        if (buf->slot < 4) {
            c.r[buf->slot] = address;
        } else if (buf->slot >= 100 && buf->slot - 100 < stack_count) {
            stack_words[buf->slot - 100] = address;
        }
    }

    uint8_t *args = stack_area + STACK_SIZE - GUARD - ((stack_count * 4 + 7) & ~7u);
    memset(stack_area, 0xCD, STACK_SIZE);
    memcpy(args, stack_words, stack_count * 4);
    c.sp = (uint32_t)(uintptr_t)args;
    memcpy(c.callee_in, callee_values, sizeof(callee_values));
    memcpy(c.d8_in, d8_values, sizeof(d8_values));
    harness_current = &c;
    harness_invoke(&c);
    harness_current = NULL;

    for (int i = 0; i < 8; i++) {
        if (c.callee_out[i] != c.callee_in[i]) {
            out("A %s %s %u r%d changed from 0x%08x to 0x%08x\n", method_id, method_opt, current_vector, i + 4,
                c.callee_in[i], c.callee_out[i]);
        }
        if (c.d8_out[i] != c.d8_in[i]) {
            out("A %s %s %u d%d changed from 0x%016llx to 0x%016llx\n", method_id, method_opt, current_vector, i + 8,
                (unsigned long long)c.d8_in[i], (unsigned long long)c.d8_out[i]);
        }
    }
    if ((c.fpscr_out & ~FPSCR_STATUS) != (c.fpscr_in & ~FPSCR_STATUS)) {
        out("A %s %s %u FPSCR changed from 0x%08x to 0x%08x\n", method_id, method_opt, current_vector, c.fpscr_in,
            c.fpscr_out);
    }
    if (c.sp_after != c.sp) {
        out("A %s %s %u sp is 0x%08x after the call, 0x%08x before\n", method_id, method_opt, current_vector,
            c.sp_after, c.sp);
    }
    uint8_t *caller = args + ((stack_count * 4 + 7) & ~7u);
    for (unsigned i = 0; i < GUARD; i++) {
        if (caller[i] != 0xCD) {
            out("A %s %s %u the caller's stack changed at sp+0x%x\n", method_id, method_opt, current_vector,
                (unsigned)(caller + i - args));
            break;
        }
    }
    for (unsigned i = 0; i < stack_count; i++) {
        if (((uint32_t *)args)[i] != stack_words[i]) {
            out("A %s %s %u stack argument word %u changed\n", method_id, method_opt, current_vector, i);
        }
    }

    for (unsigned b = 0; b < buffer_count; b++) {
        struct buffer *buf = &buffers[b];
        for (unsigned i = 0; i < BUFFER_GUARD; i++) {
            if (buf->memory[i] != 0xA5 || buf->memory[BUFFER_GUARD + buf->size + i] != 0xA5) {
                out("A %s %s %u a write outside buffer %u\n", method_id, method_opt, current_vector, b);
                break;
            }
        }
    }

    printf("R %s %s %u %08X %08X %016llX", method_id, method_opt, current_vector, c.result[0], c.result[1],
           (unsigned long long)c.d0_out);
    for (unsigned b = 0; b < buffer_count; b++) {
        struct buffer *buf = &buffers[b];
        uint8_t *data = buf->memory + BUFFER_GUARD;
        putchar(' ');
        if (buf->size <= 16) {
            print_hex(data, buf->size);
        } else {
            int runs = 0;
            for (size_t i = 0; i < buf->size;) {
                if (data[i] == PATTERN(i)) {
                    i++;
                    continue;
                }
                size_t start = i;
                while (i < buf->size && data[i] != PATTERN(i)) {
                    i++;
                }
                printf("%s%zu:", runs++ ? "," : "", start);
                print_hex(data + start, i - start);
            }
            if (runs == 0) {
                putchar('-');
            }
        }
        free(buf->memory);
    }
    out("\n");
}

static void run_method(char *code_hex, unsigned thumb, char **vectors, unsigned count)
{
    struct sigaction action = {0};
    action.sa_sigaction = on_signal;
    action.sa_flags = SA_SIGINFO;
    sigemptyset(&action.sa_mask);
    int signals[] = {SIGSEGV, SIGILL, SIGBUS, SIGFPE, SIGTRAP, SIGALRM};
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        sigaction(signals[i], &action, NULL);
    }
    alarm(TIMEOUT_SECONDS);

    size_t size;
    uint8_t *code = hex_bytes(code_hex, &size);
    size_t mapped = (size + 0xFFF) & ~(size_t)0xFFF;
    uint8_t *text = mmap(NULL, mapped, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (text == MAP_FAILED) {
        out("X %s %s mmap: %s\n", method_id, method_opt, strerror(errno));
        _exit(2);
    }
    memcpy(text, code, size);
    if (mprotect(text, mapped, PROT_READ | PROT_EXEC) != 0) {
        out("X %s %s mprotect: %s\n", method_id, method_opt, strerror(errno));
        _exit(2);
    }
    __builtin___clear_cache((char *)text, (char *)text + size);
    code_start = (uintptr_t)text;
    for (unsigned i = 0; i < count; i++) {
        run_vector(vectors[i], (uintptr_t)text | thumb);
    }
    out("D %s %s %u\n", method_id, method_opt, count);
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "Usage: harness JOBFILE\n");
        return 2;
    }
    FILE *jobs = fopen(argv[1], "r");
    if (jobs == NULL) {
        perror(argv[1]);
        return 2;
    }
    char *line = NULL;
    size_t capacity = 0;
    char *header = NULL;
    char **vectors = NULL;
    unsigned count = 0, allocated = 0;
    while (getline(&line, &capacity, jobs) > 0) {
        if (line[0] == 'M') {
            free(header);
            header = strdup(line);
            count = 0;
        } else if (line[0] == 'V') {
            if (count == allocated) {
                allocated = allocated ? 2 * allocated : 64;
                vectors = realloc(vectors, allocated * sizeof(char *));
            }
            vectors[count++] = strdup(line);
        } else if (line[0] == 'E' && header != NULL) {
            char *cursor;
            strtok_r(header, " \n", &cursor);
            method_id = strtok_r(NULL, " \n", &cursor);
            method_opt = strtok_r(NULL, " \n", &cursor);
            unsigned thumb = (unsigned)strtoul(strtok_r(NULL, " \n", &cursor), NULL, 16);
            char *code_hex = strtok_r(NULL, " \n", &cursor);
            fflush(stdout);
            pid_t pid = fork();
            if (pid == 0) {
                run_method(code_hex, thumb, vectors, count);
                _exit(0);
            }
            int status = 0;
            waitpid(pid, &status, 0);
            if (WIFSIGNALED(status)) {
                out("X %s %s killed by signal %d\n", method_id, method_opt, WTERMSIG(status));
            } else if (WEXITSTATUS(status) == 2) {
                out("X %s %s the harness failed\n", method_id, method_opt);
            }
            for (unsigned i = 0; i < count; i++) {
                free(vectors[i]);
            }
            count = 0;
            free(header);
            header = NULL;
        }
    }
    free(line);
    free(vectors);
    fclose(jobs);
    return 0;
}
