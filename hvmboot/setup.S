/*
 * hvmboot, real-mode part: a Linux boot protocol 2.03 header so that QEMU's
 * direct kernel boot (-kernel/-initrd/-append, which is how Qubes' stubdomain
 * starts an HVM qube with a dom0-provided kernel) loads us as a "zImage":
 * this 1 KB setup part at 0x90000, the 32-bit part (entry.S, shim.c) at
 * 0x10000, the initrd (the solo5-xen unikernel ELF) near the top of low RAM.
 * QEMU's linuxboot option ROM enters here in real mode at CS=0x9020, IP=0.
 *
 * We enable A20, mask both 8259 PICs (the BIOS left the PIT unmasked on
 * vector 8, which solo5 would take as a double fault once it enables
 * interrupts), switch to flat 32-bit protected mode and jump to 0x10000.
 */
    .code16
    .text
    .globl _setup
_setup:
    .org 0x1f1
setup_sects:    .byte 1         /* setup = sectors 1..1 (file bytes 0x200-0x3ff) */
root_flags:     .word 0
syssize:        .long 0
ram_size:       .word 0
vid_mode:       .word 0xffff
root_dev:       .word 0
boot_flag:      .word 0xaa55

    /* 0x200: entry; a 2-byte short jump over the header */
    .byte 0xeb
    .byte start - 1f
1:
    .ascii "HdrS"               /* 0x202 */
    .word 0x0203                /* 0x206 protocol 2.03: cmd_line_ptr, initrd_addr_max */
    .long 0                     /* 0x208 realmode_swtch */
    .word 0x1000                /* 0x20c start_sys_seg */
    .word 0                     /* 0x20e kernel_version */
    .byte 0                     /* 0x210 type_of_loader (written by QEMU) */
    .byte 0                     /* 0x211 loadflags: not LOADED_HIGH => 0x10000 */
    .word 0                     /* 0x212 setup_move_size */
    .long 0x10000               /* 0x214 code32_start */
    .long 0                     /* 0x218 ramdisk_image (written by QEMU) */
    .long 0                     /* 0x21c ramdisk_size (written by QEMU) */
    .long 0                     /* 0x220 bootsect_kludge */
    .word 0                     /* 0x224 heap_end_ptr */
    .byte 0                     /* 0x226 ext_loader_ver */
    .byte 0                     /* 0x227 ext_loader_type */
    .long 0                     /* 0x228 cmd_line_ptr (written by QEMU) */
    .long 0x37ffffff            /* 0x22c initrd_addr_max. Must exist: QEMU's
                                   linuxboot ROM writes this word for any
                                   protocol < 2.03, which would land on code */
    .org 0x240                  /* nothing past 0x230 is touched for 2.03 */
start:
    cli
    cld
    movw %cs, %ax
    subw $0x20, %ax
    movw %ax, %ds               /* DS:0 = first byte of this file = 0x90000 */

    inb $0x92, %al              /* fast A20 */
    orb $0x02, %al
    andb $0xfe, %al
    outb %al, $0x92

    movb $0xff, %al             /* mask every IRQ on both PICs */
    outb %al, $0xa1
    outb %al, $0x21

    lgdtl gdt_desc
    movl %cr0, %eax
    orl $1, %eax
    movl %eax, %cr0
    ljmpl $0x08, $0x10000

    .balign 8
gdt:
    .quad 0
    .quad 0x00cf9a000000ffff    /* 0x08: flat 32-bit code */
    .quad 0x00cf92000000ffff    /* 0x10: flat 32-bit data */
gdt_end:
gdt_desc:
    .word gdt_end - gdt - 1
    .long 0x90000 + gdt

    .org 0x400                  /* (1 + setup_sects) * 512 */
