/* New for qubes-mirage-net's native qrexec test: a page that has been
   unmapped, as after a grant's unmap on Xen. Whoever still looks at it ends
   the test, as a page fault ends the unikernel. */
#include <signal.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <caml/bigarray.h>
#include <caml/fail.h>
#include <caml/mlvalues.h>

static void touched(int s)
{
  static const char line[] = "FAIL an unmapped page is touched: on Xen the unikernel ends here\n";
  ssize_t n = write(1, line, sizeof line - 1);
  (void)s;
  _exit(n < 0 ? 2 : 1);
}

value test_unmap(value v)
{
  struct sigaction a;
  memset(&a, 0, sizeof a);
  a.sa_handler = touched;
  sigaction(SIGSEGV, &a, NULL);
  if (mprotect(Caml_ba_data_val(v), caml_ba_byte_size(Caml_ba_array_val(v)), PROT_NONE))
    caml_failwith("mprotect");
  return Val_unit;
}
