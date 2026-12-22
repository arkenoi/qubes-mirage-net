/* New for qubes-mirage-net (scripts/test-copy-batch.sh): what
   mirage_xen_gnttab_copy_batch (patches/mirage-xen-9.0.1-copy-batch.patch)
   needs from mirage-xen's bindings, natively: the page size, Xen's grant
   table structures (the real headers), and a hypercall that records the
   operations it is given and does them against grants the test
   registers. */
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#define CAML_NAME_SPACE
#include <caml/mlvalues.h>
#include <caml/memory.h>
#include <caml/bigarray.h>
#include <caml/alloc.h>
#include <xen/xen.h>
#include <xen/grant_table.h>

#define PAGE_SIZE 4096
#define PAGE_SHIFT 12
#define DPRINTF(level, format, ...)

long hypercall__grant_table_op(unsigned int cmd, void *args, unsigned int count);
