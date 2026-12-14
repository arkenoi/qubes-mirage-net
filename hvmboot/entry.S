/* hvmboot, 32-bit part entry (loaded and entered at 0x10000, flat protected
   mode, paging off, interrupts off). QEMU copies only file bytes, so clear
   .bss before calling C. */
    .code32
    .section .text.entry, "ax"
    .globl _start
_start:
    movl $0x10, %eax
    movl %eax, %ds
    movl %eax, %es
    movl %eax, %ss
    movl %eax, %fs
    movl %eax, %gs
    movl $__bss_start, %edi
    movl $__bss_end, %ecx
    subl %edi, %ecx
    xorl %eax, %eax
    cld
    rep stosb
    movl $stack_top, %esp
    pushl $0x90000              /* boot_params: the real-mode part */
    call shim_main
1:  cli
    hlt
    jmp 1b

    .section .bss
    .balign 16
stack:
    .skip 16384
stack_top:
