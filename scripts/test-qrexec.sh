#!/bin/bash
# The qrexec agent (unikernel/qrexec_agent.ml), with the messages of the
# vendored mirage-qubes and with ocaml-vchan as patched, built natively and
# run over vchans in memory (test-qrexec/), the test playing dom0. Needs
# unikernel/duniverse (make pull, or a build, which applies the patches).
# UNIKERNEL_DIR may name another directory with the .ml files of
# unikernel/, VCHAN_DIR another ocaml-vchan tree (mutation checks).
set -euo pipefail
Q="$(dirname "$(realpath "$0")")"
. "$Q/env.sh"
. "$(dirname "$(realpath "$0")")/workdir.sh"  # W
D="$Q/../unikernel/duniverse"
U=${UNIKERNEL_DIR:-$Q/../unikernel}
V=${VCHAN_DIR:-$D/ocaml-vchan}
B="$W/qrexec-build"
mkdir -p "$B"
rm -f "$B/test_qrexec"
# each library is one module here: both have an s.ml
library() {  # LIB_DIR module...
  local d=$1 m; shift
  for m in "$@"; do printf 'module %s = struct\n# 1 "%s.ml"\n' "${m^}" "$m"; cat "$d/$m.ml"; echo end; done
}
library "$V/lib" port s location in_memory_events endpoint >"$B/vchan.ml"
library "$D/mirage-qubes/lib" s formats msg_chan >"$B/qubes.ml"
cp "$V/lib/vchan_stubs.c" "$U/qrexec_agent.ml" "$U/qrexec_agent.mli" \
   "$Q/../test-clients/mirage_sleep.ml" "$Q"/../test-qrexec/*.{ml,c} "$B/"
cd "$B"
PKGS=lwt,lwt.unix,cstruct,fmt,logs,duration,mirage-flow
srcs=$(ocamlfind ocamldep -package $PKGS -sort *.mli *.ml)
ocamlfind ocamlopt -package $PKGS -linkpkg -w -a vchan_stubs.c pages.c $srcs -o test_qrexec >"$W/qrexec-build.log" 2>&1 \
  || { cat "$W/qrexec-build.log"; echo "FAIL build"; exit 1; }
timeout 60 ./test_qrexec
