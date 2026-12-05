.syntax unified
.arm
.global _start
_start:
    ldr r7, =322          @ openat
    ldr r0, =-100         @ AT_FDCWD
    adr r1, path
    mov r2, #0
    mov r3, #0
    svc #0
    mov r6, r0            @ guest fd
    ldr r7, =3            @ read
    mov r0, r6
    adr r1, buffer
    mov r2, #8
    svc #0
    ldr r7, =4            @ write
    mov r0, #1
    adr r1, buffer
    mov r2, #8
    svc #0
    ldr r7, =1            @ exit
    mov r0, #0
    svc #0
path:
    .asciz "/data/hello.txt"
.bss
.align 2
buffer:
    .space 8
