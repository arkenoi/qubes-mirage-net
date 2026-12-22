/* New for qubes-mirage-net (scripts/test-copy-batch.sh): the stand-in
   hypercall and the test's grant table. See harness.h. */
#include "harness.h"

#define NGREFS 64
static uint8_t *grants[NGREFS];
static int fail_ref = -1;
static long force_rc = 0;
static long calls = 0, last_count = 0;

long hypercall__grant_table_op(unsigned int cmd, void *args, unsigned int count)
{
    assert(cmd == GNTTABOP_copy);
    calls++;
    last_count = count;
    if (force_rc) return force_rc;
    gnttab_copy_t *ops = args;
    for (unsigned int i = 0; i < count; i++) {
        gnttab_copy_t *op = &ops[i];
        uint8_t *src, *dst;
        int ref = (op->flags & GNTCOPY_dest_gref) ? op->dest.u.ref : op->source.u.ref;
        if (ref < 0 || ref >= NGREFS || !grants[ref] || ref == fail_ref) { op->status = GNTST_bad_gntref; continue; }
        if (op->flags & GNTCOPY_dest_gref) {
            assert(op->source.domid == DOMID_SELF);
            src = (uint8_t *)((uintptr_t)op->source.u.gmfn << PAGE_SHIFT) + op->source.offset;
            dst = grants[ref] + op->dest.offset;
        } else {
            assert(op->dest.domid == DOMID_SELF);
            src = grants[ref] + op->source.offset;
            dst = (uint8_t *)((uintptr_t)op->dest.u.gmfn << PAGE_SHIFT) + op->dest.offset;
        }
        assert(op->source.offset + op->len <= PAGE_SIZE && op->dest.offset + op->len <= PAGE_SIZE);
        memcpy(dst, src, op->len);
        op->status = GNTST_okay;
    }
    return 0;
}

/* a page-aligned buffer of [n] pages, never freed */
value test_aligned(value v_pages)
{
    void *p;
    long n = Long_val(v_pages);
    if (posix_memalign(&p, PAGE_SIZE, n * PAGE_SIZE)) abort();
    memset(p, 0, n * PAGE_SIZE);
    return caml_ba_alloc_dims(CAML_BA_CHAR | CAML_BA_C_LAYOUT, 1, p, (intnat)(n * PAGE_SIZE));
}

value test_grant(value v_ref, value v_page)
{
    grants[Long_val(v_ref)] = Caml_ba_data_val(v_page);
    return Val_unit;
}

value test_set(value v_fail, value v_rc)
{
    fail_ref = Long_val(v_fail);
    force_rc = Long_val(v_rc);
    return Val_unit;
}

value test_calls(value unit) { (void)unit; return Val_long(calls); }
value test_last_count(value unit) { (void)unit; return Val_long(last_count); }
