#!/bin/bash
# lq-mirage-net.sh against fake dom0 tools (./fake), in a scratch state
# directory: install, check, and the switch/rollback logic that decides
# whether client qubes keep a network, without a dom0. One PASS/FAIL line per
# check; exit 1 if any failed.
set -uo pipefail
T="$(dirname "$(realpath "$0")")"
S=${LQ_SCRIPT:-$T/../lq-mirage-net.sh}   # LQ_SCRIPT: another version, for negative controls
W=${WORKDIR:-$(mktemp -d)}
mkdir -p "$W/bin"
for c in qvm-check qvm-ls qvm-prefs qvm-start qvm-shutdown qvm-pci qvm-run qvm-features qubes-prefs \
         lspci sudo xl sleep; do
    ln -sf "$T/fake" "$W/bin/$c"
done
export PATH="$W/bin:$PATH"
passes=0 fails=0
ok() {  # condition, name
    if eval "$1"; then echo "PASS $2"; passes=$((passes + 1)); else echo "FAIL $2 [$1]"; fails=$((fails + 1)); fi
}

# core-net running with two clients, core-fw (running) and vault (halted);
# core-net-u created but stopped.
fresh() {
    export SIM="$W/$1"
    rm -rf "$SIM"; mkdir -p "$SIM/vms" "$SIM/netvm" "$SIM/running" "$SIM/prefs"
    for v in core-net core-net-u core-fw vault; do touch "$SIM/vms/$v"; done
    echo core-net > "$SIM/netvm/core-fw"; echo core-net > "$SIM/netvm/vault"
    touch "$SIM/running/core-net" "$SIM/running/core-fw"
    export LQ_MIRAGE_NET_STATE="$SIM/lqstate" LQ_MIRAGE_NET_KDIR="$SIM/kdir"
    shift
    printf '%s\n' "$@" > "$SIM/status"   # liteqube.NetStatus answers, one per call
}
on() { [ "$(cat "$SIM/netvm/core-fw")" = "$1" ] && [ "$(cat "$SIM/netvm/vault")" = "$1" ]; }
up() { [ -e "$SIM/running/$1" ]; }
autostart() { [ "$(cat "$SIM/prefs/$1/autostart" 2>/dev/null)" = "$2" ]; }
switch() { echo "${ANSWER:-y}" | bash "$S" switch "$@" > "$SIM/out" 2>&1; }
GOOD='link=1000 Mbps full duplex uplink=[192.168.1.5/24 gateway 192.168.1.1 dns [192.168.1.1]] mac=a8:a1:59:00:00:01'

fresh healthy NOAGENT 'link=down uplink=[none] mac=x' "${GOOD}"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && up core-net-u && ! up core-net' "switch: clients on core-net-u once it reports a link and an address"
ok 'autostart core-net-u True && autostart core-net False' "switch: autostart moved to core-net-u"
switch; r=$?
ok '[ $r != 0 ] && on core-net-u && grep -q "running already" "$SIM/out"' "switch again: refused, nothing changed"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u' "rollback: clients back on core-net"
ok 'autostart core-net True && autostart core-net-u False' "rollback: autostart back on core-net"
rm -f "$SIM/status_n"; touch "$SIM/fail_assign"   # R4.2: attaching twice fails
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && grep -q "assigned to core-net-u already" "$SIM/out"' \
   "switch after rollback: existing NIC assignment reused"

fresh degraded 'FAILED: no uplink: igc: no supported Intel I225/I226 controller on the PCI bus'
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! up core-net-u && autostart core-net True && autostart core-net-u False' \
   "degraded unikernel: rolled back at once, autostart on core-net only"

fresh nolink 'link=down uplink=[none] mac=x'
LQ_MIRAGE_NET_WAIT=2 switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && grep -q "after 2s" "$SIM/out"' "no link in time: rolled back"

fresh attach "${GOOD}"
touch "$SIM/fail_attach_vault"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! up core-net-u' "a client that will not attach: rolled back"

fresh nostart "${GOOD}"
touch "$SIM/fail_start_core-net-u"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net' "core-net-u does not start: rolled back"

fresh declined "${GOOD}"
ANSWER=n switch; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && ! grep -q -- "--set" "$SIM/log" 2>/dev/null' "answer n: nothing changed"

fresh noclients "${GOOD}"
echo "" > "$SIM/netvm/core-fw"; echo "" > "$SIM/netvm/vault"
switch; r=$?
ok '[ $r != 0 ] && grep -q "nothing to switch" "$SIM/out" && up core-net' "no clients: refused"

fresh crash 'link=down uplink=[none] mac=x' "${GOOD}"
echo core-net-u > "$SIM/crash_on_sleep"   # stops while switch waits for its link
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! up core-net-u && ! grep -q "autostart core-net-u" "$SIM/log"' \
   "core-net-u stops while switch waits: rolled back, not restarted behind our back"

fresh interrupt 'link=down uplink=[none] mac=x' "${GOOD}"
touch "$SIM/interrupt_on_sleep"   # Ctrl-C while switch waits for the link
switch; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && ! up core-net-u && grep -q "interrupted" "$SIM/out"' \
   "switch interrupted while waiting: rolled back"
ok 'autostart core-net True && autostart core-net-u False' "switch interrupted: autostart on core-net only"

fresh status "${GOOD}"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && grep -q "not running" "$SIM/out"' "status: a halted core-net-u is not started"

fresh check "${GOOD}"
bash "$S" check > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "8086:125c, supported" "$SIM/out"' "check: finds and accepts the I226-V"

# install, from a "build qube" directory (the fake qvm-run runs locally)
fresh install "${GOOD}"
K="$SIM/build"; mkdir -p "$K"
{ head -c 514 /dev/zero; printf 'HdrS'; head -c 506 /dev/zero; } > "$K/vmlinuz"
{ printf '\177ELF'; head -c 4092 /dev/urandom; } > "$K/initramfs"
head -c 8192 /dev/urandom > "$K/modules.img"
(cd "$K" && sha256sum vmlinuz initramfs modules.img > SHA256SUMS)
# a hostile build qube's extra line: escape sequences that must not reach dom0's terminal
printf '%064d  \033]0;owned\007\033[2Jvmlinuz\n' 0 >> "$K/SHA256SUMS"
export TMPDIR="$SIM/tmp"; mkdir -p "$TMPDIR"   # where install keeps its copies
empty() { [ -z "$(ls -A "$TMPDIR")" ]; }
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && cmp -s "$K/initramfs" "$SIM/kdir/initramfs" && [ "$(cat "$SIM/prefs/core-net-u/kernel")" = mirage-net ] && empty' \
   "install: files checked and installed, qube updated, copies removed"
ok '! grep -q "$(printf "\033")" "$SIM/out"' "install: no escape sequence from SHA256SUMS reaches the terminal"
echo "--ipv4=192.168.1.10/24 --ipv4-gw=192.168.1.1" > "$SIM/prefs/core-net-u/kernelopts"
echo True > "$SIM/prefs/core-net-u/autostart"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q -- "--ipv4=192.168.1.10/24" "$SIM/prefs/core-net-u/kernelopts" && autostart core-net-u True' \
   "install again: kernelopts (a static address) and autostart kept"
LQ_MIRAGE_NET_KERNELOPTS='--logs=*:debug' bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "--logs=*:debug" ]' \
   "install with LQ_MIRAGE_NET_KERNELOPTS: kernelopts replaced"
LQ_MIRAGE_NET_MAXFILE=4096 bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -qE "modules.img: (checksum does not match|could not copy)" "$SIM/out" && empty' \
   "install: a file over the size cap is refused, copies removed"
head -c 100 /dev/urandom >> "$K/modules.img"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "modules.img: checksum does not match" "$SIM/out" && empty' \
   "install: a damaged copy is refused, copies removed"
unset TMPDIR

echo "SUMMARY ${passes} passed, ${fails} failed"
exit $((fails > 0))
