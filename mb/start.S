/* start.S -- minimal MicroBlaze crt0: stack in the top of the 32 KB LMB */
    .text
    .globl _start
_start:
    addi r1, r0, 0x7FF0      /* stack top */
    brai main
