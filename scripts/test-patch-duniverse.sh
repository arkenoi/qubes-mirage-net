#!/bin/bash
# scripts/patch-duniverse.sh on a toy library: what it takes for a patched
# tree, and what it refuses. SCRIPT=FILE tests another copy of it.
set -uo pipefail
Q="$(dirname "$(realpath "$0")")"
SCRIPT=${SCRIPT:-$Q/patch-duniverse.sh}
T=$(mktemp -d "${WORKDIR:-${TMPDIR:-/tmp}}/patch-duniverse.XXXXXX"); trap 'rm -rf "$T"' EXIT
passes=0; fails=0
ok() {
    if eval "$1"; then passes=$((passes + 1)); echo "PASS $2"
    else fails=$((fails + 1)); echo "FAIL $2"; sed 's/^/     /' "$T/out"; fi
}
cd "$T"
mkdir -p v0/lib; for i in {1..30}; do echo "line $i"; done > v0/lib/a.ml; echo "one" > v0/lib/b.ml
# step N NAME SED: vN is v(N-1) changed, NAME.patch the difference
step() { cp -r "v$(($1 - 1))" "v$1"; (cd "v$1" && eval "$3"); diff -ruN "v$(($1 - 1))" "v$1" | grep -v '^diff' > "$2.patch"; }
step 1 one 'sed -i "s/^line 5$/line 5 fixed/" lib/a.ml'
step 2 two 'sed -i "s/^line 7$/line 7 fixed/" lib/a.ml'          # one is in its context
step 3 three 'echo new > lib/c.ml; rm lib/b.ml'
sed 's/line 5 fixed/line 5 fixed better/' one.patch > one-better.patch
sed 's/^ line 8$/ line eight/; s/^ line 9$/ line nine/' two.patch > two-fuzz.patch   # patch would take it with fuzz
as() { diff -r -x .core-net-u-patches "$1" lib > /dev/null; }     # lib/ is as v0..v3, nothing left behind
run() { bash "$SCRIPT" lib "$@" > "$T/out" 2>&1; r=$?; }
fresh() { rm -rf lib; cp -r "$1" lib; }

fresh v0; run one.patch two.patch three.patch
ok '[ $r = 0 ] && as v3 && ! grep -q warning out' "a tree as pulled: every patch applied"
run one.patch two.patch three.patch
ok '[ $r = 0 ] && as v3' "again: nothing to do"
sed -i 's/line 7 fixed/line 7/' lib/lib/a.ml; cp -r lib before; run one.patch two.patch three.patch
ok '[ $r != 0 ] && grep -q "lib/a.ml is not as the patches left it" out && as before' \
    "a patched file changed since: refused by its name, the tree as it was"
rm -rf before
cp v0/lib/a.ml v0/lib/b.ml lib/lib/; rm lib/lib/c.ml; run one.patch two.patch three.patch
ok '[ $r != 0 ] && grep -q "is not as the patches left it" out && as v0' "the released files put back, the stamp kept: refused"
fresh v0; run one.patch two.patch
run one-better.patch two.patch
ok '[ $r != 0 ] && grep -q "another set of patches" out && as v2' "a patch corrected: refused, not built with the old one"
run one.patch three.patch two.patch
ok '[ $r != 0 ] && grep -q "another set of patches" out && as v2' "a patch put in between: refused"
run one.patch
ok '[ $r != 0 ] && grep -q "another set of patches" out && as v2' "a patch taken out of the list: refused"
run one.patch two.patch three.patch
ok '[ $r = 0 ] && as v3 && [ "$(grep -c "three.patch" out)" = 1 ] && ! grep -q "one.patch" out' "a patch added at the end: only that one applied"
fresh v3; run one.patch two.patch three.patch
ok '[ $r = 0 ] && as v3 && [ -s lib/.core-net-u-patches ] && grep -q "warning: lib has no .core-net-u-patches" out' \
    "a tree patched before there were stamps: known, and stamped, with a warning"
run one.patch two.patch three.patch
ok '[ $r = 0 ] && ! grep -q warning out' "again, now with its stamp: no warning"
fresh v2; sed -i 's/^line 20$/line 20 changed/' lib/lib/a.ml; run one.patch two.patch
ok '[ $r = 0 ] && grep -q "warning: lib has no .core-net-u-patches" out' \
    "one that carries an older version of a patch, which changed more, no stamp: the warning"
fresh v1; run one.patch two.patch three.patch
ok '[ $r = 0 ] && as v3' "one that carries the first patch of three only: the others applied"
fresh v2; run one-better.patch two.patch
ok '[ $r != 0 ] && grep -q "one-better.patch does not apply" out && as v2' "one that carries an older version of a patch, no stamp: refused, left as it was"
fresh v1; run one.patch two-fuzz.patch
ok '[ $r != 0 ] && as v1' "a patch that fits only with fuzz: refused, left as it was"
echo "SUMMARY $passes passed, $fails failed"
[ "$fails" = 0 ]
