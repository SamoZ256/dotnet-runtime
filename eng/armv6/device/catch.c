// catch [-t SECONDS] [-o REPORT] PROGRAM [ARGS...]
//
// Runs PROGRAM as a child, traced with ptrace where the kernel allows it, and exits with its exit
// status, 128 + the signal that killed it, or 124 if it ran longer than SECONDS and was killed. For
// each SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP and SIGABRT that a thread of the child receives, it
// writes the fault address and the pc, lr and sp, each as an address in the file mapped there,
// relative to the start of that file's first mapping: for a PIE executable that is the address in
// its ELF file, which llvm-symbolizer resolves. The signal is then delivered to the child unchanged,
// so that its own handlers run as they would untraced. Each record goes to stderr and to REPORT as
// soon as it is made, so that a process that crashes, hangs or is interrupted is still located.
// A traced child cannot be stopped: catch resumes it from a group-stop.
#define _GNU_SOURCE
#include <elf.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ptrace.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

enum { MaxRecords = 16, MaxThreads = 256 };

static FILE* s_report;
static int s_recordCount;
static volatile pid_t s_child;
static volatile sig_atomic_t s_timedOut;
static pid_t s_threads[MaxThreads];

static void OnAlarm(int signal)
{
    (void)signal;
    s_timedOut = 1;
    if (s_child > 0)
        kill(s_child, SIGKILL);
}

static void Write(const char* line)
{
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    if (s_report != NULL)
    {
        fprintf(s_report, "%s\n", line);
        fflush(s_report);
    }
}

// Describes ADDRESS as FILE+OFFSET from the mappings of thread TID.
static void Place(pid_t tid, uintptr_t address, char* text, size_t size)
{
    char path[64], line[512], file[400], firstFile[400] = "";
    uintptr_t firstStart = 0;
    snprintf(path, sizeof(path), "/proc/%d/maps", (int)tid);
    snprintf(text, size, "%#lx", (unsigned long)address);
    FILE* maps = fopen(path, "r");
    if (maps == NULL)
        return;
    while (fgets(line, sizeof(line), maps) != NULL)
    {
        unsigned long start, end, offset;
        file[0] = '\0';
        if (sscanf(line, "%lx-%lx %*s %lx %*s %*s %399[^\n]", &start, &end, &offset, file) < 3)
            continue;
        if (strcmp(file, firstFile) != 0 && offset == 0)
        {
            strcpy(firstFile, file);
            firstStart = start;
        }
        if (address < start || address >= end)
            continue;
        if (file[0] == '\0')
            snprintf(text, size, "%#lx (anonymous)", (unsigned long)address);
        else if (file[0] == '[')
            snprintf(text, size, "%#lx %s", (unsigned long)address, file);
        else if (strcmp(file, firstFile) == 0)
            snprintf(text, size, "%s+%#lx", file, (unsigned long)(address - firstStart));
        else
            snprintf(text, size, "%s, file offset %#lx", file, (unsigned long)(address - start + offset));
        break;
    }
    fclose(maps);
}

static void Record(pid_t tid, int signal, const siginfo_t* info)
{
    if (s_recordCount++ == MaxRecords)
        Write("catch: no more records");
    if (s_recordCount > MaxRecords)
        return;
    unsigned long regs[64] = { 0 };
    struct iovec vector = { regs, sizeof(regs) };
    uintptr_t pc = 0, lr = 0, sp = 0;
    if (ptrace(PTRACE_GETREGSET, tid, (void*)NT_PRSTATUS, &vector) == 0)
    {
#if defined(__arm__)
        pc = regs[15], lr = regs[14], sp = regs[13];
#elif defined(__aarch64__)
        pc = regs[32], lr = regs[30], sp = regs[31];
#elif defined(__x86_64__)
        pc = regs[16], sp = regs[19];
#endif
    }
    char pcText[400], lrText[400], faultText[400], line[1536];
    Place(tid, pc, pcText, sizeof(pcText));
    Place(tid, lr, lrText, sizeof(lrText));
    Place(tid, (uintptr_t)info->si_addr, faultText, sizeof(faultText));
    snprintf(line, sizeof(line), "catch: thread %d: %s (code %d) at %s; pc %s; lr %s; sp %#lx", (int)tid,
        strsignal(signal), info->si_code, faultText, pcText, lrText, (unsigned long)sp);
    Write(line);
}

// Returns whether this is the first stop of thread TID, and from then on knows it. A thread that
// PTRACE_O_TRACECLONE attaches first stops with a SIGSTOP of its own, which may be reported before
// the clone event of the thread that created it.
static int FirstStop(pid_t tid)
{
    int free = -1;
    for (int i = 0; i < MaxThreads; i++)
    {
        if (s_threads[i] == tid)
            return 0;
        if (s_threads[i] == 0 && free < 0)
            free = i;
    }
    if (free >= 0)
        s_threads[free] = tid;
    return 1;
}

static void Forget(pid_t tid)
{
    for (int i = 0; i < MaxThreads; i++)
    {
        if (s_threads[i] == tid)
            s_threads[i] = 0;
    }
}

static int Usage(void)
{
    fprintf(stderr, "Usage: catch [-t SECONDS] [-o REPORT] PROGRAM [ARGS...]\n");
    return 2;
}

int main(int argc, char** argv)
{
    unsigned seconds = 0;
    const char* reportPath = NULL;
    int arg = 1;
    for (; arg + 1 < argc && argv[arg][0] == '-'; arg += 2)
    {
        if (strcmp(argv[arg], "-t") == 0)
            seconds = (unsigned)strtoul(argv[arg + 1], NULL, 10);
        else if (strcmp(argv[arg], "-o") == 0)
            reportPath = argv[arg + 1];
        else
            return Usage();
    }
    if (arg >= argc)
        return Usage();
    if (reportPath != NULL && (s_report = fopen(reportPath, "w")) == NULL)
    {
        fprintf(stderr, "catch: %s: %s\n", reportPath, strerror(errno));
        return 125;
    }

    int channel[2];
    if (pipe(channel) != 0)
        return 125;
    pid_t child = fork();
    if (child < 0)
        return 125;
    if (child == 0)
    {
        char traced = ptrace(PTRACE_TRACEME, 0, NULL, NULL) == 0;
        close(channel[0]);
        if (write(channel[1], &traced, 1) != 1)
            _exit(125);
        close(channel[1]);
        execvp(argv[arg], argv + arg);
        fprintf(stderr, "catch: %s: %s\n", argv[arg], strerror(errno));
        _exit(errno == ENOENT ? 127 : 126);
    }
    s_child = child;
    close(channel[1]);
    char traced = 0;
    if (read(channel[0], &traced, 1) != 1)
        traced = 0;
    close(channel[0]);

    struct sigaction alarmAction;
    memset(&alarmAction, 0, sizeof(alarmAction));
    alarmAction.sa_handler = OnAlarm;
    sigaction(SIGALRM, &alarmAction, NULL);
    if (seconds > 0)
        alarm(seconds);

    int result = 125;
    for (;;)
    {
        int status;
        pid_t tid = waitpid(-1, &status, __WALL);
        if (tid < 0)
        {
            if (errno == EINTR)
                continue;
            break;
        }
        if (WIFEXITED(status) || WIFSIGNALED(status))
        {
            Forget(tid);
            if (tid != child)
                continue;
            result = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
            break;
        }
        if (!WIFSTOPPED(status))
            continue;
        int signal = WSTOPSIG(status), event = status >> 16, deliver = 0, first = FirstStop(tid);
        siginfo_t info;
        if (signal == SIGTRAP && tid == child && event == 0 && traced == 1)
        {
            // The stop after execve: from here on, trace the threads the child creates as well.
            ptrace(PTRACE_SETOPTIONS, child, NULL, (void*)(long)(PTRACE_O_EXITKILL | PTRACE_O_TRACECLONE));
            traced = 2;
        }
        else if (event != 0 || (signal == SIGSTOP && first && tid != child))
        {
            // A clone event, or the SIGSTOP with which a new thread starts.
        }
        else if (ptrace(PTRACE_GETSIGINFO, tid, NULL, &info) != 0)
        {
            // A group-stop rather than a signal: the thread goes on.
        }
        else
        {
            if (signal == SIGSEGV || signal == SIGBUS || signal == SIGILL || signal == SIGFPE || signal == SIGTRAP ||
                signal == SIGABRT)
                Record(tid, signal, &info);
            deliver = signal;
        }
        ptrace(PTRACE_CONT, tid, NULL, (void*)(long)deliver);
    }
    alarm(0);
    if (s_timedOut)
        result = 124;

    char line[256];
    if (s_timedOut)
    {
        snprintf(line, sizeof(line), "catch: killed after %u seconds", seconds);
        Write(line);
    }
    if (s_report != NULL)
    {
        fprintf(s_report, "catch: %s, %s\n", traced ? "traced" : "not traced (ptrace refused)",
            s_timedOut ? "killed after the time limit" : result > 128 ? strsignal(result - 128) : "exited");
        fprintf(s_report, "catch: exit status %d\n", result);
        fclose(s_report);
    }
    return result;
}
