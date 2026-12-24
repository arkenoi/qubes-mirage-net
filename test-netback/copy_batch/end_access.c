/* New for qubes-mirage-net (scripts/test-copy-batch.sh): mirage-xen's
   gnttab_end_access (patches/mirage-xen-9.0.1-end-access.patch), the C
   itself, cut from the patched gnttab.c into end_access_cut.h, against a
   grant table in which the "peer" changes the flags between the first look
   and the exchange, which Xen does when it maps or copies the page just
   then. */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <xen/xen.h>
#include <xen/grant_table.h>

#define NR_GRANT_TABLE_ENTRIES 16
#define DPRINTF(level, format, ...)

static grant_entry_v1_t gnttab_table[NR_GRANT_TABLE_ENTRIES];

/* What the peer does right before each exchange: nothing, or it takes the
   page (for GIVES_UP exchanges, so that the old code ends too), or it
   changes a bit that does not say "in use". */
enum { IDLE, READS, WRITES, FLICKERS } peer = IDLE;
#define GIVES_UP 1000000L
static long exchanges;

static uint16_t atomic_sync_cmpxchgw(volatile uint16_t *ptr, uint16_t expected, uint16_t desired)
{
    exchanges++;
    if (exchanges > GIVES_UP) {
        *ptr &= ~(GTF_reading | GTF_writing);
        if (peer == FLICKERS) *ptr = expected;
    }
    else if (peer == READS) *ptr |= GTF_reading;
    else if (peer == WRITES) *ptr |= GTF_reading | GTF_writing;
    else if (peer == FLICKERS) *ptr = expected ^ GTF_readonly;
    uint16_t prev = *ptr;
    if (prev == expected) *ptr = desired;
    return prev;
}

#include "end_access_cut.h"

static int failed;

/* end access to a grant whose flags are [flags] when the peer does [what] */
static void check(const char *name, int what, uint16_t flags, bool ends, uint16_t left, long at_most)
{
    grant_entry_v1_t *e = &gnttab_table[9];
    e->flags = flags;
    peer = what;
    exchanges = 0;
    bool r = gnttab_end_access(9);
    bool ok = r == ends && (e->flags & left) == left && (left || !e->flags) && exchanges <= at_most;
    if (!ok) failed = 1;
    printf("%s %s: %s, flags %#x, %ld exchange(s)\n", ok ? "PASS" : "FAIL", name, r ? "ended" : "still in use",
           e->flags, exchanges);
}

int main(void)
{
    const uint16_t open = GTF_permit_access;
    check("a page nobody uses", IDLE, open, true, 0, 1);
    check("a page the peer reads", IDLE, open | GTF_reading, false, open | GTF_reading, 0);
    check("a page the peer writes", IDLE, open | GTF_writing, false, open | GTF_writing, 0);
    check("a page the peer begins to read meanwhile", READS, open, false, open | GTF_reading, 1);
    check("a page the peer begins to write meanwhile", WRITES, open, false, open | GTF_writing, 1);
    check("flags that are others each time", FLICKERS, open, false, open, 16);
    check("asked again when the peer is done", IDLE, open | GTF_readonly, true, 0, 1);
    return failed;
}
