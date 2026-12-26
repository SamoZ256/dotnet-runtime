#ifndef HARNESS_H
#define HARNESS_H

// Layout of struct call, shared with shim.S.
#define CALL_FN         0
#define CALL_R0         4
#define CALL_SP         20
#define CALL_D0         24
#define CALL_FPSCR_IN   88
#define CALL_CALLEE_IN  92
#define CALL_D8_IN      128
#define CALL_RESULT     192
#define CALL_D0_OUT     200
#define CALL_CALLEE_OUT 208
#define CALL_D8_OUT     240
#define CALL_FPSCR_OUT  304
#define CALL_SP_AFTER   308
#define CALL_SAVED_SP   312

#ifndef __ASSEMBLER__

#include <stddef.h>
#include <stdint.h>

// One call of a method through harness_invoke, which loads the argument registers of the
// AAPCS-VFP convention (r0-r3, d0-d7), distinct values in r4-r11 and d8-d15, and FPSCR,
// runs the method on a stack that holds its stack arguments at sp, and records the result
// registers and the state the method had to preserve.
struct call {
    uint32_t fn;
    uint32_t r[4];
    uint32_t sp;
    uint64_t d[8];
    uint32_t fpscr_in;
    uint32_t callee_in[8];   // r4-r11
    uint32_t pad;
    uint64_t d8_in[8];       // d8-d15
    uint32_t result[2];      // r0 and r1
    uint64_t d0_out;
    uint32_t callee_out[8];
    uint64_t d8_out[8];
    uint32_t fpscr_out;
    uint32_t sp_after;
    uint32_t saved_sp;
};

_Static_assert(offsetof(struct call, fn) == CALL_FN, "struct call");
_Static_assert(offsetof(struct call, r) == CALL_R0, "struct call");
_Static_assert(offsetof(struct call, sp) == CALL_SP, "struct call");
_Static_assert(offsetof(struct call, d) == CALL_D0, "struct call");
_Static_assert(offsetof(struct call, fpscr_in) == CALL_FPSCR_IN, "struct call");
_Static_assert(offsetof(struct call, callee_in) == CALL_CALLEE_IN, "struct call");
_Static_assert(offsetof(struct call, d8_in) == CALL_D8_IN, "struct call");
_Static_assert(offsetof(struct call, result) == CALL_RESULT, "struct call");
_Static_assert(offsetof(struct call, d0_out) == CALL_D0_OUT, "struct call");
_Static_assert(offsetof(struct call, callee_out) == CALL_CALLEE_OUT, "struct call");
_Static_assert(offsetof(struct call, d8_out) == CALL_D8_OUT, "struct call");
_Static_assert(offsetof(struct call, fpscr_out) == CALL_FPSCR_OUT, "struct call");
_Static_assert(offsetof(struct call, sp_after) == CALL_SP_AFTER, "struct call");
_Static_assert(offsetof(struct call, saved_sp) == CALL_SAVED_SP, "struct call");

void harness_invoke(struct call *c);

// The call in progress, for the shim to find after the method returns: every register the
// method may change is an argument or a register under test.
extern struct call *harness_current __attribute__((visibility("hidden")));

#endif // __ASSEMBLER__
#endif // HARNESS_H
