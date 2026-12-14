/*
 * hvmboot: boot a solo5-xen (PVH) unikernel in a Qubes HVM qube.
 *
 * Qubes only passes PCI devices to HVM qubes, and starts an HVM qube with a
 * dom0-provided kernel through QEMU's Linux direct boot in its stubdomain.
 * solo5's xen target has a multiboot entry (bindings/xen/boot.S: "When
 * booted via grub's multiboot protocol..."), but its multiboot header lies
 * deep in .data where QEMU's multiboot loader doesn't look, and QEMU's PVH
 * loader is disabled for Xen's machine type. So this shim is what QEMU
 * boots ("vmlinuz"); the unikernel ELF is the initrd ("initramfs"). We copy
 * its PT_LOAD segments to their physical addresses, find its 32-bit entry
 * from the XEN_ELFNOTE_PHYS32_ENTRY note, and enter it with the multiboot
 * magic in %eax and a multiboot_info in %ebx carrying the kernel command
 * line, exactly as GRUB would. solo5 then runs as an HVM guest: hypercalls,
 * event channels (per-vCPU upcall vector), grant tables and the PV console
 * work the same in HVM as in PVH.
 *
 * Progress goes to COM1, which the stubdomain's QEMU emulates.
 */
#include <stdint.h>
#include <stddef.h>

#define COM1 0x3f8
#define MULTIBOOT_BOOTLOADER_MAGIC 0x2badb002u
#define MULTIBOOT_INFO_CMDLINE 0x4u
#define XEN_ELFNOTE_PHYS32_ENTRY 18
#define PT_LOAD 1
#define PT_NOTE 4
#define LOW_LIMIT 0x100000u /* segments must lie above 1 MB (shim, BIOS, real-mode part are below) */

typedef struct {
    unsigned char e_ident[16];
    uint16_t e_type, e_machine;
    uint32_t e_version;
    uint64_t e_entry, e_phoff, e_shoff;
    uint32_t e_flags;
    uint16_t e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx;
} __attribute__((packed)) elf64_ehdr;

typedef struct {
    uint32_t p_type, p_flags;
    uint64_t p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align;
} __attribute__((packed)) elf64_phdr;

struct multiboot_info {
    uint32_t flags, mem_lower, mem_upper, boot_device, cmdline;
    uint32_t mods_count, mods_addr, syms[4], mmap_length, mmap_addr;
};

static struct multiboot_info mbi;

void *memset(void *d, int c, size_t n)
{
    unsigned char *p = d;
    while (n--)
        *p++ = (unsigned char)c;
    return d;
}

void *memmove(void *d, const void *s, size_t n)
{
    unsigned char *dp = d;
    const unsigned char *sp = s;
    if (dp < sp)
        while (n--)
            *dp++ = *sp++;
    else
        while (n--)
            dp[n] = sp[n];
    return d;
}

void *memcpy(void *d, const void *s, size_t n) { return memmove(d, s, n); }

static inline void outb(uint16_t port, uint8_t v) { __asm__ __volatile__("outb %0, %1" : : "a"(v), "Nd"(port)); }
static inline uint8_t inb(uint16_t port)
{
    uint8_t v;
    __asm__ __volatile__("inb %1, %0" : "=a"(v) : "Nd"(port));
    return v;
}

static void serial_init(void)
{
    outb(COM1 + 1, 0x00); /* no interrupts */
    outb(COM1 + 3, 0x80); /* DLAB */
    outb(COM1 + 0, 0x01); /* 115200 */
    outb(COM1 + 1, 0x00);
    outb(COM1 + 3, 0x03); /* 8N1 */
    outb(COM1 + 2, 0xc7);
    outb(COM1 + 4, 0x03);
}

/* COM1 (the stubdomain's emulated UART) and port 0xe9, which Xen handles
   itself for HVM guests: those lines appear in "xl dmesg" as "(dN) ...",
   like hvmloader's, when the guest log level lets them through. */
static void putch(char c)
{
    for (int i = 0; i < 100000 && !(inb(COM1 + 5) & 0x20); i++)
        ;
    outb(COM1, (uint8_t)c);
    outb(0xe9, (uint8_t)c);
}

/* Mask every redirection entry of the I/O APIC too (QEMU/Xen place it at
   0xfec00000), so no legacy interrupt can reach solo5, whose IDT only has
   the exceptions and its own vectors 32-47. SeaBIOS leaves the entries
   masked; this does not rely on it. */
#define IOAPIC_BASE 0xfec00000u
static void ioapic_mask_all(void)
{
    volatile uint32_t *sel = (volatile uint32_t *)IOAPIC_BASE;
    volatile uint32_t *win = (volatile uint32_t *)(IOAPIC_BASE + 0x10);
    *sel = 1;
    uint32_t ver = *win;
    if (ver == 0xffffffffu)
        return;
    unsigned n = ((ver >> 16) & 0xff) + 1;
    for (unsigned i = 0; i < n; i++) {
        *sel = 0x10 + 2 * i;
        uint32_t lo = *win;
        *sel = 0x10 + 2 * i;
        *win = lo | 0x10000u;
    }
}

static void puts_(const char *s)
{
    for (; *s; s++) {
        if (*s == '\n')
            putch('\r');
        putch(*s);
    }
}

static void puthex(uint32_t v)
{
    char b[11] = "0x00000000";
    for (int i = 0; i < 8; i++) {
        unsigned n = (v >> (28 - 4 * i)) & 0xf;
        b[2 + i] = (char)(n < 10 ? '0' + n : 'a' + n - 10);
    }
    puts_(b);
}

static void __attribute__((noreturn)) fail(const char *why)
{
    puts_("hvmboot: FATAL: ");
    puts_(why);
    puts_("\n");
    for (;;)
        __asm__ __volatile__("cli; hlt");
}

static int overlaps(uint64_t a, uint64_t alen, uint64_t b, uint64_t blen)
{
    return a < b + blen && b < a + alen;
}

static uint32_t find_entry(const uint8_t *img, uint32_t size, const elf64_ehdr *eh)
{
    for (unsigned i = 0; i < eh->e_phnum; i++) {
        const elf64_phdr *ph = (const elf64_phdr *)(img + (uint32_t)eh->e_phoff + i * eh->e_phentsize);
        if (ph->p_type != PT_NOTE || ph->p_offset + ph->p_filesz > size)
            continue;
        const uint8_t *n = img + (uint32_t)ph->p_offset, *end = n + (uint32_t)ph->p_filesz;
        while (n + 12 <= end) {
            uint32_t namesz = ((const uint32_t *)n)[0], descsz = ((const uint32_t *)n)[1],
                     type = ((const uint32_t *)n)[2];
            const uint8_t *name = n + 12, *desc = name + ((namesz + 3) & ~3u);
            if (desc + descsz > end)
                break;
            if (namesz == 4 && name[0] == 'X' && name[1] == 'e' && name[2] == 'n' && name[3] == 0 &&
                type == XEN_ELFNOTE_PHYS32_ENTRY && descsz >= 4)
                return *(const uint32_t *)desc;
            n = desc + ((descsz + 3) & ~3u);
        }
    }
    return 0;
}

void shim_main(const uint8_t *bp)
{
    serial_init();
    ioapic_mask_all();
    uint32_t img_addr = *(const uint32_t *)(bp + 0x218);
    uint32_t size = *(const uint32_t *)(bp + 0x21c);
    uint32_t cmdline = *(const uint32_t *)(bp + 0x228);
    const uint8_t *img = (const uint8_t *)img_addr;
    puts_("hvmboot: initramfs at ");
    puthex(img_addr);
    puts_(", ");
    puthex(size);
    puts_(" bytes; PIC masks ");
    puthex(((uint32_t)inb(0xa1) << 8) | inb(0x21));
    puts_("\n");
    if (cmdline) {
        puts_("hvmboot: cmdline \"");
        puts_((const char *)cmdline);
        puts_("\"\n");
    }

    if (img_addr == 0 || size < sizeof(elf64_ehdr))
        fail("no initramfs: expected the solo5-xen unikernel ELF there");
    const elf64_ehdr *eh = (const elf64_ehdr *)img;
    if (eh->e_ident[0] != 0x7f || eh->e_ident[1] != 'E' || eh->e_ident[2] != 'L' || eh->e_ident[3] != 'F' ||
        eh->e_ident[4] != 2 || eh->e_machine != 62)
        fail("initramfs is not an x86-64 ELF");
    if (eh->e_phentsize != sizeof(elf64_phdr) || eh->e_phoff + (uint64_t)eh->e_phnum * sizeof(elf64_phdr) > size)
        fail("bad ELF program headers");

    uint32_t entry = find_entry(img, size, eh);
    if (!entry)
        fail("no XEN_ELFNOTE_PHYS32_ENTRY note: not a solo5-xen/PVH image?");

    /* Check every segment before copying any. */
    for (unsigned i = 0; i < eh->e_phnum; i++) {
        const elf64_phdr *ph = (const elf64_phdr *)(img + (uint32_t)eh->e_phoff + i * sizeof(elf64_phdr));
        if (ph->p_type != PT_LOAD || ph->p_memsz == 0)
            continue;
        if (ph->p_filesz > ph->p_memsz || ph->p_offset + ph->p_filesz > size)
            fail("segment outside the file");
        if (ph->p_paddr < LOW_LIMIT || ph->p_paddr + ph->p_memsz > 0xf0000000ull)
            fail("segment outside [1 MB, 3.75 GB)");
        if (overlaps(ph->p_paddr, ph->p_memsz, img_addr, size))
            fail("segment overlaps the initramfs: give the qube more memory");
    }
    for (unsigned i = 0; i < eh->e_phnum; i++) {
        const elf64_phdr *ph = (const elf64_phdr *)(img + (uint32_t)eh->e_phoff + i * sizeof(elf64_phdr));
        if (ph->p_type != PT_LOAD || ph->p_memsz == 0)
            continue;
        uint8_t *dst = (uint8_t *)(uint32_t)ph->p_paddr;
        memmove(dst, img + (uint32_t)ph->p_offset, (uint32_t)ph->p_filesz);
        memset(dst + (uint32_t)ph->p_filesz, 0, (uint32_t)(ph->p_memsz - ph->p_filesz));
        puts_("hvmboot: loaded ");
        puthex((uint32_t)ph->p_paddr);
        puts_("+");
        puthex((uint32_t)ph->p_memsz);
        puts_("\n");
    }

    mbi.flags = cmdline ? MULTIBOOT_INFO_CMDLINE : 0;
    mbi.cmdline = cmdline;
    puts_("hvmboot: entering ");
    puthex(entry);
    puts_(" (multiboot)\n");
    __asm__ __volatile__("cli; cld; jmp *%2" : : "a"(MULTIBOOT_BOOTLOADER_MAGIC), "b"(&mbi), "c"(entry) : "memory");
    __builtin_unreachable();
}
