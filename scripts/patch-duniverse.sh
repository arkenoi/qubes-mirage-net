#!/bin/sh
# Apply a library's patches, in the order they stack, to a pulled duniverse:
#   patch-duniverse.sh DIR PATCH...
# DIR is the library's directory (duniverse/mirage-net-xen, say); the
# patches are -p1 against it. Applied once, checked on every run: the stamp
# DIR/.core-net-u-patches holds the hash of the list, of each patch and of
# every file they change, and a tree that is not as the stamp says, or a
# patch changed, removed or put in between, stops the build with a message.
# Patches added at the end of the list are applied to a tree that carries
# the ones before them. A tree without a stamp (just pulled, or patched
# before there were stamps) is known by the patches that reverse, and if any
# does, a warning says that nothing else in it was checked. They are tried on
# copies first, with no fuzz, so one that does not fit exactly (after a pull
# fetched another version) leaves the tree as it was.
# Called by unikernel/Makefile.user and test-virtio/Makefile.user before
# every build; it can be run by hand the same way.
set -eu
[ $# -ge 2 ] || { echo "usage: patch-duniverse.sh DIR PATCH..." >&2; exit 2; }
[ -d "$1" ] || { echo "patch-duniverse: no directory $1 (make pull fetches it)" >&2; exit 1; }
sum() { sha256sum | cut -d' ' -f1; }
# The files the patches name, with -p1
files_of() {
    awk 'old != "" && /^\+\+\+ / { print old; print $2 } { old = "" } /^--- / { old = $2 }' "$@" \
        | grep -v '^/dev/null$' | cut -d/ -f2- | LC_ALL=C sort -u
}
# What the stamp holds: the hash of the whole list, each patch's hash, and
# the hash of every file they change, as it is now in the tree
stamp_of() {
    cat "$@" | sum
    for p in "$@"; do echo "patch $(sum < "$p") $(basename "$p")"; done
    for f in $files; do
        if [ -f "$dir/$f" ]; then echo "file $(sum < "$dir/$f") $f"; else echo "file absent $f"; fi
    done
}
# The files as they are, in a directory of their own to try patches on
new_trial() {
    rm -rf "$dir/.patch-trial"
    mkdir "$dir/.patch-trial"
    for f in $files; do
        [ -f "$dir/$f" ] || continue
        mkdir -p "$dir/.patch-trial/$(dirname "$f")"
        cp "$dir/$f" "$dir/.patch-trial/$f"
    done
}
# do_patch DIR PATCH [-R]: exactly or not at all: GNU patch otherwise
# ignores up to two context lines at each end of a hunk
do_patch() { patch -d "$1" -p1 -s -f --fuzz=0 --no-backup-if-mismatch ${3-} < "$2"; }
# are_applied K PATCH...: do the first K reverse, last first? (a later
# patch's context can hold lines an earlier one changed)
are_applied() {
    k=$1; shift
    new_trial
    while [ "$k" -gt 0 ]; do
        eval "p=\${$k}"
        do_patch "$dir/.patch-trial" "$p" -R > /dev/null 2>&1 || return 1
        k=$((k - 1))
    done
}
# apply_patches LABEL DIR STAMP PATCH...: the message $again says how to get
# the library as it was
apply_patches() {
    label=$1; dir=$2; stamp=$2/$3; shift 3
    trap 'rm -rf "$dir/.patch-trial"' EXIT
    files=$(files_of "$@")
    want=$(cat "$@" | sum)
    applied=$#
    if [ -e "$stamp" ] && [ "$(wc -l < "$stamp")" -gt 1 ]; then
        now=$(stamp_of "$@")
        if [ "$now" = "$(cat "$stamp")" ]; then echo "$label: $dir already patched"; return 0; fi
        # the files as the stamp has them
        for f in $(sed -n 's/^file [^ ]* //p' "$stamp"); do
            if [ -f "$dir/$f" ]; then h=$(sum < "$dir/$f"); else h=absent; fi
            grep -qxF "file $h $f" "$stamp" || {
                echo "$label: $dir/$f is not as the patches left it. $again; or, if the change is meant to stay, make it a patch, and delete $stamp to have the tree looked at anew" >&2
                exit 1; }
        done
        # the patches it was made with, and maybe new ones after them
        applied=$(grep -c '^patch ' "$stamp")
        i=0
        for p in "$@"; do
            i=$((i + 1)); [ "$i" -gt "$applied" ] || echo "patch $(sum < "$p")"
        done > "$stamp.new"
        same=yes; grep '^patch ' "$stamp" | cut -d' ' -f1,2 | cmp -s - "$stamp.new" || same=no
        rm -f "$stamp.new"
        if [ "$same" = no ]; then
            echo "$label: $dir carries another set of patches than patches/ has now. $again" >&2
            exit 1
        fi
    elif [ -e "$stamp" ]; then
        # an earlier version's stamp: the hash of the list only
        if [ "$(cat "$stamp")" != "$want" ]; then
            echo "$label: $dir carries another set of patches than patches/ has now. $again" >&2
            exit 1
        fi
        are_applied $# "$@" || {
            echo "$label: $stamp says that $dir is patched, and it is not. $again" >&2
            exit 1; }
    else
        # no stamp: a pristine tree, or one patched before there were stamps
        while [ "$applied" -gt 0 ] && ! are_applied "$applied" "$@"; do applied=$((applied - 1)); done
        # a patch reverses also where an older version of it changed more
        [ "$applied" = 0 ] ||
            echo "$label: warning: $dir has no $(basename "$stamp"), and is taken as patched because the patches reverse: another patch in it, or more of an older version of one, would not show. If in doubt: $again" >&2
    fi
    if [ "$applied" -lt $# ]; then
        new_trial
        i=0
        for p in "$@"; do
            i=$((i + 1)); [ "$i" -gt "$applied" ] || continue
            do_patch "$dir/.patch-trial" "$p" > /dev/null || {
                echo "$label: $(basename "$p") does not apply to $dir (not pristine, or another version of it), which is left as it was. $again" >&2
                exit 1; }
        done
        i=0
        for p in "$@"; do
            i=$((i + 1)); [ "$i" -gt "$applied" ] || continue
            do_patch "$dir" "$p"
            echo "$label: patched $dir: $(basename "$p")"
        done
    else echo "$label: $dir already patched"
    fi
    stamp_of "$@" > "$stamp.new"
    mv -f "$stamp.new" "$stamp"
}

d=$1; shift
again="Start from the library as released: make pull, or reverse the old patches (patch -R -p1, last patch first) and delete $d/.core-net-u-patches"
apply_patches patch-duniverse "$d" .core-net-u-patches "$@"
