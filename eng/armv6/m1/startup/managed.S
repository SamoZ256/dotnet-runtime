// Stands in for the code and data ILC writes, so that the bootstrapper's main() can initialize
// the runtime, register the module and call __managed__Main without a managed build. The
// variants (scripts/startup-harness.sh):
//
//   (none)          __managed__Main returns 42.
//   THUMB_CLASSLIB  GetRuntimeException is a Thumb function, as linux-arm ILC defines methods.
//   FAULT_A32       __managed__Main reads address 0 in A32 code.
//   FAULT_THUMB     __managed__Main calls Thumb code in the managed code section that reads
//                   address 0.
//
// RhpThrowHwEx calls RhThrowHwEx for a hardware fault in managed code. Here it exits with
// 77 + the exception code, which is 0 (STATUS_NATIVEAOT_NULL_REFERENCE) for a NULL read.
// The other managed functions the runtime references are never called.
.syntax unified
.arm

.macro never_called name
    .global \name
    .type \name, %function
\name:
    udf #0
.endm

.section __managedcode, "ax", %progbits
.p2align 2
    .global __managed__Main
    .type __managed__Main, %function
__managed__Main:
#if defined(FAULT_A32) || defined(FAULT_THUMB)
    // As in a reverse P/Invoke prolog: exception dispatch needs an attached thread.
    push {r4, lr}
    sub sp, sp, #8      // ReversePInvokeFrame
    mov r0, sp
    bl RhpReversePInvoke
#endif
#if defined(FAULT_A32)
    mov r0, #0
    ldr r0, [r0]
#elif defined(FAULT_THUMB)
    blx fault_thumb
#endif
    mov r0, #42
    bx lr

    .global InitializeModules
    .type InitializeModules, %function
InitializeModules:
    bx lr

    .global RhThrowHwEx
    .type RhThrowHwEx, %function
RhThrowHwEx:
    add r0, r0, #77
    mov r7, #248        // exit_group
    svc #0

.thumb
    .thumb_func
    .type fault_thumb, %function
fault_thumb:
    movs r0, #0
    ldr r0, [r0]
    bx lr
#ifdef THUMB_CLASSLIB
    .global GetRuntimeException
    .thumb_func
    .type GetRuntimeException, %function
GetRuntimeException:
    bx lr
#endif
.p2align 2
.arm
#ifndef THUMB_CLASSLIB
never_called GetRuntimeException
#endif
never_called RuntimeFailFast
never_called AppendExceptionStackFrame
never_called ResolveDispatch
never_called GetSystemArrayEEType
never_called OnFirstChanceException
never_called OnUnhandledException
never_called ThreadEntryPoint
never_called ProcessFinalizers
never_called RhpCalculateStackTraceWorker
never_called RhpCidResolve
never_called RhpResolveInterfaceMethod
never_called RhRethrow
never_called RhThrowEx

.section __unbox, "ax", %progbits
.p2align 2
    udf #0

.section __modules, "aw", %progbits
.p2align 2
    .word 0

// RhConfig::Config with no entries.
.section .rodata
.p2align 2
    .global g_compilerEmbeddedSettingsBlob
g_compilerEmbeddedSettingsBlob:
    .word 0
    .global g_compilerEmbeddedKnobsBlob
g_compilerEmbeddedKnobsBlob:
    .word 0

.section .note.GNU-stack, "", %progbits
