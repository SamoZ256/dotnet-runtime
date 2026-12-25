@ Thumb code under a label that is not a function symbol.
.syntax unified
.thumb
.text
.global thumb_label
thumb_label:
    movs r0, #1
    bx lr
