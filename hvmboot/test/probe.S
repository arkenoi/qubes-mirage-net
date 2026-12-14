/* Test payload for hvmboot: a minimal "PVH" ELF64 whose 32-bit entry checks
   what the shim hands over, then enables interrupts with an empty IDT: any
   interrupt still unmasked (the BIOS's PIT tick on IRQ0, say) triple-faults
   and QEMU (-no-reboot) exits before "survived" is printed. With "unmask" on
   the command line the probe unmasks IRQ0 itself (negative control). */
    .section .note.Xen, "a", @note
    .balign 4
    .long 4, 4, 18              /* namesz, descsz, XEN_ELFNOTE_PHYS32_ENTRY */
    .asciz "Xen"
    .balign 4
    .long probe32

    .text
    .code32
    .globl probe32
probe32:
    cli
    movl $stack_top, %esp
    movl %eax, %edi
    movl %ebx, %esi
    movl $m_hello, %ecx
    call puts
    cmpl $0x2badb002, %edi
    jne 1f
    movl $m_magic, %ecx
    call puts
1:  testl $4, (%esi)
    jz 2f
    movl $m_cmd, %ecx
    call puts
    movl 16(%esi), %ecx
    call puts
    movl $m_nl, %ecx
    call puts
2:  inb $0x21, %al
    movb %al, %bl
    inb $0xa1, %al
    movb %al, %bh
    cmpw $0xffff, %bx
    jne 3f
    movl $m_pic, %ecx
    call puts
3:  /* I/O APIC entries 0..23 masked? */
    movl $0, %edx
4:  leal 0x10(,%edx,2), %eax
    movl %eax, 0xfec00000
    movl 0xfec00010, %eax
    testl $0x10000, %eax
    jz 5f
    incl %edx
    cmpl $24, %edx
    jne 4b
    movl $m_ioapic, %ecx
    call puts
5:  movl 16(%esi), %ecx          /* negative control */
    cmpl $0x616d6e75, (%ecx)       /* "unma" */
    jne 6f
    movb $0xfe, %al
    outb %al, $0x21
    movl $m_unmasked, %ecx
    call puts
6:  lidt idt0
    sti
    movl $400000000, %ecx
7:  decl %ecx
    jnz 7b
    cli
    movl $m_survived, %ecx
    call puts
8:  hlt
    jmp 8b

puts:
    pushl %eax
    pushl %edx
9:  movb (%ecx), %al
    testb %al, %al
    jz 10f
    movw $0x3f8, %dx
    outb %al, %dx
    incl %ecx
    jmp 9b
10: popl %edx
    popl %eax
    ret

    .data
    .balign 8
idt0:
    .word 0
    .long 0
m_hello:    .asciz "probe: entered\n"
m_magic:    .asciz "probe: multiboot magic ok\n"
m_cmd:      .asciz "probe: cmdline="
m_nl:       .asciz "\n"
m_pic:      .asciz "probe: PIC masked\n"
m_ioapic:   .asciz "probe: IOAPIC masked\n"
m_unmasked: .asciz "probe: IRQ0 unmasked (control)\n"
m_survived: .asciz "probe: survived sti\n"
    .bss
    .balign 16
    .skip 4096
stack_top:
