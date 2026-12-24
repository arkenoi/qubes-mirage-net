/* The bytes malloc has given out and not got back: what the buffers of
   packets take, which OCaml's heap does not count. */
#include <malloc.h>
#include <caml/mlvalues.h>

value malloc_live(value unit)
{
    struct mallinfo2 m = mallinfo2();
    (void)unit;
    return Val_long(m.uordblks + m.hblkhd);
}
