// Prints what the runtime's prolog and epilog recognizer (A32PrologEpilog.h) says about every
// instruction of the methods of an executable, for check.py. The input has a line 'ADDRESS SIZE' in hex
// per method, relative to the code, which is the second argument; the output has a line per method with a
// letter per instruction: p in a prolog, e in an epilog, b in both, . in neither.
#include <cstdio>
#include <vector>

#include "A32PrologEpilog.h"

int main(int argc, char** argv)
{
    if (argc != 3)
        return 2;
    FILE* methods = fopen(argv[1], "r");
    FILE* code = fopen(argv[2], "rb");
    if (methods == nullptr || code == nullptr)
        return 2;
    std::vector<uint32_t> words;
    uint32_t word;
    while (fread(&word, sizeof(word), 1, code) == 1)
        words.push_back(word);
    unsigned address, size;
    while (fscanf(methods, "%x %x", &address, &size) == 2)
    {
        const uint32_t* start = &words[address / 4];
        for (const uint32_t* instr = start; instr < start + size / 4; instr++)
        {
            bool prolog = IsInA32Prolog(start, instr);
            bool epilog = IsInA32Epilog(start, instr);
            putchar(prolog && epilog ? 'b' : prolog ? 'p' : epilog ? 'e' : '.');
        }
        putchar('\n');
    }
    return 0;
}
