@ A Thumb function symbol for A32 code.
.syntax unified
.arm
.text
arm_code:
    bx lr
.global thumb_alias
.type thumb_alias, %function
.thumb_set thumb_alias, arm_code
