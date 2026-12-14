/* Raw hardware access for the igc driver: x86 port I/O (PCI configuration
   mechanism #1), 32-bit MMIO, memory fences, and the address of a bigarray's
   data. solo5 (virtio and xen targets) runs the unikernel at ring 0 with an
   identity-mapped address space, so a pointer is also the guest-physical
   address the NIC uses for DMA. */

#include <stdint.h>
#include <caml/mlvalues.h>
#include <caml/bigarray.h>

#if defined(__x86_64__)
static inline uint32_t port_inl(uint16_t port)
{
    uint32_t v;
    __asm__ __volatile__("inl %1, %0" : "=a"(v) : "Nd"(port));
    return v;
}

static inline void port_outl(uint16_t port, uint32_t v)
{
    __asm__ __volatile__("outl %0, %1" : : "a"(v), "Nd"(port));
}

static inline void port_outw(uint16_t port, uint16_t v)
{
    __asm__ __volatile__("outw %0, %1" : : "a"(v), "Nd"(port));
}

static inline void full_fence(void)
{
    __asm__ __volatile__("mfence" ::: "memory");
}
#else
#error "igc: x86_64 only"
#endif

value caml_igc_inl(value port)
{
    return Val_long(port_inl((uint16_t)Long_val(port)));
}

value caml_igc_outl(value port, value v)
{
    port_outl((uint16_t)Long_val(port), (uint32_t)Long_val(v));
    return Val_unit;
}

/* 16-bit configuration-space write (to 0xcfc + 2 for the upper half), so
   that writing COMMAND does not write STATUS back: its error bits are
   write-1-to-clear. */
value caml_igc_outw(value port, value v)
{
    port_outw((uint16_t)Long_val(port), (uint16_t)Long_val(v));
    return Val_unit;
}

value caml_igc_rd32(value addr)
{
    volatile uint32_t *p = (volatile uint32_t *)(uintptr_t)Long_val(addr);
    uint32_t v = *p;
    __asm__ __volatile__("" ::: "memory");
    return Val_long(v);
}

value caml_igc_wr32(value addr, value v)
{
    volatile uint32_t *p = (volatile uint32_t *)(uintptr_t)Long_val(addr);
    /* Descriptor stores (plain memory) must be visible before the doorbell. */
    full_fence();
    *p = (uint32_t)Long_val(v);
    return Val_unit;
}

value caml_igc_fence(value unit)
{
    (void)unit;
    full_fence();
    return Val_unit;
}

value caml_igc_ba_addr(value ba)
{
    return Val_long((intnat)(uintptr_t)Caml_ba_data_val(ba));
}

/* Make [base, base + size) addressable for MMIO. The two solo5 bindings
   differ:

   - solo5-virtio identity-maps only the first 1 GB, from page tables in its
     own .data (bindings/virtio/pagetable.S). A BAR in the PCI hole needs
     mappings, added here: for each 1 GB slot of the range with no page
     directory, one from a static pool; entries are filled only where not
     present, uncached (PCD|PWT), with 2 MB pages. Only PML4 slot 0 (the
     first 512 GB) is handled.

   - solo5-xen replaces its boot tables in pagetable_init
     (bindings/xen/platform.c): [0, 5 GB) identity-mapped (4 GB of guest
     memory and MMIO, then 1 GB for grant mappings), the tables themselves
     at 0x10000, below the image, where nothing is mapped. They cannot be
     walked from here (any access faults), and need not be: a BAR below
     4 GB, where hvmloader puts 32-bit BARs, is mapped already. That mapping
     is cacheable in the guest's tables; for passthrough MMIO Xen's EPT
     entry has the UC type, which overrides the guest's PAT (Xen's
     epte_get_entry_emt; not checked on hardware). A BAR above 4 GB is
     refused: 4-5 GB is the grant-mapping area, beyond is unmapped.

   Page tables below 1 MB identify the solo5-xen layout. Returns 0 on
   success; 1: bad range; 2: no PML4 slot 0; 3: pool exhausted; 4: BAR
   above 4 GB under solo5-xen. CR3 is reloaded after a walk (not-present
   entries are never cached, but cheap). Runs at ring 0 before any
   concurrency (Lwt is single-threaded, solo5 has one CPU). */
#define PTE_P    0x001ULL
#define PTE_W    0x002ULL
#define PTE_PWT  0x008ULL
#define PTE_PCD  0x010ULL
#define PTE_PS   0x080ULL
#define PTE_ADDR 0x000ffffffffff000ULL
#define MMIO_PDS 4
#define LOW_MEM_END     0x100000ULL
#define XEN_MAPPED_END  0x100000000ULL

static uint64_t mmio_pd[MMIO_PDS][512] __attribute__((aligned(4096)));
static int mmio_pd_used;

static inline uint64_t read_cr3(void)
{
    uint64_t cr3;
    __asm__ __volatile__("mov %%cr3, %0" : "=r"(cr3));
    return cr3;
}

/* solo5-xen: the live tables sit below the image and are not mapped. */
static inline int tables_unreachable(uint64_t cr3)
{
    return (cr3 & PTE_ADDR) < LOW_MEM_END;
}

value caml_igc_map_mmio(value v_base, value v_size)
{
    uint64_t base = (uint64_t)Long_val(v_base);
    uint64_t size = (uint64_t)Long_val(v_size);
    uint64_t cr3, a, end, *pml4, *pdpt, *pd;

    if (Long_val(v_base) < 0 || Long_val(v_size) <= 0 || base + size < base
            || base + size > (1ULL << 39))
        return Val_int(1);
    cr3 = read_cr3();
    if (tables_unreachable(cr3))
        return Val_int(base + size <= XEN_MAPPED_END ? 0 : 4);
    pml4 = (uint64_t *)(uintptr_t)(cr3 & PTE_ADDR);
    if (!(pml4[0] & PTE_P))
        return Val_int(2);
    pdpt = (uint64_t *)(uintptr_t)(pml4[0] & PTE_ADDR);
    end = (base + size + 0x1fffffULL) & ~0x1fffffULL;
    for (a = base & ~0x1fffffULL; a < end; a += 0x200000ULL) {
        unsigned i3 = (unsigned)((a >> 30) & 511), i2 = (unsigned)((a >> 21) & 511);
        if (!(pdpt[i3] & PTE_P)) {
            if (mmio_pd_used == MMIO_PDS)
                return Val_int(3);
            pd = mmio_pd[mmio_pd_used++];
            pdpt[i3] = (uint64_t)(uintptr_t)pd | PTE_P | PTE_W;
        } else if (pdpt[i3] & PTE_PS) {
            continue; /* a 1 GB page maps this slot already */
        }
        pd = (uint64_t *)(uintptr_t)(pdpt[i3] & PTE_ADDR);
        if (!(pd[i2] & PTE_P))
            pd[i2] = a | PTE_P | PTE_W | PTE_PWT | PTE_PCD | PTE_PS;
    }
    __asm__ __volatile__("mov %0, %%cr3" : : "r"(cr3) : "memory");
    return Val_int(0);
}

/* The PDE (or PDPTE for a 1 GB page) that maps [addr], for the log: -1 if
   the address is not mapped, -2 if the tables cannot be read (solo5-xen,
   see above). */
value caml_igc_pte_of(value v_addr)
{
    uint64_t a = (uint64_t)Long_val(v_addr), cr3, *pml4, *pdpt, *pd;
    cr3 = read_cr3();
    if (tables_unreachable(cr3))
        return Val_long(-2);
    pml4 = (uint64_t *)(uintptr_t)(cr3 & PTE_ADDR);
    if (a >= (1ULL << 39) || !(pml4[0] & PTE_P))
        return Val_long(-1);
    pdpt = (uint64_t *)(uintptr_t)(pml4[0] & PTE_ADDR);
    if (!(pdpt[(a >> 30) & 511] & PTE_P))
        return Val_long(-1);
    if (pdpt[(a >> 30) & 511] & PTE_PS)
        return Val_long((intnat)(pdpt[(a >> 30) & 511] & 0x7fffffffffffffffULL));
    pd = (uint64_t *)(uintptr_t)(pdpt[(a >> 30) & 511] & PTE_ADDR);
    if (!(pd[(a >> 21) & 511] & PTE_P))
        return Val_long(-1);
    return Val_long((intnat)(pd[(a >> 21) & 511] & 0x7fffffffffffffffULL));
}
