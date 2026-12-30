#!/bin/sh
# Will Xen's loader clear the image's .bss? It skips a loadable segment that
# has no flags, which is how solo5 before 0.13.1 links .bss: static variables
# then start with whatever that memory held.
#   loader-clears-bss.sh IMAGE     fails if IMAGE has such a segment, or
#                                  has no .bss at all (then this looked at
#                                  the wrong thing)
#   loader-clears-bss.sh --fix-linker-script solo5_xen.lds
#                                  gives the segment the flags RW, if it has none
# The check is of the finished image, so it holds however that was built.
set -eu
if [ "${1:-}" = --fix-linker-script ]; then
    lds=${2:?solo5_xen.lds}
    if grep -q '^ *bss PT_LOAD FLAGS(0);' "$lds"; then
        sed -i 's/^\( *bss PT_LOAD\) FLAGS(0);/\1 FLAGS(6);/' "$lds"
        echo "$lds: .bss gets the flags RW"
    fi
    exit 0
fi
image=${1:?usage: loader-clears-bss.sh IMAGE}
# Type Offset VirtAddr PhysAddr FileSiz MemSiz Flg Align: without flags the
# seventh field is the alignment
LC_ALL=C readelf -lW "$image" | awk -v image="$image" '
    $1 != "LOAD" { next }
    $6 !~ /[1-9a-f]/ { next }
    $7 ~ /^0x/ { print image ": a loadable segment of " $6 " bytes at " $4 " has no flags; Xen will not load or clear it" > "/dev/stderr"; bad = 1; next }
    $5 != $6 { zeroed = 1 }
    { n++ }
    END {
        if (bad) exit 1
        if (!n || !zeroed) { print image ": no loadable segment with .bss found" > "/dev/stderr"; exit 1 }
        print image ": the loader clears .bss"
    }'
