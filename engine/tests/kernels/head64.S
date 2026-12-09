/* arm64 Image header: a branch at offset 0 and the "ARM\x64" magic at 0x38. */
    .section .text.head,"ax"
    .globl _head
_head:
    b _start
    .space 0x34
    .ascii "ARM\144"
    .space 4
