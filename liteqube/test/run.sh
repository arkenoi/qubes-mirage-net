#!/bin/bash
# lq-mirage-net.sh against fake dom0 tools (./fake), in a scratch state
# directory: install, check, and the switch/rollback logic that decides
# whether client qubes keep a network, without a dom0. One PASS/FAIL line per
# check; exit 1 if any failed.
set -uo pipefail
T="$(dirname "$(realpath "$0")")"
S=${LQ_SCRIPT:-$T/../lq-mirage-net.sh}   # LQ_SCRIPT: another version, for negative controls
. "$(dirname "$(realpath "$0")")/../../scripts/workdir.sh"  # W
mkdir -p "$W/bin"
for c in qvm-check qvm-ls qvm-create qvm-prefs qvm-start qvm-shutdown qvm-pci qvm-run qvm-features qubes-prefs \
         lspci sudo xl sleep systemctl qubes-policy-lint qvm-kill qvm-remove qvm-tags qvm-copy-to-vm setsid notify-send timeout python3; do
    ln -sf "$T/fake" "$W/bin/$c"
done
export PATH="$W/bin:$PATH"
# try starts watchers in sessions of their own: none outlives this run
reap() {
    local f p
    for f in "$W"/*/lqstate/watch.log "$W"/*/lqstate/watch.log.1; do
        [ -e "$f" ] || continue
        for p in $(sed -n 's/.* (pid \([0-9]*\))$/\1/p' "$f"); do
            tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | grep -q " watch " && kill "$p" 2>/dev/null
        done
    done
    return 0
}
trap 'r=$?; reap; leave_workdir $r' EXIT
passes=0 fails=0
ok() {  # condition, name
    if eval "$1"; then echo "PASS $2"; passes=$((passes + 1)); else echo "FAIL $2 [$1]"; fails=$((fails + 1)); fi
}
# late QUESTION COMMAND...: in the background, once the script's output has
# QUESTION, does COMMAND, then answers y into $W/late, the script's stdin
late() {
    local q=$1 i; shift; : > "$SIM/out"
    { exec 3> "$W/late"; for i in {1..50}; do ! grep -q "$q" "$SIM/out" || break; /usr/bin/sleep 0.1; done; "$@"; echo y >&3; } &
}
rm -f "$W/late"; mkfifo "$W/late"

# core-net running with two clients, core-fw (running) and vault (halted),
# and the I226-V and the WiFi card assigned; core-net-u created but stopped.
# The I226-V is at 57:00.0, behind the bridge at 00:1c.4 (as on a NUC 14).
# R43=1: dom0's qvm-pci is R4.3's.
fresh() {
    export SIM="$W/$1"
    rm -rf "$SIM"; mkdir -p "$SIM/vms" "$SIM/netvm" "$SIM/running" "$SIM/prefs"
    for v in core-net core-net-u core-fw vault core-tor; do touch "$SIM/vms/$v"; done
    echo core-net > "$SIM/netvm/core-fw"; echo core-net > "$SIM/netvm/vault"
    touch "$SIM/running/core-net" "$SIM/running/core-fw"
    local d=$SIM/sys/bus/pci/devices nic=dom0_57_00.0
    mkdir -p "$d/0000:00:1c.4" "$d/0000:57:00.0/link" "$d/0000:00:14.3"; echo 87 > "$d/0000:00:1c.4/secondary_bus_number"
    echo 1 > "$d/0000:57:00.0/link/l1_2_aspm"   # dom0 Linux's per-link ASPM control: L1.2 on
    if [ "${R43:-}" = 1 ]; then touch "$SIM/r43"; nic=dom0_00_1c.4-00_00.0; fi
    echo "core-net|no-strict-reset=True" > "$SIM/assign_${nic}"
    echo "core-net|no-strict-reset=True" > "$SIM/assign_dom0_00_14.3"
    export LQ_MIRAGE_NET_STATE="$SIM/lqstate" LQ_MIRAGE_NET_KDIR="$SIM/kdir" LQ_MIRAGE_NET_SYSFS="$SIM/sys"
    export LQ_MIRAGE_NET_POLICY_DIR="$SIM/policy.d" LQ_MIRAGE_NET_LOGDIR="$SIM/logs" LQ_MIRAGE_NET_SYSTEMD_DIR="$SIM/systemd"
    mkdir -p "$SIM/policy.d" "$SIM/logs" "$SIM/prefs/default-dvm"
    echo True > "$SIM/prefs/default-dvm/template_for_dispvms"   # the default disposable template
    # core-net-u's console: an earlier boot (with an error), then this one
    printf '%s\n' "Solo5: Bindings version v0.9.3" "2026-12-17T10:00:00-00:00: [ERROR] [netif] an earlier boot's" \
        "            |      ___|" "Solo5: Bindings version v0.9.3" "2026-12-17T11:00:00-00:00: [INFO] [igc] link up" \
        > "$SIM/logs/guest-core-net-u.log"
    shift
    printf '%s\n' "$@" > "$SIM/status"   # liteqube.NetStatus answers, one per call
}
on() { [ "$(cat "$SIM/netvm/core-fw")" = "$1" ] && [ "$(cat "$SIM/netvm/vault")" = "$1" ]; }
up() { [ -e "$SIM/running/$1" ]; }
autostart() { [ "$(cat "$SIM/prefs/$1/autostart" 2>/dev/null)" = "$2" ]; }
# in a session of its own, so that the fake's Ctrl-C reaches its process group only
switch() { echo "${ANSWER:-y}" | setsid -w bash "$S" switch "$@" > "$SIM/out" 2>&1; }
assigned() { grep -q "^qvm-pci .* core-net-u $1\$" "$SIM/log"; }   # assigned (or attached) to core-net-u
saved() { [ -e "$SIM/lqstate/clients" ]; }
# nothing was switched: not even tried
untouched() {
    on core-net && up core-net && ! up core-net-u && ! saved && [ ! -e "$SIM/lqstate/trial" ] &&
        ! grep -q "^qvm-shutdown\|^qvm-start\|^qvm-pci\|--set core-fw netvm\|--set vault netvm" "$SIM/log" 2>/dev/null
}
before() { [ "$(grep -n -m1 -F -- "$1" "$SIM/log" | cut -d: -f1)" -lt "$(grep -n -m1 -F -- "$2" "$SIM/log" | cut -d: -f1)" ]; }
# the same in the script's own output ($SIM/out), where run() echoes each command
outbefore() {
    local a b; a=$(grep -n -m1 -F -- "$1" "$SIM/out" | cut -d: -f1); b=$(grep -n -m1 -F -- "$2" "$SIM/out" | cut -d: -f1)
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
# written as FILE.new, then renamed into place: never a half-written *.policy
renamed() {
    grep -m1 -F -- "$1.new" "$SIM/out" | grep -q -- "^+ sudo install -m 0644 .* $SIM/policy.d/$1.new\$" &&
        outbefore "$1.new" "+ sudo mv -f $SIM/policy.d/$1.new $SIM/policy.d/$1"
}
# a rule in a policy file, whatever the spacing
rule() { sed 's/  */ /g' "$SIM/policy.d/$1" 2>/dev/null | grep -qxF -- "$2"; }
SWITCHED=30-lq-mirage-net-switched.policy
GOOD='link=1000 Mbps full duplex uplink=[192.168.1.5/24 gateway 192.168.1.1 dns [192.168.1.1]] mac=a8:a1:59:00:00:01'

if [ -n "${GUARD_ONLY:-}" ]; then
    . "$T/guard.sh"; echo "SUMMARY ${passes} passed, ${fails} failed"; exit $((fails > 0))
fi

fresh healthy NOAGENT 'link=down uplink=[none] mac=x' "${GOOD}"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && up core-net-u && ! up core-net' "switch: clients on core-net-u once it reports a link and an address"
ok 'autostart core-net-u True && autostart core-net False' "switch: autostart moved to core-net-u"
ok 'before "--set core-net autostart '"'False'"'" "--set core-net-u autostart '"'True'"'"' \
   "switch: core-net's autostart cleared before core-net-u's is set (never both)"
ok 'assigned dom0:57_00.0 && ! saved' "switch: the I226-V assigned by its R4.2 id; no rollback list left"
ok '! grep -qv "^/dev/null$" "$SIM/stdin"' "switch: qvm-run reads /dev/null, not the terminal"
ok 'rule $SWITCHED "liteqube.WifiRequestAP * core-tor core-net deny notify=no" && [ "$(grep -vc "^#" "$SIM/policy.d/$SWITCHED")" = 1 ] &&
    renamed $SWITCHED' \
   "switch: core-tor's liteqube.WifiRequestAP to core-net refused without a popup, not sent to core-net-u (written as .new, renamed into place)"
switch; r=$?
ok '[ $r != 0 ] && on core-net-u && grep -q "running already" "$SIM/out"' "switch again: refused, nothing changed"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q warning "$SIM/out"' "status while switched, with the switched policy: no warning"
cp "$SIM/policy.d/$SWITCHED" "$SIM/switched.saved"
printf '%s\n' "# an earlier version's" "liteqube.WifiRequestAP  *  core-tor  core-net  allow target=core-net-u" > "$SIM/policy.d/$SWITCHED"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "warning: .*$SWITCHED holds another rule than switch writes now" "$SIM/out"' \
   "status while switched by an earlier version (its rule sent the call to core-net-u): says so"
cp "$SIM/switched.saved" "$SIM/policy.d/$SWITCHED"
mv "$SIM/policy.d/$SWITCHED" "$SIM/switched.saved"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "warning: core-net-u stands in for core-net, but .*$SWITCHED is missing" "$SIM/out"' \
   "status while switched, the switched policy missing: says so"
bash "$S" check > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "warning: core-net-u stands in for core-net" "$SIM/out"' \
   "check while switched, the switched policy missing: says so"
echo False > "$SIM/prefs/core-net-u/autostart"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "warning: core-net-u stands in for core-net" "$SIM/out"' \
   "status, the switched policy missing, core-net-u running (no autostart) while core-net is not: says so"
echo True > "$SIM/prefs/core-net-u/autostart"
mv "$SIM/switched.saved" "$SIM/policy.d/$SWITCHED"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u && ! saved' "rollback: clients back on core-net"
ok 'outbefore "+ sudo rm -f $SIM/policy.d/$SWITCHED" "+ qvm-prefs --quiet --set core-fw netvm"' \
   "rollback: the switched policy removed first, before any client is moved"
ok 'autostart core-net True && autostart core-net-u False' "rollback: autostart back on core-net"
ok '[ ! -e "$SIM/policy.d/$SWITCHED" ]' "rollback: liteqube.WifiRequestAP goes to core-net again"
rm -f "$SIM/status_n"; touch "$SIM/fail_assign"   # R4.2: attaching twice fails
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && grep -q "assigned to core-net-u already" "$SIM/out"' \
   "switch after rollback: existing NIC assignment reused"

# autostart is changed last; either change failing rolls the switch back,
# and at no point do both qubes autostart
fresh autostart1 "${GOOD}"
touch "$SIM/fail_pref_core-net_autostart"
switch; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && ! up core-net-u && autostart core-net True && ! autostart core-net-u True &&
    grep -q "autostart of core-net not cleared" "$SIM/out" && ! saved' \
   "switch: core-net's autostart not cleared: rolled back, core-net-u never set to autostart"
fresh autostart2 "${GOOD}"
touch "$SIM/fail_pref_core-net-u_autostart"
switch; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && ! up core-net-u && autostart core-net True && ! autostart core-net-u True &&
    grep -q "autostart of core-net-u not set" "$SIM/out" && ! saved' \
   "switch: core-net-u's autostart not set: rolled back, core-net's set again"
fresh autostart3 "${GOOD}"
switch
touch "$SIM/fail_pref_core-net_autostart"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && saved && grep -q "core-net would not autostart" "$SIM/out"' \
   "rollback that cannot set core-net's autostart: clients back, says so, keeps the list"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && autostart core-net True && ! autostart core-net-u True && ! saved' \
   "then rollback again: autostart on core-net, list gone"

fresh degraded 'FAILED: no uplink: igc: no supported Intel I225/I226 controller on the PCI bus'
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! up core-net-u && autostart core-net True && autostart core-net-u False &&
    grep -q "rolling back" "$SIM/out"' "degraded unikernel: rolled back at once, autostart on core-net only"
ok '[ ! -e "$SIM/policy.d/$SWITCHED" ]' "failed switch: no switched policy"

fresh nolink 'link=down uplink=[none] mac=x'
LQ_MIRAGE_NET_WAIT=2 switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && grep -q "after 2s" "$SIM/out"' "no link in time: rolled back"

fresh attach "${GOOD}"
touch "$SIM/fail_attach_vault"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! up core-net-u && grep -q "rolling back" "$SIM/out"' \
   "a client that will not attach: rolled back"

fresh nostart "${GOOD}"
touch "$SIM/fail_start_core-net-u"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && grep -q "rolling back" "$SIM/out"' "core-net-u does not start: rolled back"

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
ok '[ $r = 1 ] && on core-net && up core-net && ! up core-net-u && ! grep -q "autostart core-net-u" "$SIM/log" &&
    grep -q "rolling back" "$SIM/out"' \
   "core-net-u stops while switch waits: rolled back, not restarted behind our back"

fresh interrupt 'link=down uplink=[none] mac=x' "${GOOD}"
touch "$SIM/interrupt_on_sleep"   # Ctrl-C while switch waits for the link
switch; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && ! up core-net-u && grep -q "interrupted" "$SIM/out"' \
   "switch interrupted while waiting: rolled back"
ok 'autostart core-net True && autostart core-net-u False' "switch interrupted: autostart on core-net only"

fresh intdone "${GOOD}"
touch "$SIM/interrupt_on_done"   # Ctrl-C at switch's last step, once the switched policy is written
switch; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && ! up core-net-u && grep -q "interrupted" "$SIM/out" &&
    grep -q "^qrexec policy $SIM/policy.d/$SWITCHED:" "$SIM/out" && [ ! -e "$SIM/policy.d/$SWITCHED" ] &&
    autostart core-net True && ! autostart core-net-u True && ! saved' \
   "switch interrupted after the switched policy is written: rolled back, the policy removed"

# the terminal (or a "| tee") goes while switch writes its policy: the
# writer ignores SIGPIPE, so the policy is still written and no temp file stays
fresh pipe "${GOOD}"
export TMPDIR="$SIM/tmp"; mkdir -p "$TMPDIR"
echo y | setsid -w bash "$S" switch 2> "$SIM/err" | sed '/--set core-net-u autostart/q' > "$SIM/out"
ok 'on core-net-u && rule $SWITCHED "liteqube.WifiRequestAP * core-tor core-net deny notify=no" &&
    [ -z "$(ls -A "$TMPDIR")" ] && ! saved' \
   "switch whose output pipe closes before its policy is written: switched, the policy written, no temp file left"
unset TMPDIR

fresh status "${GOOD}"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && grep -q "not running" "$SIM/out" && ! grep -q warning "$SIM/out"' \
   "status: a halted core-net-u is not started (and, not switched, no warning)"

fresh check "${GOOD}"
bash "$S" check > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "8086:125c, supported" "$SIM/out"' "check: finds and accepts the I226-V"

# Qubes R4.3: the NIC behind a bridge is dom0:00_1c.4-00_00.0 to qvm-pci,
# described "Network: ..."; it assigns only that id
R43=1 fresh r43 "${GOOD}"
bash "$S" check > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "candidate NIC(s): dom0:00_1c.4-00_00.0$" "$SIM/out" && grep -q "8086:125c, supported" "$SIM/out"' \
   "R4.3 check: finds the I226-V by its path id and accepts it"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && assigned dom0:00_1c.4-00_00.0 && grep -q "^qvm-pci assign --required" "$SIM/log"' \
   "R4.3 switch: the I226-V assigned (assign --required) by its path id"
bash "$S" rollback > /dev/null 2>&1; rm -f "$SIM/status_n"; touch "$SIM/fail_assign"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && grep -q "assigned to core-net-u already" "$SIM/out"' \
   "R4.3 switch after rollback: the assignment (listed with --assignments) reused"
R43=1 fresh r43old "${GOOD}"
switch dom0:57_00.0; r=$?
ok '[ $r = 0 ] && on core-net-u && assigned dom0:00_1c.4-00_00.0 && grep -q "is dom0:00_1c.4-00_00.0 for this" "$SIM/out"' \
   "R4.3 switch dom0:57_00.0 (the R4.2 id): taken as the path id"

fresh wifi "${GOOD}"
switch dom0:00_14.3; r=$?
ok '[ $r != 0 ] && on core-net && grep -q "8086:7af0, not an I225/I226" "$SIM/out" && ! saved' "switch to the WiFi card: refused"
fresh pcifail "${GOOD}"
touch "$SIM/fail_pci_list"
bash "$S" check > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "candidate NIC(s): (qvm-pci list failed)" "$SIM/out" && grep -q "qubes using core-net" "$SIM/out"' \
   "check with qvm-pci failing: says so and goes on"
switch; r=$?
ok '[ $r != 0 ] && grep -q "qvm-pci list failed" "$SIM/out" && on core-net' "switch with qvm-pci failing: says so, nothing changed"

# rollback: only what switch moved, and what uses core-net-u now
fresh userset "${GOOD}"
switch; r=$?
echo "" > "$SIM/netvm/vault"   # later, the user takes vault off the network
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$SIM/netvm/core-fw")" = core-net ] && [ -z "$(cat "$SIM/netvm/vault")" ]' \
   "rollback after a switch: a qube the user took off core-net-u stays off"
fresh killed "${GOOD}"
mkdir -p "$SIM/lqstate"; echo "core-fw vault" > "$SIM/lqstate/clients"; echo "" > "$SIM/netvm/core-fw"   # kill -9 after one disconnect
switch; r=$?
ok '[ $r != 0 ] && grep -q "did not finish" "$SIM/out" && [ -z "$(cat "$SIM/netvm/core-fw")" ]' \
   "switch after one killed half-way: refused, points to rollback"
echo dmz-vpn > "$SIM/netvm/vault"; touch "$SIM/vms/dmz-vpn"   # meanwhile the user moved vault
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$SIM/netvm/core-fw")" = core-net ] && [ "$(cat "$SIM/netvm/vault")" = dmz-vpn ] && ! saved' \
   "then rollback: the disconnected qube back on core-net, one moved elsewhere left alone, list gone"

fresh rbfail "${GOOD}"
switch; r=$?
touch "$SIM/fail_netvm_vault"   # vault cannot be moved back
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && saved && grep -q "vault" "$SIM/lqstate/clients" && grep -q "rollback again" "$SIM/out"' \
   "rollback that cannot move a qube back: says so, keeps the list"
rm -f "$SIM/fail_netvm_vault"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && ! saved' "then rollback again: done, list gone"

# signals: a closed terminal (script(1) killed: SIGHUP, and every write
# fails), and a second Ctrl-C while rolling back
if command -v script > /dev/null; then
    fresh hangup 'link=down uplink=[none] mac=x' "${GOOD}"
    touch "$SIM/hangup_on_sleep"
    { echo y; /usr/bin/sleep 20; } | script -qfec "bash '$S' switch" /dev/null > /dev/null 2>&1 &
    p=$!; for i in $(seq 100); do [ -e "$SIM/hangup_on_sleep" ] || break; /usr/bin/sleep 0.1; done
    for i in $(seq 200); do on core-net && up core-net && ! up core-net-u && autostart core-net True && ! saved && break; /usr/bin/sleep 0.1; done
    ok 'on core-net && up core-net && ! up core-net-u && autostart core-net True && ! saved' \
       "terminal closed while switch waits: rolled back all the same"
    wait $p 2> /dev/null
else
    echo "SKIP terminal closed while switch waits (no script(1))"
fi
# the output through a pipe whose reader goes after the first disconnect
# (a "| tee" whose terminal closed): rolled back, not killed by SIGPIPE
fresh pipe "${GOOD}"
{ echo y | setsid -w bash "$S" switch 2>&1; } |
    { while IFS= read -r l; do echo "$l" >> "$SIM/out"; case "$l" in *"--set core-fw netvm ") exit 0 ;; esac; done; }
ok 'on core-net && up core-net && ! up core-net-u && autostart core-net True && ! saved' \
   "switch whose output pipe breaks after the first disconnect: rolled back all the same"
fresh twice 'link=down uplink=[none] mac=x' "${GOOD}"
touch "$SIM/interrupt_on_sleep" "$SIM/interrupt_in_rollback"
switch; r=$?
ok '[ $r != 0 ] && on core-net && up core-net && ! up core-net-u && autostart core-net True && ! saved' \
   "a second Ctrl-C while rolling back: the rollback goes on to the end"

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
ok '[ "$(cat "$SIM/prefs/core-net-u/memory")" = 48 ] && [ "$(cat "$SIM/prefs/core-net-u/stubdom_mem")" = 96 ] &&
    grep -q "(HVM, 48 MB, stubdomain 96 MiB," "$SIM/out"' \
   "install: an existing qube set to 48 MB and a 96 MiB stubdomain, and says so"
ok '[ "$(cat "$SIM/lqstate/build-qube")" = buildqube ]' "install: remembers the build qube (report sends there by default)"
ok '! grep -q "$(printf "\033")" "$SIM/out"' "install: no escape sequence from SHA256SUMS reaches the terminal"
P=30-lq-mirage-net.policy
ok 'rule $P "liteqube.SignalWifi * core-net-u dom0 allow" && rule $P "liteqube.Error * core-net-u dom0 allow" &&
    rule $P "liteqube.TorSetAP * core-net-u core-tor allow autostart=no" &&
    rule $P "liteqube.TorSetAP * core-net-u @adminvm deny notify=no" && rule $P "liteqube.TorSetAP * core-net-u @anyvm deny notify=no" &&
    [ "$(grep -vc "^#" "$SIM/policy.d/$P")" = 5 ] && cmp -s "$SIM/linted" "$SIM/policy.d/$P" && [ ! -e "$SIM/policy.d/$P.new" ] &&
    renamed $P' \
   "install: qrexec policy for the notifications (SignalWifi, Error to dom0; TorSetAP to core-tor only, dom0 included), linted, renamed into place"
rm -f "$SIM/vms/core-tor"; touch "$SIM/fail_lint"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "not written: the one there stays in force" "$SIM/out" && rule $P "liteqube.TorSetAP * core-net-u core-tor allow autostart=no"' \
   "install: a policy qubes-policy-lint refuses is not written (the old one stays, and it says so)"
mv "$SIM/policy.d/$P" "$SIM/policy.saved"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "not written: dom0 will refuse core-net-u.s notifications, each refusal with a popup" "$SIM/out" && [ ! -e "$SIM/policy.d/$P" ]' \
   "install with no policy yet, and the new one refused: says that dom0 will refuse the notifications"
mv "$SIM/policy.saved" "$SIM/policy.d/$P"
rm -f "$SIM/fail_lint"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "allow autostart" "$SIM/policy.d/$P" && rule $P "liteqube.TorSetAP * core-net-u @anyvm deny notify=no"' \
   "install without core-tor: TorSetAP denied, without a popup"
touch "$SIM/vms/core-tor"
# switched by an earlier version, whose rule sent the call to core-net-u
printf '%s\n' "# an earlier version's" "liteqube.WifiRequestAP  *  core-tor  core-net  allow target=core-net-u" > "$SIM/policy.d/$SWITCHED"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && rule $SWITCHED "liteqube.WifiRequestAP * core-tor core-net deny notify=no" && [ "$(grep -vc "^#" "$SIM/policy.d/$SWITCHED")" = 1 ]' \
   "install while switched by an earlier version: the switched policy rewritten as switch writes it now"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^qrexec policy $SIM/policy.d/$P:" "$SIM/out" && ! grep -q "^qrexec policy $SIM/policy.d/$SWITCHED:" "$SIM/out"' \
   "install again while switched: the switched policy, already current, left as it is"
rm -f "$SIM/policy.d/$SWITCHED"
echo "--ipv4=192.168.1.10/24 --ipv4-gw=192.168.1.1" > "$SIM/prefs/core-net-u/kernelopts"
echo True > "$SIM/prefs/core-net-u/autostart"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q -- "--ipv4=192.168.1.10/24" "$SIM/prefs/core-net-u/kernelopts" && autostart core-net-u True' \
   "install again: kernelopts (a static address) and autostart kept"
LQ_MIRAGE_NET_KERNELOPTS= bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q -- "--ipv4=192.168.1.10/24" "$SIM/prefs/core-net-u/kernelopts"' \
   "install with LQ_MIRAGE_NET_KERNELOPTS empty: kernelopts kept"
LQ_MIRAGE_NET_KERNELOPTS='--logs=*:debug' bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "--logs=*:debug" ] && grep -q "skip-update" "$SIM/log"' \
   "install with LQ_MIRAGE_NET_KERNELOPTS=--logs=*:debug (no space: qvm-prefs needs --): replaced, install finished"
echo "--logs=*:info --net-name=old --ipv4=192.168.1.10/24 --net=x --net-name other" > "$SIM/prefs/core-net-u/kernelopts"
LQ_MIRAGE_NET_NAME=eth0 bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "--logs=*:info --ipv4=192.168.1.10/24 --net-name=eth0" ] &&
    ! grep -q "no --net-name" "$SIM/out"' \
   "install with LQ_MIRAGE_NET_NAME=eth0: --net-name=eth0 in place of the kernelopts' own (--net=x, a prefix Cmdliner takes, included)"
echo "--logs=*:info --net-n=eth0" > "$SIM/prefs/core-net-u/kernelopts"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "--logs=*:info --net-n=eth0" ] && ! grep -q "no --net-name" "$SIM/out"' \
   "install again, kernelopts with --net-n=eth0: kept, taken as a --net-name"
LQ_MIRAGE_NET_NAME='my net' bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "LQ_MIRAGE_NET_NAME my net: 1 to 31" "$SIM/out" && grep -q -- "--net-n=eth0" "$SIM/prefs/core-net-u/kernelopts"' \
   "install with LQ_MIRAGE_NET_NAME='my net': refused, nothing changed"
for n in . ..; do
    LQ_MIRAGE_NET_NAME=$n bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
    ok '[ $r != 0 ] && grep -q "LQ_MIRAGE_NET_NAME $n:" "$SIM/out" && grep -q -- "--net-n=eth0" "$SIM/prefs/core-net-u/kernelopts"' \
       "install with LQ_MIRAGE_NET_NAME=$n, no name for the directory core-tor makes of it: refused, nothing changed"
done
LQ_MIRAGE_NET_NAME=$'eth0\033]0;owned\007\033[2J\177\x9b31m\xc2\x9b32m' bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "LQ_MIRAGE_NET_NAME eth0" "$SIM/out" && ! LC_ALL=C grep -q "[^[:print:]]" "$SIM/out"' \
   "install with an LQ_MIRAGE_NET_NAME holding control bytes (ESC, BEL, DEL, C1 raw and in UTF-8, as a hostile core-tor could give): refused, shown in printable ASCII only"
LC_ALL=en_US.UTF-8 LQ_MIRAGE_NET_TOR=core-tér bash "$S" check > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "not a qube name" "$SIM/out"' \
   "LQ_MIRAGE_NET_TOR=core-tér in an en_US.UTF-8 locale: not a qube name"
rm -f "$SIM/vms/core-net-u"; rm -rf "$SIM/prefs/core-net-u"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ -e "$SIM/vms/core-net-u" ] && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "--logs=*:info" ] && [ "$(cat "$SIM/prefs/core-net-u/virt_mode")" = hvm ] &&
    grep -q "no --net-name: core-net-u sends core-tor no liteqube.TorSetAP" "$SIM/out"' \
   "install with no core-net-u: created (HVM, default kernelopts; no --net-name, says so)"
ok '[ "$(cat "$SIM/prefs/core-net-u/memory")" = 48 ] && [ "$(cat "$SIM/prefs/core-net-u/stubdom_mem")" = 96 ]' \
   "install with no core-net-u: created with 48 MB and a 96 MiB stubdomain"
LQ_MIRAGE_NET_MEM=64 LQ_MIRAGE_NET_STUBDOM_MEM=128 bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$SIM/prefs/core-net-u/memory")" = 64 ] && [ "$(cat "$SIM/prefs/core-net-u/stubdom_mem")" = 128 ]' \
   "install with LQ_MIRAGE_NET_MEM=64 LQ_MIRAGE_NET_STUBDOM_MEM=128: those"
LQ_MIRAGE_NET_STUBDOM_MEM=default bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ ! -e "$SIM/prefs/core-net-u/stubdom_mem" ] && grep -q "^qvm-prefs --default core-net-u stubdom_mem$" "$SIM/log"' \
   "install with LQ_MIRAGE_NET_STUBDOM_MEM=default: stubdom_mem reset to Qubes' default (libxl's 128)"
for v in 32 2000 96M; do
  LQ_MIRAGE_NET_STUBDOM_MEM=$v bash "$S" status > "$SIM/out" 2>&1; r=$?
  ok '[ $r != 0 ] && grep -q "LQ_MIRAGE_NET_STUBDOM_MEM=.*: MiB (64 to 1024) or default" "$SIM/out"' \
     "LQ_MIRAGE_NET_STUBDOM_MEM='$v': refused"
done
rm -f "$SIM/vms/core-net-u"; rm -rf "$SIM/prefs/core-net-u"
LQ_MIRAGE_NET_NAME=eth0 bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ -e "$SIM/vms/core-net-u" ] && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "--logs=*:info --net-name=eth0" ]' \
   "install with no core-net-u and LQ_MIRAGE_NET_NAME=eth0: created with --net-name=eth0"
LQ_MIRAGE_NET_MAXFILE=4096 bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -qE "modules.img: (checksum does not match|could not copy)" "$SIM/out" && empty' \
   "install: a file over the size cap is refused, copies removed"
head -c 100 /dev/urandom >> "$K/modules.img"
bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "modules.img: checksum does not match" "$SIM/out" && empty' \
   "install: a damaged copy is refused, copies removed"
# the build qube sends nothing, and qrexec-client holds the pipe
gone() { local i; for i in {1..10}; do kill -0 "$1" 2>/dev/null || return 0; /usr/bin/sleep 0.1; done; return 1; }
touch "$SIM/copy_hangs"; t=$SECONDS
setsid -w bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && [ $((SECONDS - t)) -lt 15 ] && grep -q "vmlinuz: could not copy it from buildqube" "$SIM/out" && empty && gone "$(cat "$SIM/client")"' \
   "install: a build qube that sends nothing: given up after ten minutes, nothing of the copy left running"
rm -f "$SIM/copy_hangs" "$SIM/client"; touch "$SIM/interrupt_in_copy"; t=$SECONDS
setsid -w bash "$S" install buildqube "$K" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && [ $((SECONDS - t)) -lt 15 ] && empty && gone "$(cat "$SIM/client")"' \
   "install: Ctrl-C while the build qube sends nothing: ended at once, and the copy too"
unset TMPDIR

# try: a trial that rolls back by itself unless kept; keep, extend, test, report
trial() { echo "${ANSWER:-y}" | setsid -w bash "$S" try "$@" > "$SIM/out" 2>&1; }
marker() { [ -e "$SIM/lqstate/trial" ]; }
field() { sed -n "s/^$1=//p" "$SIM/lqstate/trial" 2>/dev/null; }
alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }
# until CONDITION holds, at most SECONDS
waitfor() { local i; for i in $(seq $(( $2 * 10 ))); do eval "$1" && return 0; /usr/bin/sleep 0.1; done; eval "$1"; }
everset() { grep -q -- "--set $1 autostart '$2'" "$SIM/log"; }   # autostart of $1 was ever set to $2
reports() { ls -d "$SIM"/lqstate/reports/*-"$1"-* 2>/dev/null | head -n 1; }
pidof_watch() { sed -n 's/.* (pid \([0-9]*\))$/\1/p' "$SIM/lqstate/watch.log" | head -n 1; }

fresh try1 "${GOOD}"
LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(field watcher)
ok '[ $r = 0 ] && on core-net-u && up core-net-u && ! up core-net && marker && alive "$w"' \
   "try: clients on core-net-u, a trial under way, its watcher running"
ok '! grep -q -- " autostart '"'"'" "$SIM/log"' "try: autostart left as it was (after a restart, dom0 autostarts core-net)"
ok 'grep -q "^PASS status: link=1000" "$SIM/out" && grep -q "^PASS probe: www.qubes-os.org resolved" "$SIM/out" &&
    grep -q "^PASS probe: HTTPS GET" "$SIM/out" && grep -q "^PASS console: no error line since core-net-u booted" "$SIM/out" &&
    grep -q "^test: [0-9]* pass, 0 warn, 0 fail" "$SIM/out"' \
   "try: test passes: status, the console since this boot only (an earlier boot's error not counted), the probe"
ok 'awk '"'"'/^qvm-create --class DispVM --template default-dvm --label red --property netvm= --property auto_cleanup=True lq-mirage-net-probe$/ { c = NR }
         /^qvm-start lq-mirage-net-probe$/ { if (c && !s) s = NR }
         /^qvm-prefs --set lq-mirage-net-probe netvm .core-net-u.$/ { if (s && !n) n = NR }
         /^qvm-run --no-autostart .* lq-mirage-net-probe bash -s$/ { if (n && !q) q = NR }
         END { exit !(c && s && n && q) }'"'"' "$SIM/log" &&
    [ ! -e "$SIM/vms/lq-mirage-net-probe" ] && grep -q "getent ahostsv4" "$SIM/probe_in.0" && grep -q "^h=.www.qubes-os.org.;" "$SIM/probe_in.0"' \
   "try: the probe is a disposable of default_dispvm made with no netvm, started, then connected straight to core-net-u (a Linux netfront), run with no autostart, removed after"
ok 'rule $SWITCHED "liteqube.WifiRequestAP * core-tor core-net deny notify=no" && ! saved && cmp -s "$S" "$SIM/lqstate/lq-mirage-net.sh"' \
   "try: switched policy written, no rollback list left, the watcher runs from a copy of the script"
ok '[ -e "$SIM/systemd/lq-mirage-net-suspend.service" ] && grep -q "^systemctl enable lq-mirage-net-suspend.service$" "$SIM/log"' \
   "try: the suspend hook written and enabled (a suspend during the trial rolls back)"
ok 'outbefore "watcher pid" "+ qvm-prefs --quiet --set core-fw netvm"' "try: the watcher runs before the first client is disconnected"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^trial since .*back to core-net at about .* unless: .* keep" "$SIM/out" && ! grep -q warning "$SIM/out"' \
   "status during a trial: says when it rolls back, no warning"
bash "$S" switch < /dev/null > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "a trial is under way" "$SIM/out" && on core-net-u' "switch during a trial: refused"
bash "$S" keep > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! marker && autostart core-net False && autostart core-net-u True && on core-net-u &&
    before "--set core-net autostart '"'False'"'" "--set core-net-u autostart '"'True'"'"' \
   "keep: autostart moved (core-net's cleared first), the trial over"
ok '[ -e "$SIM/systemd/lq-mirage-net-suspend.service" ] && grep -q "^systemctl enable lq-mirage-net-suspend.service$" "$SIM/log" &&
    grep -q "^suspend: core-net-u is halted before dom0 suspends and started again on resume" "$SIM/out"' \
   "keep: the suspend hook written and enabled (again)"
ok 'waitfor "! alive $w" 10 && grep -q "is over (kept or rolled back)" "$SIM/lqstate/watch.log" && on core-net-u && up core-net-u' \
   "keep: the watcher ends by itself, rolling nothing back"
bash "$S" keep > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "no trial is under way" "$SIM/out"' "keep with no trial: refused"
echo y | setsid -w bash "$S" try > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "running already" "$SIM/out" && on core-net-u' "try while switched for good: refused"

fresh expire "${GOOD}"
LQ_MIRAGE_NET_TRIAL=2s LQ_MIRAGE_NET_PROBE=none trial; r=$?; w=$(field watcher)
ok '[ $r = 0 ] && grep -q "^SKIP probe: LQ_MIRAGE_NET_PROBE=none" "$SIM/out"' "try with LQ_MIRAGE_NET_PROBE=none: no probe, says so"
ok 'waitfor "! marker && on core-net && up core-net && ! up core-net-u" 20' "try not kept: the watcher rolls back once its time is up"
ok '! everset core-net-u True && autostart core-net True && grep -q "not kept in time: rolling back" "$SIM/lqstate/watch.log" && waitfor "! alive $w" 10 &&
    grep -q "^notify-send lq-mirage-net The trial of core-net-u was not kept" "$SIM/log"' \
   "expired trial: core-net-u never set to autostart; the watcher logs it, tells the desktop, and ends"
d=$(reports expired)
ok '[ -n "$d" ] && grep -q "^link=1000" "$d/netstatus.txt" && grep -q "link up" "$d/console.log" && ! grep -q "earlier boot" "$d/console.log" &&
    grep -q "^token=" "$d/info.txt"' \
   "expired trial: NetStatus, this boot's console and the trial saved before the rollback"

fresh extend "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher)
bash "$S" extend 2s > /dev/null 2>&1; r1=$?
bash "$S" extend 1h > "$SIM/out" 2>&1; r2=$?
/usr/bin/sleep 4
ok '[ $r1 = 0 ] && [ $r2 = 0 ] && marker && on core-net-u && alive "$w" && grep -q "(in about 60 min)" "$SIM/out"' "extend 2s, then 1h: still a trial 4 s later"
bash "$S" extend 2s > /dev/null 2>&1
ok 'waitfor "! marker && on core-net && up core-net" 20' "extend 2s: rolled back once that is up"
bash "$S" extend 1h > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "no trial is under way" "$SIM/out"' "extend with no trial: refused"

fresh rewatch "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher); kill "$w"; waitfor "! alive $w" 5
bash "$S" status > "$SIM/out" 2>&1
ok 'grep -q "watcher (pid $w) is not running: nothing rolls back by itself" "$SIM/out"' "status with the watcher gone: says nothing will roll back"
bash "$S" extend 2s > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "a new watcher" "$SIM/out" && waitfor "! marker && on core-net" 20' "extend with the watcher gone: a new one, which rolls back in time"

fresh stale "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; t1=$(field token)
bash "$S" rollback > /dev/null 2>&1
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
timeout 20 bash "$SIM/lqstate/lq-mirage-net.sh" watch "$t1" > "$SIM/out" 2>&1   # the first trial's watcher, late
ok 'grep -q "is over" "$SIM/out" && marker && on core-net-u && [ -n "$t1" ] && [ "$(field token)" != "$t1" ]' \
   "a watcher of an earlier trial: rolls nothing back"
bash "$S" rollback > /dev/null 2>&1

fresh nowatch "${GOOD}"
touch "$SIM/fail_setsid"
trial; r=$?
ok '[ $r != 0 ] && grep -q "watcher did not start: nothing switched" "$SIM/out" && on core-net && up core-net && ! up core-net-u &&
    ! marker && ! grep -q -- "netvm" "$SIM/log"' \
   "try whose watcher cannot start: nothing switched"

fresh tfail "${GOOD}"
printf '%s\n' "dns none" "tcp failed" > "$SIM/probe_answer"
LQ_MIRAGE_NET_TRIAL=1h trial; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL probe: www.qubes-os.org: dns none, tcp failed" "$SIM/out" && grep -q "a test failed: rolling back" "$SIM/out" &&
    on core-net && up core-net && ! up core-net-u && ! marker && [ -n "$(reports test-failed)" ] &&
    [ ! -e "$SIM/vms/lq-mirage-net-probe" ] && ! everset core-net-u True' \
   "try whose probe cannot connect: rolled back at once, evidence saved, probe gone"

fresh tstay "${GOOD}"
printf '%s\n' "dns 1.2.3.4" "tcp ok after 0 retries" "https 000 30.001s" > "$SIM/probe_answer"
LQ_MIRAGE_NET_ON_FAIL=stay LQ_MIRAGE_NET_TRIAL=1h trial; r=$?
ok '[ $r = 0 ] && grep -q "^FAIL probe: HTTPS GET .*: 000 30.001s (TCP connects but data does not pass" "$SIM/out" && marker && on core-net-u' \
   "try with LQ_MIRAGE_NET_ON_FAIL=stay, HTTPS failing after TCP connects: a FAIL, the trial goes on"
echo "2026-12-17T11:00:05-00:00: [ERROR] [netif] Callback FAILED" >> "$SIM/logs/guest-core-net-u.log"
printf '%s\n' "(XEN) [VT-D]DMAR:[DMA Read] Request device [0000:57:00.0] fault addr 1000" \
    "(XEN) [VT-D]d3:PCIe: map 0000:57:00.0" "(XEN) [VT-D]DMAR:[DMA Read] Request device [0000:57:00.0] fault addr 7f3e2000" \
    "(XEN) [VT-D]DMAR:[DMA Read] Request device [0000:00:14.3] fault addr 1000" > "$SIM/xl_dmesg"
# the line there before the trial (fault addr 1000, twice; the ring has dropped one since)
printf '%s\n' "(XEN) [VT-D]DMAR:[DMA Read] Request device [0000:57:00.0] fault addr 1000" \
    "(XEN) [VT-D]DMAR:[DMA Read] Request device [0000:57:00.0] fault addr 1000" > "$SIM/lqstate/faults-at-start"
rm -f "$SIM/status_n"; echo "${GOOD} rx_errors=0 bad_checksum=3 tx_stalls=2 tx_restarts=1 client_tx_null=0 async_errors=0 mem_free=19% rx_oom_drops=4 client_oom_drops=7 notify=off" > "$SIM/status"
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL console: 1 error line(s) since core-net-u booted" "$SIM/out" && grep -q "Callback FAILED" "$SIM/out" &&
    ! grep -q "earlier boot" "$SIM/out"' \
   "test: an error line on the console since this boot: FAIL (an earlier boot's not counted)"
ok 'grep -q "^FAIL iommu: 1 DMA fault line(s) for 0000:57:00.0 in xl dmesg since the trial started" "$SIM/out" && grep -q "fault addr 7f3e2000" "$SIM/out"' \
   "test: a new DMA fault for the NIC: FAIL (not another device's, nor iommu=debug's map line, nor one there at the start that the ring has since dropped)"
ok 'grep -q "^WARN counter bad_checksum=3" "$SIM/out" && grep -q "^WARN counter tx_stalls=2 " "$SIM/out" &&
    grep -q "^WARN counter tx_restarts=1 " "$SIM/out" && grep -q "^WARN counter mem_free=19%" "$SIM/out" &&
    grep -q "^WARN counter rx_oom_drops=4 " "$SIM/out" && grep -q "^WARN counter client_oom_drops=7 " "$SIM/out" && ! grep -q "counter client_tx_null" "$SIM/out"' \
   "test: counters that should stay 0, and low memory: WARN; zero ones not shown"
bash "$S" rollback > /dev/null 2>&1
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL running: core-net-u is not running" "$SIM/out" && ! up core-net-u && [ ! -e "$SIM/vms/lq-mirage-net-probe" ]' \
   "test with core-net-u halted: FAIL, and no probe (whose start would start core-net-u)"

fresh reboot "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher); kill "$w"
sed -i 's/^boot_id=.*/boot_id=00000000-0000-0000-0000-000000000000/' "$SIM/lqstate/trial"
rm -f "$SIM/running/core-net-u"; touch "$SIM/running/core-net"   # after a restart: core-net autostarted
bash "$S" status > "$SIM/out" 2>&1; r1=$?
bash "$S" keep > "$SIM/out2" 2>&1; r2=$?
ok '[ $r1 = 0 ] && grep -q "was under way when dom0 last restarted" "$SIM/out" && [ $r2 != 0 ] && grep -q "dom0 restarted during the trial" "$SIM/out2" &&
    ! grep -q "core-net-u is running" "$SIM/out"' \
   "after a restart of dom0 mid-trial: status says to roll back, keep refused"
touch "$SIM/running/core-net-u"   # an autostarting qube on fw-net started it
bash "$S" status > "$SIM/out" 2>&1
ok 'grep -q "warning: core-net-u is running (started as some qube.s netvm), with no watcher and no time limit" "$SIM/out"' \
   "after such a restart with core-net-u started as a netvm: status says it runs with no watcher and no time limit"
rm -f "$SIM/running/core-net-u"
echo y | setsid -w bash "$S" try > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "was under way when dom0 restarted" "$SIM/out"' "try after such a restart: refused until rollback"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && ! marker && [ -n "$(reports rollback)" ]' "then rollback: clients back on core-net, the trial cleared, evidence saved"

fresh kill "${GOOD}"
LQ_MIRAGE_NET_KILL_TEST=1 LQ_MIRAGE_NET_TRIAL=1h trial; r=$?
ok '[ $r = 0 ] && grep -q "^PASS kill: core-net-u answers after a client was killed while sending (flood to 10.138.0.1)" "$SIM/out" &&
    grep -q "^qvm-kill lq-mirage-net-probe" "$SIM/log" && grep -q "/dev/udp/" "$SIM/probe_in.1" && [ ! -e "$SIM/vms/lq-mirage-net-probe" ]' \
   "try with LQ_MIRAGE_NET_KILL_TEST=1: the probe killed while sending UDP to its gateway; core-net-u still answers"
bash "$S" rollback > /dev/null 2>&1

fresh skips "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
echo "" > "$SIM/default_dispvm"
bash "$S" test > "$SIM/out" 2>&1; r1=$?
echo whonix-ws-dvm > "$SIM/default_dispvm"; echo anon-vm > "$SIM/tags_whonix-ws-dvm"
bash "$S" test > "$SIM/out2" 2>&1; r2=$?
ok '[ $r1 = 0 ] && grep -q "^SKIP probe: no default disposable template" "$SIM/out" && [ $r2 = 0 ] &&
    grep -q "^SKIP probe: whonix-ws-dvm is a Whonix workstation" "$SIM/out2"' \
   "test with no default disposable template, or a Whonix one: no probe, says why"
mkdir -p "$SIM/prefs/ws-dvm2"; echo True > "$SIM/prefs/ws-dvm2/template_for_dispvms"; echo whonix-workstation-17 > "$SIM/prefs/ws-dvm2/template"
LQ_MIRAGE_NET_PROBE=ws-dvm2 bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^SKIP probe: ws-dvm2 is a Whonix workstation" "$SIM/out"' "a Whonix disposable template with no anon-vm tag (told by its template): no probe"
mkdir -p "$SIM/prefs/ws-dvm3"; echo True > "$SIM/prefs/ws-dvm3/template_for_dispvms"; { echo anon-vm; seq 100000; } > "$SIM/tags_ws-dvm3"
LQ_MIRAGE_NET_PROBE=ws-dvm3 bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^SKIP probe: ws-dvm3 is a Whonix workstation" "$SIM/out"' "one with that tag before thousands of others: no probe"
touch "$SIM/vms/lq-mirage-net-probe"; echo "" > "$SIM/netvm/lq-mirage-net-probe"; rm -f "$SIM/default_dispvm"
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL probe: lq-mirage-net-probe exists already, not as this script" "$SIM/out" && [ -e "$SIM/vms/lq-mirage-net-probe" ]' \
   "test with a qube of the probe's name that is not this script's: left alone, a FAIL"
bash "$S" rollback > /dev/null 2>&1
ok '[ -e "$SIM/vms/lq-mirage-net-probe" ] && on core-net' "rollback: leaves that qube alone too"

fresh tryint 'link=down uplink=[none] mac=x' "${GOOD}"
touch "$SIM/interrupt_on_sleep"
LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(pidof_watch)
ok '[ $r != 0 ] && grep -q "interrupted" "$SIM/out" && on core-net && up core-net && ! up core-net-u && ! marker' \
   "try interrupted while waiting for the link: rolled back, the trial cleared"
ok 'waitfor "! alive $w" 10' "try interrupted: its watcher ends by itself"

fresh lockwait "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
flock "$SIM/lqstate" /usr/bin/sleep 2 & lp=$!
/usr/bin/sleep 0.5
bash "$S" keep > "$SIM/out" 2>&1; r=$?
wait $lp
ok '[ $r = 0 ] && grep -q "waiting for another lq-mirage-net command" "$SIM/out" && ! marker' "keep while another command holds the lock: waits, then keeps"

fresh report "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; bash "$S" rollback > /dev/null 2>&1
bash "$S" report > "$SIM/out" 2>&1; r1=$?
echo buildqube > "$SIM/lqstate/build-qube"
bash "$S" report > "$SIM/out2" 2>&1; r2=$?
ok '[ $r1 != 0 ] && grep -q "report QUBE" "$SIM/out" && [ $r2 = 0 ] && ls "$SIM"/incoming/buildqube/*-rollback-*/netstatus.txt > /dev/null 2>&1' \
   "report: needs a qube unless install recorded one; sends the evidence saved at rollback"
for i in $(seq 12); do bash "$S" collect > /dev/null 2>&1; done
ok '[ "$(ls -d "$SIM"/lqstate/reports/*/ | wc -l)" = 10 ]' "collect: the last 10 kept"

fresh degraded2 'FAILED: no uplink: igc: no supported Intel I225/I226 controller on the PCI bus'
switch; d=$(reports rollback)
ok '[ -n "$d" ] && grep -q "^FAILED: no uplink" "$d/netstatus.txt"' "a failed switch: what NetStatus said is saved before the rollback"

# try BUILD_QUBE: install, then the trial (core-net-u created if missing)
fresh trybuild "${GOOD}"
rm -f "$SIM/vms/core-net-u"
K="$SIM/build"; mkdir -p "$K"
{ head -c 514 /dev/zero; printf 'HdrS'; head -c 506 /dev/zero; } > "$K/vmlinuz"
{ printf '\177ELF'; head -c 4092 /dev/urandom; } > "$K/initramfs"
head -c 8192 /dev/urandom > "$K/modules.img"
(cd "$K" && sha256sum vmlinuz initramfs modules.img > SHA256SUMS)
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial buildqube "$K"; r=$?
ok '[ $r = 0 ] && cmp -s "$K/initramfs" "$SIM/kdir/initramfs" && grep -q "^qvm-create --class StandaloneVM" "$SIM/log" &&
    on core-net-u && marker && ! grep -q "^next: " "$SIM/out"' \
   "try BUILD_QUBE DIR with no core-net-u yet: created and installed, then a trial"
bash "$S" rollback > /dev/null 2>&1

# review round: an unfinished switch, a failed or interrupted rollback, the lock, install, report, the probe's owner
fresh unfinished "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
echo "core-fw vault" > "$SIM/lqstate/clients"; echo "" > "$SIM/netvm/core-fw"; echo "" > "$SIM/netvm/vault"   # try killed -9 mid-switch
bash "$S" keep > "$SIM/out" 2>&1; r1=$?
d0=$(field deadline)
bash "$S" extend 2h > "$SIM/out2" 2>&1; r2=$?
ok '[ "$(field deadline)" = "$d0" ]' "an extend refused after a switch that did not finish leaves the trial's end as it was"
bash "$S" status > "$SIM/out3" 2>&1
ok '[ $r1 != 0 ] && grep -q "switch did not finish" "$SIM/out" && [ $r2 != 0 ] && grep -q "switch did not finish" "$SIM/out2" &&
    grep -q "warning: a switch is under way, or did not finish" "$SIM/out3" && marker && ! everset core-net-u True' \
   "keep and extend after a switch that did not finish: refused (status warns); the trial stays"
bash "$S" rollback > /dev/null 2>&1
ok 'on core-net && up core-net && ! marker' "then rollback: the disconnected clients back on core-net"

fresh rbfail2 "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=3s LQ_MIRAGE_NET_RETRY=3 trial; w=$(field watcher)
touch "$SIM/fail_start_core-net"
ok 'waitfor "grep -q \"notify-send lq-mirage-net The trial of core-net-u was not kept in time, and the rollback FAILED (attempt 1 of 3)\" \"$SIM/log\"" 20' \
   "the watcher's rollback fails (core-net does not start): the desktop is told it FAILED"
rm -f "$SIM/fail_start_core-net"
ok 'waitfor "! marker && on core-net && up core-net" 20 && grep -q "attempt 2 of 3" "$SIM/lqstate/watch.log" &&
    waitfor "grep -q \"notify-send lq-mirage-net The trial of core-net-u was not kept in time: back on core-net\" \"$SIM/log\"" 10 && waitfor "! alive $w" 10' \
   "then its second attempt puts the clients back, and says so"
ok '[ -x "$SIM/lqstate/lq-mirage-net.sh" ] && grep -q "rollback ended (1)" "$SIM/lqstate/watch.log"' \
   "the watcher's log has the failed attempt's status; the copy its messages name can be run"

fresh stopped "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher)
rm -f "$SIM/running/core-net-u"   # it stops (a crash) during the trial
ok 'waitfor "! marker && on core-net && up core-net" 30 && grep -q "ended: core-net-u stopped: rolling back" "$SIM/lqstate/watch.log" &&
    waitfor "grep -q \"notify-send lq-mirage-net The trial of core-net-u ended: core-net-u stopped: back on core-net\" \"$SIM/log\"" 10 && [ -n "$(reports stopped)" ]' \
   "core-net-u stops during a trial: the watcher rolls back without waiting for the time to be up"

fresh rbint "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
touch "$SIM/interrupt_in_rollback"
setsid -w bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ ! -e "$SIM/interrupt_in_rollback" ] && on core-net && up core-net && ! marker' "rollback given a Ctrl-C half-way: goes on to the end"

fresh testlock "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
flock "$SIM/lqstate" /usr/bin/sleep 2 & lp=$!
/usr/bin/sleep 0.5
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
wait $lp
ok '[ $r = 0 ] && grep -q "waiting for another lq-mirage-net command" "$SIM/out"' "test waits for a command under way (a rollback, say), as its probe could start core-net-u"
echo core-net-u > "$SIM/halt_on_dmesg"
LQ_MIRAGE_NET_TRIAL=1h bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL probe: core-net-u is not running" "$SIM/out" && ! up core-net-u && [ ! -e "$SIM/vms/lq-mirage-net-probe" ]' \
   "core-net-u stops while test runs: no probe (whose start would start core-net-u again)"
touch "$SIM/running/core-net-u"
echo 30 > "$SIM/probe_slow"; touch "$SIM/interrupt_in_probe"
export TMPDIR="$SIM/tmp"; mkdir -p "$TMPDIR"
t0=$(date +%s); setsid -w bash "$S" test > "$SIM/out" 2>&1; r=$?; t1=$(date +%s)
ok '[ $r = 130 ] && [ $((t1 - t0)) -lt 10 ] && [ ! -e "$SIM/interrupt_in_probe" ] && [ ! -e "$SIM/vms/lq-mirage-net-probe" ] &&
    [ -z "$(ls -A "$TMPDIR")" ]' \
   "Ctrl-C during the probe: stops test at once (not when the probe's time is up), the probe and its output file removed"
unset TMPDIR; rm -f "$SIM/probe_slow"
bash "$S" install buildqube "$SIM/nowhere" > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "a trial is under way" "$SIM/out" && [ ! -e "$SIM/kdir" ]' "install during a trial: refused (keep would make an untested build the one that autostarts)"
LQ_MIRAGE_NET_TRIAL=2s bash "$S" extend > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "(in about 60 min)" "$SIM/out"' "extend with no duration: the trial's own length, not this call's LQ_MIRAGE_NET_TRIAL"
# the probe's owner, its template, its download
mkdir -p "$SIM/prefs/lq-mirage-net-probe"; touch "$SIM/vms/lq-mirage-net-probe"   # as an interrupted qvm-create leaves it
echo DispVM > "$SIM/prefs/lq-mirage-net-probe/klass"; echo False > "$SIM/prefs/lq-mirage-net-probe/auto_cleanup"
echo lq-mirage-net-probe > "$SIM/lqstate/probe-creating"
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^PASS probe: www.qubes-os.org resolved" "$SIM/out" && [ ! -e "$SIM/vms/lq-mirage-net-probe" ] && [ ! -e "$SIM/lqstate/probe-creating" ]' \
   "a probe disposable left unmarked by an interrupted qvm-create (no auto_cleanup), named by probe-creating: taken as this script's, removed, the probe runs"
LQ_MIRAGE_NET_PROBE=work bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^SKIP probe: work is not a disposable template" "$SIM/out"' "LQ_MIRAGE_NET_PROBE naming a qube that is not a disposable template: no probe, says so"
LQ_MIRAGE_NET_PROBE_URL=https://example.org/big.iso bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^WARN probe: no result for https://example.org/big.iso (cut by the 630 s limit?)" "$SIM/out" && grep -q "big.iso" "$SIM/probe_in.$(($(ls "$SIM"/probe_in.* | wc -l) - 1))"' \
   "LQ_MIRAGE_NET_PROBE_URL whose download gives no result: a WARN, not silence"
printf '%s\n' "dns 1.2.3.4" "tcp ok after 0 retries" "https 200 0.2s" "download 104857600 bytes at 52428800.000 B/s" > "$SIM/probe_answer"
LQ_MIRAGE_NET_PROBE_URL=https://example.org/big.iso bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^INFO probe: https://example.org/big.iso: 104857600 bytes at 52428800.000 B/s" "$SIM/out"' "LQ_MIRAGE_NET_PROBE_URL: the download's size and speed shown"
bash "$S" rollback > /dev/null 2>&1
bash "$S" report buildqube > "$SIM/out" 2>&1; r1=$?
bash "$S" collect > /dev/null 2>&1
bash "$S" report buildqube > "$SIM/out2" 2>&1; r2=$?
bash "$S" report buildqube > "$SIM/out3" 2>&1; r3=$?
ok '[ $r1 = 0 ] && [ $r2 = 0 ] && grep -q "(1 director(ies))" "$SIM/out2" && ls -d "$SIM"/incoming/buildqube/*-manual-* > /dev/null 2>&1 &&
    [ $r3 = 0 ] && grep -q "nothing new to send" "$SIM/out3"' \
   "report again: only what it has not sent (the qube refuses a name it has), then nothing"

# second review round: qubesd outages, a watcher that fails three times, the probe's start, report's partial sends
fresh qubesd "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher)
touch "$SIM/qubesd_down"; /usr/bin/sleep 12; rm -f "$SIM/qubesd_down"; /usr/bin/sleep 2
ok 'marker && on core-net-u && up core-net-u && alive "$w" && ! grep -q "rolling back" "$SIM/lqstate/watch.log" && ! grep -q "^notify-send" "$SIM/log"' \
   "qubesd not answering for 12 s mid-trial: not taken for core-net-u stopping (no rollback, no notice)"
echo 2 > "$SIM/blip_core-net-u"   # two polls see it stopped; when the watcher holds the lock it runs again
ok 'waitfor "[ \"\$(cat \"$SIM/blip_core-net-u\")\" = 0 ]" 20' "(the watcher polled through the blip)"
/usr/bin/sleep 3
ok 'marker && on core-net-u && up core-net-u && alive "$w" && ! grep -q "rolling back" "$SIM/lqstate/watch.log"' \
   "core-net-u seen stopped by two polls but running again when the watcher has the lock: no rollback"
bash "$S" rollback > /dev/null 2>&1

fresh rbfail3 "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=3s LQ_MIRAGE_NET_RETRY=6 trial; w=$(field watcher)
touch "$SIM/fail_start_core-net"
ok 'waitfor "grep -q \"rollback FAILED (attempt 1 of 3)\" \"$SIM/log\"" 20' "(the watcher's first attempt failed)"
/usr/bin/sleep 1
bash "$S" collect > "$SIM/out" 2>&1; r=$?
bash "$S" status > "$SIM/out2" 2>&1
ok '[ $r = 0 ] && ! grep -q "waiting for another" "$SIM/out"' "between the watcher's attempts the lock is free: another command runs at once"
ok 'grep -q "warning: the trial.s watcher began a rollback, which is under way or failed" "$SIM/out2" && ! grep -q "unless:" "$SIM/out2"' \
   "status after a failed attempt: says the watcher's rollback failed (watch.log), offers no keep or extend"
ok 'waitfor "! alive $w" 40 && [ "$(grep -c "rollback FAILED (attempt [123] of 3)" "$SIM/log")" = 3 ] && ! grep -q "back on core-net" "$SIM/log" && marker' \
   "three failed attempts: three FAILED notices, never 'back on', then the watcher gives up and the trial stays"
bash "$S" status > "$SIM/out2" 2>&1
ok 'grep -q "warning: the trial.s watcher began a rollback" "$SIM/out2" && grep -q "the watcher is not running" "$SIM/out2"' \
   "status after the third: the failed rollback, and no watcher"
rm -f "$SIM/fail_start_core-net"; bash "$S" rollback > /dev/null 2>&1
ok '! marker && on core-net && up core-net' "then rollback by hand: back on core-net"

fresh rbretry "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=3s LQ_MIRAGE_NET_RETRY=8 trial; w=$(field watcher)
touch "$SIM/fail_save_clients"   # the first attempt can save no list: it moves no qube
ok 'waitfor "grep -q \"rollback could not start (attempt 1 of 3; no qube was moved)\" \"$SIM/log\"" 20' \
   "a watcher rollback that could change nothing (its list not saved): the desktop is told no qube was moved"
ok 'on core-net-u && up core-net-u && [ -e "$SIM/policy.d/$SWITCHED" ] && ! saved' "(and none was: clients, core-net-u and the switched policy as they were)"
rm -f "$SIM/fail_save_clients"
bash "$S" extend 1h > "$SIM/out" 2>&1; r=$?
/usr/bin/sleep 10
ok '[ $r = 0 ] && marker && on core-net-u && alive "$w" && grep -q "no longer due (extended" "$SIM/lqstate/watch.log" && ! grep -q "attempt 2 of 3" "$SIM/lqstate/watch.log"' \
   "extend between the watcher's attempts: the next attempt is not made, the watcher watches again"
bash "$S" rollback > /dev/null 2>&1

fresh qubesd2 "${GOOD}"
switch; echo "0 99" > "$SIM/fail_ls"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 3 ] && grep -q "could not list the qubes (does qubesd answer?): no qube moved back; .* rollback again$" "$SIM/out" && on core-net-u && up core-net-u &&
    [ -e "$SIM/policy.d/$SWITCHED" ]' \
   "rollback while qvm-ls fails (qubesd restarting): stops, no qube moved (not read as no clients)"
rm -f "$SIM/fail_ls"; echo 2 > "$SIM/qubesd_down_calls"   # its first two calls fail, then qubesd answers
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net' "then rollback again, qubesd back a moment later: back on core-net"
switch; touch "$SIM/fail_save_clients"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 3 ] && grep -q "could not save the list of qubes to move" "$SIM/out" && on core-net-u && up core-net-u' \
   "rollback that cannot save its list: no qube moved (a second rollback could not find them)"
rm -f "$SIM/fail_save_clients"
touch "$SIM/hup_in_rollback"
setsid -w bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ ! -e "$SIM/hup_in_rollback" ] && on core-net && up core-net && ! up core-net-u' "rollback given a hangup half-way: goes on to the end"

fresh copywatch "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher); kill "$w"; waitfor "! alive $w" 5
bash "$SIM/lqstate/lq-mirage-net.sh" extend 2h > "$SIM/out" 2>&1; r=$?
w2=$(field watcher)
ok '[ $r = 0 ] && [ "$w2" != "$w" ] && alive "$w2" && ! grep -q "same file" "$SIM/out"' "extend run from the watcher's copy (as its messages say): a new watcher starts"
kill "$w2"; waitfor "! alive $w2" 5; touch "$SIM/fail_setsid"; d0=$(field deadline)
bash "$S" extend 3h > "$SIM/out" 2>&1; r=$?   # not 2h: its end could fall on the same second
ok '[ $r != 0 ] && grep -q "no watcher could be started; the trial.s end is as it was" "$SIM/out" && [ "$(field deadline)" = "$d0" ]' \
   "extend whose new watcher cannot start: refused, the trial's end as it was"
rm -f "$SIM/fail_setsid"; bash "$S" rollback > /dev/null 2>&1

fresh probestart "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
echo core-net-u > "$SIM/halt_on_start_lq-mirage-net-probe"   # core-net-u stops just before the probe starts
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL probe: lq-mirage-net-probe could not be connected to core-net-u" "$SIM/out" && ! up core-net-u &&
    [ ! -e "$SIM/vms/lq-mirage-net-probe" ]' \
   "core-net-u stops just before the probe starts: the probe does not start it again (a FAIL, not a hidden crash)"
touch "$SIM/running/core-net-u"
touch "$SIM/fail_property_auto_cleanup"
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL probe: could not create" "$SIM/out" && [ ! -e "$SIM/vms/lq-mirage-net-probe" ] && [ ! -e "$SIM/lqstate/probe-creating" ]' \
   "qvm-create that made the probe but failed a property: the half-made probe removed"
rm -f "$SIM/fail_property_auto_cleanup"; touch "$SIM/interrupt_in_create"
setsid -w bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 130 ] && [ ! -e "$SIM/vms/lq-mirage-net-probe" ]' "Ctrl-C in qvm-create (the qube made, its properties not yet): the half-made probe removed"
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^PASS probe: www.qubes-os.org resolved" "$SIM/out"' "(the next test's probe runs)"
touch "$SIM/probe_hold"; echo 30 > "$SIM/probe_slow"
t0=$(date +%s); LQ_MIRAGE_NET_PROBE_TIME=3 bash "$S" test > "$SIM/out" 2>&1; r=$?; t1=$(date +%s)
ok '[ $r = 1 ] && grep -q "^FAIL probe: no answer" "$SIM/out" && [ $((t1 - t0)) -lt 15 ]' \
   "a probe that stays wedged (a child holding its output, as qrexec-client): test ends at the probe's limit"
rm -f "$SIM/probe_hold" "$SIM/probe_slow"
touch "$SIM/probe_exec"   # the probe script itself runs, in a "qube" without curl
LQ_MIRAGE_NET_PROBE_URL=https://example.org/big.iso bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^PASS probe: www.qubes-os.org resolved (1.2.3.4)" "$SIM/out" &&
    grep -q "^SKIP probe: no curl in this qube" "$SIM/out" && ! grep -q "^WARN probe: no result" "$SIM/out"' \
   "a probe template without curl (the probe script run): says so (not a time limit)"
rm -f "$SIM/probe_exec"
bash "$S" rollback > /dev/null 2>&1

fresh faults "${GOOD}"
F="(XEN) [VT-D]DMAR:[DMA Read] Request device [0000:57:00.0] fault addr"
printf '%s\n' " Xen 4.19.3" "$F 1000" "$F 2000" "(XEN) [VT-D]d0:PCIe: map 0000:57:00.0" > "$SIM/xl_dmesg"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
ok '[ "$(cat "$SIM/lqstate/faults-at-start")" = "$(printf "%s\n" "$F 1000" "$F 2000")" ] && grep -q "^PASS iommu: no new DMA fault line" "$SIM/out"' \
   "try saves the NIC's fault lines there at its start (not the map line), and test counts none of them"
printf '%s\n' "A Read] Request device [0000:57:00.0] fault addr 1000" "$F 2000" > "$SIM/xl_dmesg"   # the ring wrapped mid-line
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^PASS iommu: no new DMA fault line" "$SIM/out"' "xl dmesg starting mid-line (the ring wrapped): that fragment is not a new fault"
printf '%s\n' " Xen 4.19.3" "$F 1000" "$F 2000" "$F 2000" > "$SIM/xl_dmesg"
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL iommu: 1 DMA fault line(s)" "$SIM/out"' "a new fault the same as one there at the start, still in the ring: counted"
bash "$S" rollback > /dev/null 2>&1

fresh report2 "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
bash "$S" collect > /dev/null 2>&1; /usr/bin/sleep 1; bash "$S" collect > /dev/null 2>&1
second=$(ls -1d "$SIM"/lqstate/reports/*/ | sed 's:/$::' | tail -n 1); second=${second##*/}
echo "$second" > "$SIM/copy_fail_on"
bash "$S" report buildqube > "$SIM/out" 2>&1; r1=$?
ok '[ $r1 != 0 ] && grep -q "$second did not reach buildqube" "$SIM/out" && [ "$(wc -l < "$SIM/lqstate/reports-sent-buildqube")" -ge 1 ] &&
    ! grep -qx "$second" "$SIM/lqstate/reports-sent-buildqube"' \
   "report cut part-way: what arrived is listed, the one cut is not, and the message says what to remove"
rm -rf "$SIM/incoming/buildqube/$second"
bash "$S" report buildqube > "$SIM/out" 2>&1; r2=$?
ok '[ $r2 = 0 ] && [ -d "$SIM/incoming/buildqube/$second" ] && grep -qx "$second" "$SIM/lqstate/reports-sent-buildqube"' \
   "then (the part removed) report again: sends the rest, not again what had arrived"
bash "$S" report otherqube > "$SIM/out" 2>&1; r3=$?
ok '[ $r3 = 0 ] && [ -d "$SIM/incoming/otherqube/$second" ]' "report to another qube: everything, its own list"
bash "$S" rollback > /dev/null 2>&1

fresh lockleak "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial
touch "$SIM/probe_stubborn" "$SIM/interrupt_in_probe"; echo 10 > "$SIM/probe_slow"
setsid -w bash "$S" test > "$SIM/out" 2>&1; r=$?
bash "$S" collect > "$SIM/out2" 2>&1; r2=$?
ok '[ $r = 130 ] && [ $r2 = 0 ] && ! grep -q "waiting for another" "$SIM/out2"' \
   "Ctrl-C during a probe that goes on: test's lock goes with it (what is left of the probe does not hold it)"
rm -f "$SIM/probe_stubborn" "$SIM/probe_slow"; /usr/bin/sleep 10
bash "$S" rollback > /dev/null 2>&1

# third round: core-net still going down when a switch rolls back, a qvm-start
# that hangs, status and check, sudo for the watcher
fresh halting 'link=down uplink=[none] mac=x' "${GOOD}"
echo 3 > "$SIM/halt_slowly_core-net"; touch "$SIM/interrupt_in_shutdown"   # Ctrl-C while core-net goes down (3 s)
switch; r=$?; /usr/bin/sleep 4
ok '[ $r != 0 ] && grep -q "interrupted" "$SIM/out" && grep -q "back on core-net" "$SIM/out" && on core-net && up core-net && ! up core-net-u &&
    [ ! -e "$SIM/halting/core-net" ] && [ ! -e "$SIM/lqstate/old-stopping" ] && ! grep -q "^qvm-kill core-net$" "$SIM/log"' \
   "Ctrl-C while switch shuts core-net down: the rollback waits for it to halt, then starts it (not left going down under its clients)"
fresh halting2 'link=down uplink=[none] mac=x' "${GOOD}"
echo 3 > "$SIM/halt_slowly_core-net"; touch "$SIM/interrupt_in_shutdown" "$SIM/refuse_halting"
switch; r=$?; /usr/bin/sleep 4
ok '[ $r != 0 ] && on core-net && up core-net && ! up core-net-u && ! grep -q "^qvm-kill core-net$" "$SIM/log"' \
   "the same, qvm-shutdown refusing a qube already going down: the rollback polls until it halts (not killed), then starts it"
fresh halting3 'link=down uplink=[none] mac=x' "${GOOD}"
echo 3 > "$SIM/halt_slowly_core-net"; touch "$SIM/shutdown_gives_up"
switch; r=$?; /usr/bin/sleep 4
ok '[ $r = 1 ] && grep -q "switch failed" "$SIM/out" && on core-net && up core-net && ! up core-net-u' \
   "qvm-shutdown of core-net fails while it is still going down: rolled back, core-net started once it has halted"
fresh halting4 'link=down uplink=[none] mac=x' "${GOOD}"
echo 30 > "$SIM/halt_slowly_core-net"; touch "$SIM/interrupt_in_shutdown" "$SIM/refuse_halting"
LQ_MIRAGE_NET_HALT_TIME=2 switch; r=$?
ok '[ $r != 0 ] && grep -q "^qvm-kill core-net$" "$SIM/log" && on core-net && up core-net' \
   "core-net still going down after LQ_MIRAGE_NET_HALT_TIME: killed, then started"
fresh halting5 'link=down uplink=[none] mac=x' "${GOOD}"
echo 2 > "$SIM/halt_slowly_core-net"; touch "$SIM/interrupt_in_shutdown" "$SIM/fail_pref_core-net_autostart"
switch; r1=$?; n0=$(grep -c "^qvm-shutdown .*core-net$" "$SIM/log")
t0=$(date +%s); bash "$S" rollback > "$SIM/out" 2>&1; r=$?; t1=$(date +%s)
ok '[ $r1 != 0 ] && [ $r = 0 ] && on core-net && up core-net && [ "$(grep -c "^qvm-shutdown .*core-net$" "$SIM/log")" = "$n0" ] && ! saved &&
    ! grep -q "^qvm-kill core-net$" "$SIM/log" && [ $((t1 - t0)) -lt 10 ]' \
   "a rollback run again after one that started core-net and then failed: core-net is not shut down (nor killed) again"
fresh halting6 'link=down uplink=[none] mac=x' "${GOOD}"
echo 60 > "$SIM/halt_slowly_core-net"; touch "$SIM/interrupt_in_shutdown" "$SIM/refuse_halting" "$SIM/fail_kill_core-net"
LQ_MIRAGE_NET_HALT_TIME=2 switch; r=$?
ok '[ $r != 0 ] && grep -q "core-net has not halted" "$SIM/out" && ! grep -q "back on core-net" "$SIM/out" && saved &&
    [ -e "$SIM/lqstate/old-stopping" ] && [ -z "$(cat "$SIM/netvm/core-fw")" ] && ! grep -q "^qvm-start --skip-if-running core-net" "$SIM/log"' \
   "core-net neither halts nor can be killed: the rollback stops before it would start it, says so, keeps its list (clients not put on a qube going down)"
rm -f "$SIM/fail_kill_core-net"
LQ_MIRAGE_NET_HALT_TIME=2 bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! saved && [ ! -e "$SIM/lqstate/old-stopping" ]' "then rollback again: core-net killed, started, clients back"
fresh halting7 'link=down uplink=[none] mac=x' "${GOOD}"
echo 30 > "$SIM/halt_slowly_core-net"; touch "$SIM/interrupt_in_shutdown"
t0=$(date +%s); LQ_MIRAGE_NET_HALT_TIME=2 switch; r=$?; t1=$(date +%s)
ok '[ $r != 0 ] && [ $((t1 - t0)) -lt 15 ] && grep -q "^qvm-shutdown killed core-net after --timeout 2$" "$SIM/log" && on core-net && up core-net' \
   "core-net going down slowly, its shutdown request taken: qvm-shutdown kills it after LQ_MIRAGE_NET_HALT_TIME (--timeout), then it is started"
fresh halting8 'link=down uplink=[none] mac=x' "${GOOD}"
echo 4 > "$SIM/halt_slowly_core-net"; touch "$SIM/interrupt_in_shutdown" "$SIM/refuse_halting" "$SIM/qubesd_down_on_force_core-net"
LQ_MIRAGE_NET_HALT_TIME=2 switch; r=$?
ok '[ $r != 0 ] && grep -q "core-net has not halted (or qubesd does not answer)" "$SIM/out" && [ -e "$SIM/lqstate/old-stopping" ] && saved &&
    ! grep -q "back on core-net" "$SIM/out"' \
   "qubesd stops answering while the rollback waits for core-net to halt: not taken for halted (the mark and the list kept)"
rm -f "$SIM/qubesd_down"; /usr/bin/sleep 5
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && [ ! -e "$SIM/lqstate/old-stopping" ]' "then (qubesd back, core-net halted) rollback again: core-net started, clients back"
fresh asked 'link=down uplink=[none] mac=x' "${GOOD}"
touch "$SIM/fail_shutdown_core-net"   # qubesd refuses switch's shutdown of core-net at once: it never goes down
LQ_MIRAGE_NET_HALT_TIME=5 switch; r=$?
ok '[ $r = 1 ] && grep -q "^qvm-shutdown --wait --force --timeout 5 core-net$" "$SIM/log" && ! grep -q "^qvm-kill core-net$" "$SIM/log" &&
    on core-net && up core-net && ! up core-net-u' \
   "switch's shutdown of core-net refused at once (core-net up, no running client): the rollback shuts it down cleanly (not killed), then starts it"
fresh lateclient 'link=down uplink=[none] mac=x' "${GOOD}"
echo late > "$SIM/late_client"   # a qube on core-net started during the prompt: switch's shutdown is refused
switch; r=$?
ok '[ $r = 1 ] && grep -q "core-net serves a running qube: it was not going down" "$SIM/out" && ! grep -q "^qvm-shutdown --wait --force.* core-net$" "$SIM/log" &&
    on core-net && up core-net && up late && [ "$(cat "$SIM/netvm/late")" = core-net ]' \
   "switch's shutdown refused because a qube started on core-net meanwhile: the rollback does not stop core-net under it"
# the same, and qubesd is silent as the rollback asks who is on core-net
for n in 2 7; do
    fresh "oldserves$n" 'link=down uplink=[none] mac=x' "${GOOD}"
    echo late > "$SIM/late_client"; echo $n > "$SIM/qubesd_down_on_force_core-net-u"
    switch; r=$?
    ok '[ $r = 1 ] && ! grep -q "^qvm-shutdown --wait --force.* core-net$" "$SIM/log" && on core-net && up core-net && ! up core-net-u && ! saved &&
        up late && [ "$(cat "$SIM/netvm/late")" = core-net ] &&
        { [ $n = 2 ] || grep -q "could not list the qubes (does qubesd answer?): core-net may serve a running qube, and is not stopped by force" "$SIM/out"; }' \
       "the same, $n calls failing just then: core-net is not stopped by force under that qube"
done
fresh repaired 'link=down uplink=[none] mac=x' "${GOOD}"
mkdir -p "$SIM/lqstate"; cat /proc/sys/kernel/random/boot_id > "$SIM/lqstate/old-stopping"; echo "core-fw vault" > "$SIM/lqstate/clients"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?   # a rollback that died, then core-net and core-fw put back by hand
ok '[ $r = 0 ] && ! grep -q "^qvm-shutdown --wait --force.* core-net$" "$SIM/log" && on core-net && up core-net && up core-fw && ! saved &&
    [ ! -e "$SIM/lqstate/old-stopping" ]' \
   "a rollback after one that died, core-net and its clients put back by hand: core-net is not stopped under them"
fresh otherboot 'link=down uplink=[none] mac=x' "${GOOD}"
mkdir -p "$SIM/lqstate"; echo 00000000-0000-0000-0000-000000000000 > "$SIM/lqstate/old-stopping"; echo "core-fw vault" > "$SIM/lqstate/clients"
echo "" > "$SIM/netvm/core-fw"; echo "" > "$SIM/netvm/vault"   # dom0 restarted mid-switch; core-net autostarted, no client on it
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "^qvm-shutdown --wait --force.* core-net$" "$SIM/log" && on core-net && up core-net && [ ! -e "$SIM/lqstate/old-stopping" ]' \
   "a mark from an earlier boot of dom0: core-net, autostarted since, is not stopped"
fresh latestart "${GOOD}"
touch "$SIM/hang_start_core-net-u" "$SIM/late_start_core-net-u"   # qubesd goes on starting core-net-u after its client was cut
LQ_MIRAGE_NET_START_TIME=2 switch; r=$?
ok '[ $r = 1 ] && grep -q "^qvm-start late start core-net-u$" "$SIM/log" && grep -q "^qvm-kill core-net-u$" "$SIM/log" && grep -q "back on core-net" "$SIM/out" &&
    on core-net && up core-net && ! up core-net-u' \
   "core-net-u comes up after switch stopped waiting for it, taking the NIC: the rollback kills it and starts core-net again"
fresh oldmark "${GOOD}"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && [ ! -e "$SIM/lqstate/old-stopping" ]' "a switch that finished leaves no mark that core-net is going down"
bash "$S" rollback > /dev/null 2>&1
fresh hangstart "${GOOD}"
touch "$SIM/hang_start_core-net-u"
t0=$(date +%s); LQ_MIRAGE_NET_START_TIME=2 switch; r=$?; t1=$(date +%s)
ok '[ $r = 1 ] && [ $((t1 - t0)) -lt 20 ] && grep -q "qvm-start core-net-u: no answer in 2 s" "$SIM/out" && grep -q "switch failed" "$SIM/out" &&
    on core-net && up core-net && grep -q "^+ qvm-start core-net-u$" "$SIM/out"' \
   "a qvm-start of core-net-u that never returns: cut at LQ_MIRAGE_NET_START_TIME, rolled back"
fresh intstart "${GOOD}"
touch "$SIM/interrupt_in_start"
t0=$(date +%s); LQ_MIRAGE_NET_START_TIME=30 switch; r=$?; t1=$(date +%s)
ok '[ $r != 0 ] && [ $((t1 - t0)) -lt 15 ] && grep -q "interrupted" "$SIM/out" && on core-net && up core-net' \
   "Ctrl-C during a qvm-start of core-net-u that hangs: rolled back at once (not when its time is up)"
fresh startlock "${GOOD}"
touch "$SIM/hang_start_core-net-u"
echo y | LQ_MIRAGE_NET_START_TIME=20 setsid bash "$S" switch > "$SIM/out" 2>&1 & sp=$!
waitfor 'grep -qs "^qvm-start core-net-u" "$SIM/log"' 20; kill -KILL "$sp"; wait "$sp" 2> /dev/null
timeout 5 bash "$S" collect > "$SIM/out2" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "waiting for another" "$SIM/out2"' "switch killed during a qvm-start that hangs: what is left of that start does not hold the lock"
rm -f "$SIM/hang_start_core-net-u"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && [ ! -e "$SIM/lqstate/old-stopping" ]' "then rollback: back on core-net (core-net had halted: started at once)"
fresh stuckvm "${GOOD}"
switch; touch "$SIM/stuck_shutdown_core-net-u"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^qvm-kill core-net-u$" "$SIM/log" && on core-net && up core-net && ! up core-net-u &&
    outbefore "+ qvm-kill core-net-u" "+ qvm-start --skip-if-running core-net"' \
   "rollback: a core-net-u that does not shut down is killed before core-net starts (it holds the NIC core-net needs)"
fresh hangstatus "${GOOD}"
switch; touch "$SIM/hang_status"
rm -f "$SIM/stdin"
t0=$(date +%s); bash "$S" status < "$SIM/status" > "$SIM/out" 2>&1; r=$?; t1=$(date +%s)
ok '[ $r = 0 ] && [ $((t1 - t0)) -lt 20 ] && grep -q "no answer from liteqube.NetStatus (10 s at most" "$SIM/out" &&
    [ -s "$SIM/stdin" ] && ! grep -qv "^/dev/null$" "$SIM/stdin"' \
   "status while NetStatus does not answer: says so after 10 s, does not hang (and reads no key from the terminal)"
rm -f "$SIM/hang_status"; bash "$S" rollback > /dev/null 2>&1
fresh xlinfo "${GOOD}"
bash "$S" check > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "virt_caps : .*hvm_directio" "$SIM/out"' "check: virt_caps from xl info, run with sudo (xl needs root)"
fresh sudopw "${GOOD}"
touch "$SIM/sudo_password"
LQ_MIRAGE_NET_TRIAL=1h trial; r=$?
ok '[ $r != 0 ] && grep -q "watcher did not start: nothing switched" "$SIM/out" && grep -q "sudo asks for a password here" "$SIM/out" &&
    on core-net && up core-net && ! up core-net-u && ! marker && ! grep -q "its watcher stopped" "$SIM/log"' \
   "try when sudo would ask the watcher (no terminal) for a password: no watcher (it says why), nothing switched, no notice"
fresh sudopw2 "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=3s LQ_MIRAGE_NET_RETRY=3 trial; w=$(field watcher)
touch "$SIM/sudo_password"   # sudo asks for a password once the watcher runs
ok 'waitfor "grep -q \"rollback could not start (attempt 1 of 3; no qube was moved)\" \"$SIM/log\"" 20 && alive "$w" &&
    ! grep -q "its watcher stopped" "$SIM/log"' \
   "sudo asking for a password once the watcher runs: its rollback says it could not start (attempt 1 of 3); the watcher goes on"
ok 'waitfor "grep -q \"could not start (attempt 3 of 3; no qube was moved): .*; no more attempts: run .*lq-mirage-net.sh rollback\" \"$SIM/log\"" 30 &&
    waitfor "! alive $w" 10 && ! grep -q "its watcher stopped" "$SIM/log" && on core-net-u' \
   "and after its third attempt the last notice says that no more will be made, and to run rollback"
rm -f "$SIM/sudo_password"; bash "$S" rollback > /dev/null 2>&1
ok 'on core-net && up core-net && ! marker' "(then rollback by hand: back on core-net)"
fresh watchkill "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher)
kill "$w"; waitfor "! alive $w" 5
ok 'grep -q "^notify-send lq-mirage-net The trial of core-net-u: its watcher stopped before the trial.s end, so nothing will roll back by itself" "$SIM/log" &&
    grep -q "the watcher stops before the trial.s end" "$SIM/lqstate/watch.log"' \
   "the watcher killed mid-trial: it tells the desktop that nothing will roll back by itself"
bash "$S" extend 1h > /dev/null 2>&1; w2=$(field watcher)
bash "$S" keep > /dev/null 2>&1
ok 'waitfor "! alive $w2" 10 && [ "$(grep -c "its watcher stopped" "$SIM/log")" = 1 ]' "a watcher that ends as its trial is kept: no such notice"
bash "$S" rollback > /dev/null 2>&1
fresh watchend "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=2s trial; w=$(field watcher)
ok 'waitfor "! marker && on core-net && ! alive $w" 20 && ! grep -q "its watcher stopped" "$SIM/log"' \
   "a watcher that rolls back at the trial's end: no such notice"

# ASPM L1.2 on the NIC's PCIe link (the I226 drops frames while it wakes
# from it; only dom0 can turn it off)
aspmf() { echo "$SIM/sys/bus/pci/devices/0000:57:00.0/link/l1_2_aspm"; }
dropin() { echo "$SIM/systemd/qubes-vm@core-net-u.service.d/30-lq-mirage-net-aspm.conf"; }
writes() { grep -c "^sudo tee $(aspmf)\$" "$SIM/log"; }   # the fake's sudo logs a write to sysfs
fresh aspm 'link=down uplink=[none] mac=x' "${GOOD}"
bash "$S" check > "$SIM/out" 2>&1
ok 'grep -q "^dom0:57_00.0: ASPM L1.2 on on its link (switch, try and .* aspm turn it off" "$SIM/out"' "check: ASPM L1.2 on the NIC's link shown as on"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && [ "$(cat "$(aspmf)")" = 0 ] && [ "$(writes)" = 2 ] &&
    grep -q "^ASPM L1.2 off on 0000:57:00.0.s link (the I226" "$SIM/out" && outbefore "+ qvm-start core-net-u" "ASPM L1.2 off on"' \
   "switch: ASPM L1.2 turned off on the NIC's link (1, then 0, as root) once core-net-u has started"
ok 'grep -qxF "ExecStartPost=-+/bin/sh -c '"'"'echo 1 > $(aspmf); echo 0 > $(aspmf)'"'"'" "$(dropin)" && grep -qx "\[Service\]" "$(dropin)" &&
    grep -q "^systemctl daemon-reload" "$SIM/log" && grep -q "off again whenever core-net-u autostarts" "$SIM/out"' \
   "switch: a drop-in for qubes-vm@core-net-u.service does it again when core-net-u autostarts at boot"
bash "$S" check > "$SIM/out" 2>&1
ok 'grep -q "^dom0:57_00.0: ASPM L1.2 off on its link" "$SIM/out" && grep -q "^== $(dropin): turns ASPM L1.2 off" "$SIM/out"' "check: then shown as off, and the drop-in"
echo 1 > "$(aspmf)"   # as after a restart of dom0
bash "$S" aspm > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net-u && [ "$(cat "$(aspmf)")" = 0 ] && [ "$(writes)" = 4 ] && grep -q "^ASPM L1.2 off on 0000:57:00.0.s link" "$SIM/out"' \
   "aspm while switched: L1.2 off again"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && [ "$(cat "$(aspmf)")" = 0 ] && [ ! -e "$(dropin)" ] && [ ! -e "$(dirname "$(dropin)")" ]' \
   "rollback: L1.2 left off (a Linux core-net cannot turn it off either), the drop-in removed"
switch; r=$?
ok '[ $r = 0 ] && [ "$(writes)" = 6 ] && [ "$(cat "$(aspmf)")" = 0 ] && [ -e "$(dropin)" ]' \
   "switch again, the file reading 0 already: written again, 1 then 0 (a reset may have left the link otherwise)"
bash "$S" rollback > /dev/null 2>&1
R43=1 fresh aspm43 'link=down uplink=[none] mac=x' "${GOOD}"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && [ "$(cat "$(aspmf)")" = 0 ] && grep -q "^ASPM L1.2 off on 0000:57:00.0.s link" "$SIM/out"' \
   "switch on R4.3 (the NIC named by its path, through the bridge): L1.2 off on its link"
bash "$S" rollback > /dev/null 2>&1
fresh aspmkeep 'link=down uplink=[none] mac=x' "${GOOD}"
LQ_MIRAGE_NET_ASPM=keep bash "$S" check > "$SIM/out" 2>&1
ok 'grep -q "^dom0:57_00.0: ASPM L1.2 on on its link (LQ_MIRAGE_NET_ASPM=keep: left as it is)" "$SIM/out"' "check with LQ_MIRAGE_NET_ASPM=keep: says it stays"
LQ_MIRAGE_NET_ASPM=keep switch; r=$?
ok '[ $r = 0 ] && on core-net-u && [ "$(cat "$(aspmf)")" = 1 ] && [ "$(writes)" = 0 ] && [ ! -e "$(dropin)" ] && ! grep -q "ASPM" "$SIM/out"' \
   "LQ_MIRAGE_NET_ASPM=keep: L1.2 left as it is, no drop-in"
LQ_MIRAGE_NET_ASPM=keep bash "$S" aspm > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$(aspmf)")" = 1 ]' "aspm with LQ_MIRAGE_NET_ASPM=keep: nothing done"
bash "$S" rollback > /dev/null 2>&1
LQ_MIRAGE_NET_ASPM=off bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "LQ_MIRAGE_NET_ASPM=off: l1.2-off or keep" "$SIM/out"' "LQ_MIRAGE_NET_ASPM: another value refused"
fresh aspmnone 'link=down uplink=[none] mac=x' "${GOOD}"
rm -rf "$SIM/sys/bus/pci/devices/0000:57:00.0/link"   # no per-link control (pcie_aspm=off, or no _OSC)
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && grep -q "ASPM L1.2: dom0 has no per-link control for 0000:57:00.0" "$SIM/out" && [ ! -e "$(dropin)" ]' \
   "no per-link ASPM control in dom0: switched anyway, said so, no drop-in"
bash "$S" check > "$SIM/out" 2>&1
ok 'grep -q "^dom0:57_00.0: ASPM L1.2 on its link: no per-link control in dom0 for 0000:57:00.0" "$SIM/out"' "check: no per-link control shown"
bash "$S" rollback > /dev/null 2>&1
fresh aspmro 'link=down uplink=[none] mac=x' "${GOOD}"
chmod 444 "$(aspmf)"   # the write refused (the harness is not run as root)
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && grep -q "ASPM L1.2: could not turn it off on 0000:57:00.0.s link" "$SIM/out" && [ ! -e "$(dropin)" ]' \
   "L1.2 cannot be turned off: switched anyway, said so, no drop-in"
chmod 644 "$(aspmf)"; bash "$S" rollback > /dev/null 2>&1
fresh aspmtry 'link=down uplink=[none] mac=x' "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; r=$?
ok '[ $r = 0 ] && on core-net-u && [ "$(cat "$(aspmf)")" = 0 ] && [ -e "$(dropin)" ]' "try: L1.2 off on the NIC's link too, and the drop-in"
bash "$S" rollback > /dev/null 2>&1
ok '[ ! -e "$(dropin)" ]' "rollback after try: the drop-in removed"
fresh aspmfail 'link=down uplink=[none]'
bash "$S" aspm > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ "$(cat "$(aspmf)")" = 0 ] && on core-net && ! up core-net-u' "aspm before any switch: L1.2 off, no qube touched"

# rollback restarts the running mirage firewalls it moved back (their uplink
# may not follow core-net's return), after every client is back; switch and
# try, the same after the move to core-net-u
mfw() { mkdir -p "$SIM/prefs/$1"; echo True > "$SIM/prefs/$1/provides_network"; echo "$2" > "$SIM/prefs/$1/kernel"; }
fresh fwrestart 'link=down uplink=[none] mac=x' "${GOOD}"
mfw core-fw mirage-firewall; mfw vault mirage-firewall   # vault: on core-net, halted
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && up core-fw && ! up vault && grep -q "^qvm-start core-fw$" "$SIM/log" && ! grep -q "^qvm-start vault$" "$SIM/log" &&
    before "--set vault netvm '"'core-net-u'"'" "qvm-shutdown --wait --force core-fw" && before "qvm-shutdown --wait --force core-fw" "qvm-start core-fw" &&
    grep -q "core-fw: a mirage firewall (kernel mirage-firewall), restarting it: its uplink may not follow the move to core-net-u" "$SIM/out"' \
   "switch: the running mirage firewall it moved is restarted once every client is on core-net-u, and says why"
: > "$SIM/log"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && ! saved && grep -q "^qvm-shutdown --wait --force core-fw$" "$SIM/log" &&
    grep -q "^qvm-start core-fw$" "$SIM/log" && before "qvm-shutdown --wait --force core-fw" "qvm-start core-fw"' \
   "rollback: a mirage firewall moved back is restarted (shut down, then started), and runs"
ok 'before "--set core-fw netvm '"'core-net'"'" "qvm-shutdown --wait --force core-fw" && before "--set core-net autostart '"'True'"'" "qvm-shutdown --wait --force core-fw" &&
    grep -q "core-fw: a mirage firewall (kernel mirage-firewall), restarting it" "$SIM/out"' \
   "rollback: the restart comes last, after every client is back and autostart is set, and says why"
ok '! grep -q "^qvm-start vault$" "$SIM/log" && ! up vault' "rollback: a halted mirage firewall is not started"
fresh fwlinux 'link=down uplink=[none] mac=x' "${GOOD}"
mfw core-fw 6.12.59-1.qubes.fc41
switch; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && ! grep -q -- "--force core-fw" "$SIM/log"' "rollback: a Linux firewall is not restarted"
fresh fwappvm 'link=down uplink=[none] mac=x' "${GOOD}"
mkdir -p "$SIM/prefs/core-fw"; echo False > "$SIM/prefs/core-fw/provides_network"; echo mirage-tor > "$SIM/prefs/core-fw/kernel"
switch; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && ! grep -q -- "--force core-fw" "$SIM/log"' "rollback: a mirage qube that serves no qube is not restarted"
fresh fwnone 'link=down uplink=[none] mac=x' "${GOOD}"
mfw core-fw mirage-firewall
LQ_MIRAGE_NET_RESTART_FW=none switch; LQ_MIRAGE_NET_RESTART_FW=none bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && ! grep -q -- "--force core-fw" "$SIM/log"' "LQ_MIRAGE_NET_RESTART_FW=none: the mirage firewall left running, by switch and by rollback"
LQ_MIRAGE_NET_RESTART_FW=yes bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "LQ_MIRAGE_NET_RESTART_FW=yes: mirage or none" "$SIM/out"' "LQ_MIRAGE_NET_RESTART_FW: another value refused"
fresh fwfail 'link=down uplink=[none] mac=x' "${GOOD}"
mfw core-fw mirage-firewall
switch; touch "$SIM/fail_start_core-fw"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && ! saved && autostart core-net True && grep -q "could not restart core-fw: qvm-shutdown --wait --force core-fw && qvm-start core-fw" "$SIM/out"' \
   "rollback: a mirage firewall that does not start again: rollback done all the same, says how to start it"
rm -f "$SIM/fail_start_core-fw"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && [ ! -e "$SIM/lqstate/fw-down" ]' "rollback again: starts it"
echo core-fw > "$SIM/lqstate/fw-down"; rm -f "$SIM/running/core-fw" "$SIM/vms/core-fw"; : > "$SIM/log"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "^qvm-start.* core-fw" "$SIM/log" && [ ! -e "$SIM/lqstate/fw-down" ]' "rollback: a firewall removed meanwhile is forgotten"
fresh fwfailswitch 'link=down uplink=[none] mac=x' "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/fail_start_core-fw"
switch; r=$?
ok '[ $r = 1 ] && on core-net-u && up core-net-u && ! up core-fw && ! saved && autostart core-net-u True &&
    tail -n 1 "$SIM/out" | grep -q "^but not running, the qubes behind them without network: core-fw - "' \
   "switch: a mirage firewall that does not start again: switched, but the last line names it, and exit 1"
: > "$SIM/log"; rm -f "$SIM/fail_start_core-fw"; qvm-start core-fw   # by hand, as told
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "firewall:" "$SIM/out" && [ ! -e "$SIM/lqstate/fw-down" ]' "test, once it was started by hand: off the list"
qvm-shutdown core-fw   # on purpose
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "firewall:" "$SIM/out"' "test, halted on purpose after that: no failed test"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && ! up core-fw && [ "$(grep -c "^qvm-start core-fw$" "$SIM/log")" = 1 ]' "rollback: nor is it started"
for how in rollback switch; do
    fresh "fwbyhand$how" "${GOOD}"
    mfw core-fw mirage-firewall; mkdir -p "$SIM/lqstate"; echo core-fw > "$SIM/lqstate/fw-down"   # it runs: started by hand
    [ $how = rollback ] || echo core-tor > "$SIM/netvm/core-fw"
    if [ $how = switch ]; then switch; else bash "$S" rollback > "$SIM/out" 2>&1; fi; r=$?
    ok '[ $r = 0 ] && up core-fw && [ ! -e "$SIM/lqstate/fw-down" ] && ! grep -q "core-fw$" "$SIM/log"' "$how: a firewall started by hand goes off the list, and is not restarted for it"
done
fresh fwfailtry "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/fail_start_core-fw"
LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(pidof_watch)
ok '[ $r = 1 ] && on core-net && up core-net && ! marker && grep -q "^FAIL firewall: core-fw did not start again" "$SIM/out"' \
   "try: a mirage firewall that does not start again is a failed test: rolled back"
waitfor "! alive $w" 10
fresh fwfailwatch "${GOOD}"
mfw core-fw mirage-firewall; LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher)
touch "$SIM/fail_start_core-fw"; bash "$S" extend 1s > /dev/null 2>&1
ok 'waitfor "! alive $w" 40 && on core-net && grep -q "notify-send .*back on core-net, but not running: core-fw (" "$SIM/log"' \
   "a trial's watcher rolls back, a mirage firewall does not start again: its notice names it"
fresh fwtry "${GOOD}"
mfw core-fw mirage-firewall
LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(field watcher)
ok '[ $r = 0 ] && on core-net-u && up core-fw && [ "$(grep -c "^qvm-start core-fw$" "$SIM/log")" = 1 ] &&
    before "--set vault netvm '"'core-net-u'"'" "qvm-shutdown --wait --force core-fw" && before "qvm-start core-fw" "bash -s"' \
   "try: the mirage firewall it moved is restarted too, before the tests"
bash "$S" rollback > /dev/null 2>&1; waitfor "! alive $w" 10
fresh fwint "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/interrupt_in_rollback"   # Ctrl-C while core-fw is shut down
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-fw && up core-net && ! up core-net-u && ! saved && grep -q "interrupted: rolling back to core-net" "$SIM/out"' \
   "switch: Ctrl-C while it restarts a mirage firewall: rolled back, and that firewall runs"
fresh fwinthalted "${GOOD}"
mfw core-fw mirage-firewall; echo 0 > "$SIM/interrupt_on_halt_core-fw"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-fw && up core-net && ! saved && [ ! -e "$SIM/lqstate/fw-down" ]' \
   "switch: Ctrl-C once that firewall has halted: rolled back, and started again"
fresh fwintlong "${GOOD}"
mfw core-fw mirage-firewall; echo 1000 > "$SIM/interrupt_on_halt_core-fw"   # and qubesd gone for good
switch; r=$?; rm -f "$SIM/qubesd_down_calls"
ok '[ $r = 1 ] && ! up core-fw && saved && grep -q "^NOT rolled back" "$SIM/out"' "switch: the same, and qubesd gone: not rolled back"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && ! saved && [ ! -e "$SIM/lqstate/fw-down" ] &&
    grep -q "core-fw: a mirage firewall that an earlier restart left halted, starting it" "$SIM/out"' \
   "rollback after that, a new command: starts the firewall that the switch had halted"
fresh fwmany "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/many_qubes"; mkdir -p "$SIM/lqstate"; echo core-fw > "$SIM/lqstate/fw-down"; rm -f "$SIM/running/core-fw"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && up core-fw && [ ! -e "$SIM/lqstate/fw-down" ]' "rollback among thousands of qubes: a firewall left halted is not taken for a removed one"

# a firewall whose netvm was changed is restarted whichever attempt of the
# rollback goes through, and however an earlier one, or a command, ended
restarts() { [ "$(grep -c "^qvm-start core-fw$" "$SIM/log")" = "$1" ]; }
notrial() { echo "2026-12-17T11:00:01-00:00: [ERROR] [netif] something" >> "$SIM/logs/guest-core-net-u.log"; }   # try's tests fail
due() { grep -q "^core-fw " "$SIM/lqstate/fw-restart" 2>/dev/null; }
fresh fwretry "${GOOD}"
mfw core-fw mirage-firewall; notrial; touch "$SIM/fail_pref_core-net_autostart"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(pidof_watch)
ok '[ $r = 1 ] && on core-net && up core-fw && ! saved && grep -q "the rollback failed (attempt 1 of 5)" "$SIM/out" && ! grep -q "attempt 2" "$SIM/out" && restarts 2 && ! due' \
   "try: the rollback goes through at its second attempt (core-net's autostart): the mirage firewall restarted after it, too"
waitfor "! alive $w" 10
fresh fwretryclient "${GOOD}"
mfw core-fw mirage-firewall; notrial; echo "core-net 1" > "$SIM/fail_set_vault_netvm"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(pidof_watch)
ok '[ $r = 1 ] && on core-net && up core-fw && ! saved && grep -q "the rollback failed (attempt 1 of 5)" "$SIM/out" && restarts 2 && ! due &&
    grep -q "^not back on core-net: vault; fix that, then run .* rollback again$" "$SIM/out"' \
   "try: the same, another qube not reconnected at the first attempt, which names it"
waitfor "! alive $w" 10
fresh fwretryself "${GOOD}"
mfw core-fw mirage-firewall; notrial; echo "core-net 1" > "$SIM/fail_set_core-fw_netvm"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(pidof_watch)
ok '[ $r = 1 ] && on core-net && up core-fw && ! saved && restarts 2 && ! due &&
    outbefore "core-fw: a mirage firewall without a netvm now: not restarted before it has one" "the rollback failed (attempt 1 of 5)"' \
   "try: the same, the firewall itself not reconnected at the first attempt: restarted once it is"
waitfor "! alive $w" 10
fresh fwretryswitch 'link=down uplink=[none]'
mfw core-fw mirage-firewall; echo "True 5" > "$SIM/fail_set_core-net_autostart"
LQ_MIRAGE_NET_WAIT=1 switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-fw && restarts 1 && ! due && tail -n 2 "$SIM/out" | grep -q "^NOT wholly rolled back: the qubes use core-net again, but a later step failed (above)$"' \
   "switch: every attempt fails after the qubes are back: the firewall restarted once, and the end says that they are back"
fresh fwkilled "${GOOD}"
mfw core-fw mirage-firewall; switch; touch "$SIM/kill_on_set_core-net_autostart"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 137 ] && on core-net && restarts 1 && due' "rollback killed after the qubes are back: the firewall is still noted"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && restarts 2 && ! due && ! saved' "rollback again: restarts it"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && restarts 2' "and once only"
fresh fwstuck "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/stuck_shutdown_core-fw"
switch; r=$?
ok '[ $r = 1 ] && on core-net-u && up core-fw && restarts 0 && due && tail -n 1 "$SIM/out" | grep -q "^but not restarted, so their uplink may not follow the move: core-fw - "' \
   "switch: a mirage firewall that does not shut down: switched, but the last line says it was not restarted, and exit 1"
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL firewall: core-fw was not restarted after its netvm was changed" "$SIM/out"' "test: a failed test"
LQ_MIRAGE_NET_RESTART_FW=none LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "firewall:" "$SIM/out"' "test with LQ_MIRAGE_NET_RESTART_FW=none: says nothing of it"
rm -f "$SIM/stuck_shutdown_core-fw"; qvm-shutdown core-fw; qvm-start core-fw   # by hand, as told
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "firewall:" "$SIM/out"' "test, once it was restarted by hand: seen"
fresh fwstucktry "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/stuck_shutdown_core-fw"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(pidof_watch)
ok '[ $r = 1 ] && on core-net && up core-fw && due && ! marker && tail -n 1 "$SIM/out" | grep -q "^could not restart core-fw: "' \
   "try: the same: a failed test, rolled back, and the last line says that it still waits for its restart"
waitfor "! alive $w" 10
rm -f "$SIM/stuck_shutdown_core-fw"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && up core-fw && restarts 1 && ! due && [ ! -e "$SIM/lqstate/fw-down" ]' "rollback after that: restarts it"
fresh fwlate "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/stuck_shutdown_core-fw"; switch
LQ_MIRAGE_NET_PROBE=none bash "$S" test > /dev/null 2>&1
rm -f "$SIM/running/core-fw" "$SIM/stuck_shutdown_core-fw"   # its shutdown goes through later than qvm-shutdown waited
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && grep -q "^qvm-start --skip-if-running core-fw$" "$SIM/log" && [ "$(grep -c -- "--force core-fw" "$SIM/log")" = 1 ] &&
    ! due && [ ! -e "$SIM/lqstate/fw-down" ]' "a firewall that halts later than its shutdown waited: the next command starts it"
fresh fwstuckwatch "${GOOD}"
mfw core-fw mirage-firewall; LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher)
touch "$SIM/stuck_shutdown_core-fw"; bash "$S" extend 1s > /dev/null 2>&1
ok 'waitfor "! alive $w" 40 && on core-net && due && grep -q "notify-send .*back on core-net, but not restarted: core-fw (" "$SIM/log"' \
   "a trial's watcher rolls back, a mirage firewall does not shut down: its notice says that it was not restarted"

# only a firewall whose netvm was changed is restarted
fresh fwrefused "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/fail_pref_core-fw_netvm"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-fw && ! saved && grep -q "switch failed" "$SIM/out" && restarts 0 && ! due' \
   "switch: a mirage firewall that qubesd does not disconnect keeps its uplink: rolled back, and not restarted"
fresh fwrefused2 "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/fail_pref_vault_netvm"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-fw && ! saved && restarts 1 && ! due' "switch: the qube after it is not disconnected: rolled back, that firewall restarted once"
fresh fwboot "${GOOD}"
mfw core-fw mirage-firewall; mkdir -p "$SIM/lqstate"   # it has the xid of the note again, in another boot of dom0
echo "core-fw 1 00000000-0000-0000-0000-000000000000" > "$SIM/lqstate/fw-restart"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && restarts 0 && ! due' "a note from an earlier boot of dom0: over, the firewall not restarted for it"
echo "core-fw 1 $(cat /proc/sys/kernel/random/boot_id)" > "$SIM/lqstate/fw-restart"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && restarts 1 && ! due' "(and one from this boot: restarted)"

# none is forgotten: not when the command is killed, and not because qubesd
# leaves a question open, whichever it is
fresh fwkilledswitch "${GOOD}"
mfw core-fw mirage-firewall; echo core-net-u > "$SIM/kill_on_set_vault_netvm"
switch; r=$?
ok '[ $r != 0 ] && [ "$(cat "$SIM/netvm/core-fw")" = core-net-u ] && [ -z "$(cat "$SIM/netvm/vault")" ] && restarts 0 && due' "switch killed while it connects the qubes: the firewall is noted already"
qvm-prefs vault netvm core-net-u   # by hand
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "^FAIL firewall: core-fw was not restarted after its netvm was changed" "$SIM/out"' "test, the last qube connected by hand: names it"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && restarts 1 && ! due && ! saved' "rollback after that: restarts it"
fresh fwna "${GOOD}"
mfw core-fw mirage-firewall; touch "$SIM/na_core-fw"
switch; r=$?
ok '[ $r = 1 ] && on core-net-u && up core-fw && restarts 0 && due && tail -n 1 "$SIM/out" | grep -q "^but not restarted, so their uplink may not follow the move: core-fw - "' \
   "switch: qubesd cannot tell the firewall's state: switched, the last line says that it was not restarted"
rm -f "$SIM/na_core-fw"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-fw && restarts 1 && ! due' "rollback, once it can: restarts it"
# one qvm-ls after the other fails: nothing is changed, or the firewall is
# restarted, or it stays noted and is named
kept() { on "$1" && up "$1" && restarts "$2" && ! due; }
named() { on "$1" && up "$1" && due && grep -q "^could not restart core-fw: " "$SIM/out"; }
used=0
for i in 0 1 2 3 4 5 6 7; do
    fresh "fwlsswitch$i" "${GOOD}"
    mfw core-fw mirage-firewall; echo "$i 1" > "$SIM/fail_ls"
    switch; r=$?
    [ "$(cat "$SIM/fail_ls")" != "0 0" ] || used=$((used + 1))
    ok '{ [ $r != 0 ] && ! saved && kept core-net 0; } || { [ $r = 0 ] && kept core-net-u 1; } || { [ $r = 1 ] && named core-net-u; }' "switch, qvm-ls fails once, after $i calls"
done
ok '[ $used -ge 4 ] && [ $used -le 7 ]' "(all of a switch's calls of qvm-ls were among them)"
used=0
for i in 0 1 2 3 4 5 6 7; do
    fresh "fwlsback$i" "${GOOD}"
    mfw core-fw mirage-firewall; LQ_MIRAGE_NET_RESTART_FW=none switch; echo "$i 1" > "$SIM/fail_ls"
    bash "$S" rollback > "$SIM/out" 2>&1; r=$?
    [ "$(cat "$SIM/fail_ls")" != "0 0" ] || used=$((used + 1))
    ok '{ [ $r = 3 ] && kept core-net-u 0; } || { [ $r = 0 ] && { kept core-net 1 || named core-net; }; }' "rollback, qvm-ls fails once, after $i calls"
done
ok '[ $used -ge 2 ] && [ $used -le 7 ]' "(all of a rollback's calls of qvm-ls were among them)"
for q in fail_get_vault_netvm na_core-fw; do
    fresh "fwunread_$q" "${GOOD}"
    mfw core-fw mirage-firewall; switch
    qvm-prefs core-fw netvm ''; qvm-prefs vault netvm ''; echo "core-fw vault" > "$SIM/lqstate/clients"; touch "$SIM/$q"
    bash "$S" rollback > "$SIM/out" 2>&1; r=$?
    ok '[ $r = 0 -o $q = na_core-fw ] && on core-net && ! saved' "rollback of qubes left without a netvm: none is forgotten because a question about it fails ($q)"
done
# its xid tells whether a firewall was started since: also one that was
# started while it had no netvm needs its restart, and one without an xid
# is on its way down, not started since
fresh fwagain "${GOOD}"
mfw core-fw mirage-firewall; echo core-fw > "$SIM/restart_on_set_vault_netvm"
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && up core-fw && restarts 1 && ! due' "switch: a mirage firewall that is started again while it has no netvm is restarted all the same"
fresh fwnoxid "${GOOD}"
mfw core-fw mirage-firewall; mkdir -p "$SIM/lqstate"; echo core-fw > "$SIM/lqstate/fw-down"; touch "$SIM/noxid_core-fw"
echo "core-fw 5 $(cat /proc/sys/kernel/random/boot_id)" > "$SIM/lqstate/fw-restart"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && up core-fw && restarts 1 && ! due' "a firewall on its way down, whose xid is not known any more: started again"

# qubesd that stops answering while the clients have no netvm: the rollback
# is tried again, and if that does not help, what is left says so
fresh downshort "${GOOD}"
echo 6 > "$SIM/qubesd_down_on_start_core-net-u"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! saved && grep -q "the rollback failed (attempt 1 of 5): again in 15 s" "$SIM/out"' \
   "switch: qubesd stops answering for a while: the rollback is tried again until it goes through"
fresh downlong "${GOOD}"
touch "$SIM/qubesd_down_on_start_core-net-u"
switch; r=$?
ok '[ $r = 1 ] && on "" && [ "$(grep -c "the rollback failed" "$SIM/out")" = 4 ] &&
    tail -n 2 "$SIM/out" | grep -q "^NOT rolled back: core-net may be down, and these qubes may have no netvm now: core-fw vault *$" &&
    tail -n 1 "$SIM/out" | grep -q "^Once that is repaired and qvm-ls answers, run: .* rollback$"' \
   "switch: qubesd does not come back: the last lines name the qubes without a netvm and the command that repairs it"
rm -f "$SIM/qubesd_down"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! saved' "rollback after that: every qube back on core-net"
fresh downtrial "${GOOD}"
touch "$SIM/qubesd_down_on_start_core-net-u"
LQ_MIRAGE_NET_TRIAL=1h LQ_MIRAGE_NET_RETRY=2 trial; r=$?; w=$(field watcher)
ok '[ $r = 1 ] && grep -q "^The trial.s watcher tries in 2 s, too" "$SIM/out"' "try: qubesd does not come back: the watcher is told to try soon, not at the trial's end"
rm -f "$SIM/qubesd_down"
ok 'waitfor "! alive $w" 40 && on core-net && up core-net && ! marker' "try: the watcher then rolls back once qubesd answers"
# the same, but it stops answering only once the rollback has begun
fresh downlate "${GOOD}"
touch "$SIM/fail_start_core-net-u"; echo 9 > "$SIM/qubesd_down_on_force_core-net-u"
switch; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! saved && grep -q "the rollback failed (attempt 1 of 5): again in 15 s" "$SIM/out"' \
   "switch: qubesd stops answering after the rollback has begun: tried again until it goes through"
fresh downlatetrial "${GOOD}"
touch "$SIM/fail_start_core-net-u" "$SIM/qubesd_down_on_force_core-net-u"
LQ_MIRAGE_NET_TRIAL=1h LQ_MIRAGE_NET_RETRY=2 trial; r=$?; w=$(field watcher)
ok '[ $r = 1 ] && [ "$(grep -c "the rollback failed" "$SIM/out")" = 4 ] && grep -q "^NOT rolled back: core-net may be down" "$SIM/out" &&
    grep -q "^The trial.s watcher tries in 2 s, too" "$SIM/out" && [ "$(ls -d "$SIM"/lqstate/reports/*-rollback-* | wc -l)" = 1 ]' \
   "try: qubesd stops answering after the rollback has begun, for good: tried again, one report, and the watcher told to try soon"
rm -f "$SIM/qubesd_down"
ok 'waitfor "! alive $w" 40 && on core-net && up core-net && ! marker' "try: that watcher, too, rolls back once qubesd answers"

# A question to qubesd that fails is no answer: it is asked again, and then
# nothing is changed. Of a qube that qubesd says nothing about, qvm-ls prints
# "-" and exits 0, as for "none"; its netvm alone can be missing, too.
fresh mute "${GOOD}"
switch; : > "$SIM/log"; touch "$SIM/mute_vault"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 3 ] && on core-net-u && up core-net-u && ! saved && ! grep -q "^qvm-shutdown\|^qvm-start\|--set [^ ]* netvm" "$SIM/log" &&
    tail -n 1 "$SIM/out" | grep -q "qubesd gives no answer about vault (qvm-prefs vault tells more): no qube moved back; .* rollback again$"' \
   "rollback, qubesd says nothing about a qube: no qube moved, that one is named (not forgotten on a core-net-u that halts)"
fresh mute1 "${GOOD}"
switch; echo 1 > "$SIM/mute_vault"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u && ! saved' "the same, once only: asked again, and both are back"
fresh mutenetvm "${GOOD}"
switch; touch "$SIM/mute_netvm_vault"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u && ! saved' "rollback, a qube's netvm alone is missing: it is asked for by itself, and both are back"
fresh mutenetvm2 "${GOOD}"
switch; : > "$SIM/log"; touch "$SIM/mute_netvm_vault" "$SIM/fail_get_vault_netvm"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 3 ] && on core-net-u && up core-net-u && ! saved && ! grep -q "^qvm-shutdown\|^qvm-start\|--set [^ ]* netvm" "$SIM/log" &&
    tail -n 1 "$SIM/out" | grep -q "qubesd gives no answer about vault .*: no qube moved back; .* rollback again$"' \
   "and no answer to that either: no qube moved, that one is named"
rm -f "$SIM/mute_netvm_vault" "$SIM/fail_get_vault_netvm"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u' "rollback again, once qubesd answers: both are back"
fresh muteswitch "${GOOD}"
touch "$SIM/mute_vault"; switch; r=$?
ok '[ $r = 1 ] && untouched && tail -n 1 "$SIM/out" | grep -q "qubesd gives no answer about vault (qvm-prefs vault tells more): nothing switched; .* switch again$"' \
   "switch, qubesd says nothing about a qube: nothing switched, that one is named (not left on a core-net that halts)"
fresh muteswitch2 "${GOOD}"
touch "$SIM/mute_netvm_vault"; switch; r=$?
ok '[ $r = 1 ] && untouched &&
    tail -n 1 "$SIM/out" | grep -q "the qubes on core-net changed while the question stood: named were core-fw, now they are core-fw vault; nothing switched; .* switch again$"' \
   "switch, a qube's netvm alone is missing: nothing switched, that one is named"
fresh mutetry "${GOOD}"
touch "$SIM/mute_vault"; LQ_MIRAGE_NET_PROBE=none trial; r=$?
ok '[ $r = 1 ] && untouched && tail -n 1 "$SIM/out" | grep -q "no answer about vault .*: nothing switched; .* try again$"' "try, the same: nothing switched, no trial"
# "Proceed?" can stand for long: what counts is what is so after it
for how in switch try; do
    fresh "latenew$how" "${GOOD}"
    touch "$SIM/vms/work" "$SIM/running/work"
    late "^  - if anything fails" qvm-prefs work netvm core-net
    setsid -w bash "$S" $how < "$W/late" > "$SIM/out" 2>&1; r=$?; wait $!
    ok '[ $r = 1 ] && untouched && [ "$(cat "$SIM/netvm/work")" = core-net ] &&
        tail -n 1 "$SIM/out" | grep -q "named were core-fw vault, now they are core-fw vault work; nothing switched; .* $how again$"' \
       "$how, a qube set to core-net while \"Proceed?\" stood: nothing switched (it would have been left without a network)"
done
fresh latemoved "${GOOD}"
touch "$SIM/running/core-tor"
late "^  - if anything fails" qvm-prefs core-fw netvm core-tor
setsid -w bash "$S" switch < "$W/late" > "$SIM/out" 2>&1; r=$?; wait $!
ok '[ $r = 1 ] && [ "$(cat "$SIM/netvm/core-fw")" = core-tor ] && [ "$(cat "$SIM/netvm/vault")" = core-net ] && up core-net && ! up core-net-u && ! saved &&
    tail -n 1 "$SIM/out" | grep -q "named were core-fw vault, now they are vault; nothing switched; .* switch again$"' \
   "switch, a qube taken from core-net while \"Proceed?\" stood: nothing switched, it stays where it was set to"
fresh silentready "${GOOD}"
echo "0 99" > "$SIM/no_answers"; switch; r=$?
ok '[ $r = 1 ] && untouched && ! grep -q "install first" "$SIM/out" &&
    tail -n 1 "$SIM/out" | grep -q "could not list the qubes (does qubesd answer?): nothing switched; .* switch again$"' \
   "switch while qubesd does not answer: says so, not that core-net-u does not exist"
fresh silentready2 "${GOOD}"
echo "0 2" > "$SIM/no_answers"; switch; r=$?
ok '[ $r = 0 ] && on core-net-u && up core-net-u && ! up core-net' "the same twice only: asked again, and switched"
# core-net-u gets its link: one question that fails is not its end
fresh blipstart 'link=down uplink=[none] mac=x' "${GOOD}"
echo 1 > "$SIM/blip_core-net-u"; switch; r=$?
ok '[ $r = 0 ] && on core-net-u && up core-net-u && ! saved' "switch, core-net-u seen stopped once before its link is up: asked again, no rollback"
fresh downhealthy 'link=down uplink=[none] mac=x' "${GOOD}"
echo 3 > "$SIM/down_after_status"; switch; r=$?
ok '[ $r = 0 ] && on core-net-u && up core-net-u && ! saved' "switch, qubesd silent for three questions before the link is up: not taken for core-net-u stopping"
# keep, extend and test during a trial (its watcher asks qubesd, too: gone here)
fresh keepask "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher); kill "$w"; waitfor "! alive $w" 5
: > "$SIM/log"; echo "0 99" > "$SIM/no_answers"
bash "$S" keep > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && marker && on core-net-u && ! everset core-net-u True && ! everset core-net False &&
    tail -n 1 "$SIM/out" | grep -q "qubesd does not say whether core-net-u runs: still a trial (back to core-net at about [0-9:]*); .* keep again$"' \
   "keep while qubesd does not answer: says so, still a trial"
e=$(field ends); bash "$S" extend 2h > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && marker && [ "$(field ends)" = "$e" ] &&
    tail -n 1 "$SIM/out" | grep -q "qubesd does not say whether core-net-u runs: the trial.s end is as it was; .* extend again$"' "extend, the same"
echo "0 1" > "$SIM/no_answers"
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -q "^PASS running" "$SIM/out"' "test, one question that fails: core-net-u is not said to have stopped"
echo "0 3" > "$SIM/no_answers"
bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "^FAIL" "$SIM/out" && grep -q "^WARN running: qubesd does not say whether core-net-u runs" "$SIM/out" && grep -q "^PASS status" "$SIM/out"' \
   "test, no answer to that at all: a warning, and the rest is tested"
touch "$SIM/fail_dmesg"; bash "$S" test > "$SIM/out" 2>&1; r=$?; rm -f "$SIM/fail_dmesg"
ok '[ $r = 0 ] && grep -q "^SKIP iommu: xl dmesg could not be read" "$SIM/out" && ! grep -q "^PASS iommu" "$SIM/out"' "test, xl dmesg fails: not taken for no DMA faults"
rm -f "$SIM/no_answers"; echo "True 1" > "$SIM/fail_set_core-net-u_autostart"
bash "$S" keep > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && marker && autostart core-net True && ! autostart core-net-u True &&
    tail -n 1 "$SIM/out" | grep -q "autostart of core-net-u not set: still a trial (.*); .* keep again$"' \
   "keep, core-net-u's autostart cannot be set: still a trial, and it says what to type"
echo "0 1" > "$SIM/no_answers"
bash "$S" keep > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! marker && on core-net-u && autostart core-net-u True && ! autostart core-net True' "keep, one question that fails: asked again, and kept"
fresh autostart4 "${GOOD}"
switch; echo "False 1" > "$SIM/fail_set_core-net-u_autostart"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && on core-net && up core-net && ! up core-net-u && saved &&
    grep -q "core-net-u may still autostart, and take the NIC from core-net when dom0 starts: run .* rollback again, or qvm-prefs core-net-u autostart False" "$SIM/out"' \
   "rollback, core-net-u's autostart cannot be cleared: the qubes are back, not said to be done, the command named"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! autostart core-net-u True && ! saved' "rollback again: cleared"

# suspend: halted before, started again after, with the firewalls behind it
U() { echo "$SIM/systemd/lq-mirage-net-suspend.service"; }
C() { echo "$SIM/lqstate/lq-mirage-net.sh"; }
mark() { [ -e "$SIM/lqstate/suspended" ]; }
fresh suspend 'link=down uplink=[none] mac=x' "${GOOD}"
mfw core-fw mirage-firewall
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && grep -qx "ExecStart=/bin/bash $(C) sleep-pre" "$(U)" && grep -qx "ExecStop=/bin/bash $(C) sleep-post" "$(U)" &&
    grep -qx "Before=sleep.target qubes-suspend.service" "$(U)" && grep -qx "WantedBy=sleep.target" "$(U)" && grep -qx "Type=oneshot" "$(U)" &&
    grep -qx "RemainAfterExit=yes" "$(U)" && grep -qx "StopWhenUnneeded=yes" "$(U)" &&
    grep -qx "TimeoutStartSec=[0-9]*" "$(U)" && grep -qx "TimeoutStopSec=[0-9]*" "$(U)" &&
    grep -q "\"LQ_MIRAGE_NET_HALT_TIME=60\" \"LQ_MIRAGE_NET_START_TIME=180\" \"LQ_MIRAGE_NET_HOOK_LOCK_WAIT=60\"" "$(U)" &&
    grep -q "\"LQ_MIRAGE_NET_VM=core-net-u\" \"LQ_NET_VM=core-net\" \"LQ_MIRAGE_NET_STATE=$SIM/lqstate\"" "$(U)" &&
    grep -q "^systemctl enable lq-mirage-net-suspend.service$" "$SIM/log" && cmp -s "$S" "$(C)" &&
    before "--set core-net-u autostart" "systemctl enable lq-mirage-net-suspend.service"' \
   "switch: the suspend hook, before qubesd's own and in sleep.target, running a copy of the script, enabled once autostart is moved"
bash "$S" check > "$SIM/out" 2>&1
ok 'grep -q "^== $(U): core-net-u halted before dom0 suspends, started again on resume" "$SIM/out"' "check: shows the suspend hook"
: > "$SIM/log"
bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && mark && grep -q "^qvm-shutdown --wait --force --timeout 60 core-net-u$" "$SIM/log" && on core-net-u && up core-fw' \
   "sleep-pre: core-net-u halted (forced: its clients stay on it), marked for resume"
echo 1 > "$(aspmf)"   # dom0's suspend gives the NIC back its boot-time config
: > "$SIM/log"
bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && up core-net-u && ! up core-net && ! mark && [ "$(cat "$(aspmf)")" = 0 ] && on core-net-u' \
   "sleep-post: core-net-u started again, ASPM L1.2 off again"
ok 'grep -q "^qvm-shutdown --wait --force core-fw$" "$SIM/log" && grep -q "^qvm-start core-fw$" "$SIM/log" && up core-fw &&
    before "qvm-start core-net-u" "qvm-shutdown --wait --force core-fw" &&
    grep -q "core-fw: a mirage firewall (kernel mirage-firewall), restarting it: its uplink may not follow core-net-u.s restart after resume" "$SIM/out"' \
   "sleep-post: then the mirage firewall behind it restarted, and says why"
: > "$SIM/log"
bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "^qvm-start" "$SIM/log" && grep -q "was not halted for the suspend: nothing to do" "$SIM/out"' \
   "sleep-post with no suspend before it: nothing"
rm -f "$SIM/running/core-net-u"; touch "$SIM/lqstate/suspended"
bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! mark && grep -q "core-net-u is not running: nothing to do" "$SIM/out"' "sleep-pre with core-net-u down: nothing, and no resume start"
touch "$SIM/running/core-net-u"
bash "$(C)" sleep-pre > /dev/null 2>&1; touch "$SIM/running/core-net"
bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && ! mark && grep -q "core-net is running: core-net-u not started" "$SIM/out"' \
   "sleep-post with core-net running: core-net-u not started"
rm -f "$SIM/running/core-net"; touch "$SIM/running/core-net-u"
bash "$(C)" sleep-pre > /dev/null 2>&1; touch "$SIM/fail_start_core-net-u"; : > "$SIM/log"
bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && [ "$(grep -c "^resume: core-net-u did not start (try [123] of 3)" "$SIM/out")" = 3 ] &&
    grep -q "did not start: the qubes behind it are without network; lq-mirage-net.sh rollback goes back to core-net" "$SIM/out" &&
    ! grep -q -- "--force core-fw" "$SIM/log"' \
   "sleep-post: core-net-u that will not start: 3 tries, then says how to go back; no firewall restarted"
rm -f "$SIM/fail_start_core-net-u"; touch "$SIM/running/core-net-u"
# another command holds the lock: the hook waits LQ_MIRAGE_NET_HOOK_LOCK_WAIT, then goes on
flock "$SIM/lqstate" /usr/bin/sleep 6 & lk=$!; /usr/bin/sleep 0.5
LQ_MIRAGE_NET_HOOK_LOCK_WAIT=1 bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && mark && grep -q "^suspend: another lq-mirage-net command held the lock for 1 s: going on without it" "$SIM/out"' \
   "sleep-pre while another command holds the lock: waits 1 s (LQ_MIRAGE_NET_HOOK_LOCK_WAIT), then halts core-net-u all the same"
wait $lk
bash "$(C)" sleep-post > /dev/null 2>&1
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && [ ! -e "$(U)" ] && grep -q "^systemctl disable lq-mirage-net-suspend.service$" "$SIM/log"' \
   "rollback: the suspend hook disabled and removed"
fresh suspendls 'link=down uplink=[none] mac=x' "${GOOD}"
mfw core-fw mirage-firewall; switch
bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && due' "sleep-pre: the mirage firewall behind core-net-u is noted, to be restarted on resume"
: > "$SIM/log"; echo "0 99" > "$SIM/fail_ls"
bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?; rm -f "$SIM/fail_ls"
ok '[ $r = 0 ] && up core-net-u && restarts 0 && named core-net-u' "sleep-post, qubesd does not list the qubes: it is named, and stays noted"
LQ_MIRAGE_NET_PROBE=none bash "$S" test > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && tail -n 3 "$SIM/out" | grep -q "core-fw"' "test after that: names it"
: > "$SIM/log"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && kept core-net 1' "rollback after that: restarts it"
# core-net-u runs through no suspend because a question failed
for n in 1 3; do
    fresh "suspendask$n" "${GOOD}"
    switch; echo "0 $n" > "$SIM/no_answers"
    bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?
    ok '[ $r = 0 ] && ! up core-net-u && mark && ! grep -q "not running" "$SIM/out" && { [ $n = 1 ] ||
        grep -q "^suspend: qubesd does not say whether core-net-u runs: halting it all the same$" "$SIM/out"; }' \
       "sleep-pre, qubesd silent for $n question(s): core-net-u halted all the same, and noted"
    bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?
    ok '[ $r = 0 ] && up core-net-u && ! mark' "sleep-post after that: started again"
done
fresh suspenddown "${GOOD}"
switch; touch "$SIM/qubesd_down"
bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?; rm -f "$SIM/qubesd_down"
ok '[ $r = 0 ] && up core-net-u && mark && grep -q "^suspend: core-net-u would not stop" "$SIM/out"' "sleep-pre, qubesd does not answer at all: says that core-net-u did not stop, and notes it"
: > "$SIM/log"; bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && up core-net-u && ! mark && grep -q "^resume: core-net-u was not halted before the suspend: restarting it" "$SIM/out" &&
    before "qvm-shutdown --wait" "qvm-start core-net-u"' "sleep-post: a core-net-u that went through the suspend with the NIC is restarted"
fresh suspendtrialask "${GOOD}"
LQ_MIRAGE_NET_PROBE=none LQ_MIRAGE_NET_TRIAL=1h trial; w=$(field watcher); echo "0 99" > "$SIM/no_answers"
bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?; h=0; up core-net-u || h=1; rm -f "$SIM/no_answers"
ok '[ $r = 0 ] && [ $h = 1 ] && grep -q "^suspend: not back on core-net (above): halting core-net-u all the same; .* rollback$" "$SIM/out"' \
   "sleep-pre in a trial, qubesd silent: no rollback, but core-net-u is halted"
ok 'waitfor "! marker && on core-net && up core-net" 30' "after resume the trial's watcher rolls back"
fresh suspendnone 'link=down uplink=[none] mac=x' "${GOOD}"
LQ_MIRAGE_NET_SUSPEND=none switch; r=$?
ok '[ $r = 0 ] && on core-net-u && [ ! -e "$(U)" ] && ! grep -q "enable lq-mirage-net-suspend" "$SIM/log"' "LQ_MIRAGE_NET_SUSPEND=none: no suspend hook"
LQ_MIRAGE_NET_SUSPEND=yes bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && grep -q "LQ_MIRAGE_NET_SUSPEND=yes: restart or none" "$SIM/out"' "LQ_MIRAGE_NET_SUSPEND: another value refused"
fresh suspendtrial "${GOOD}"
LQ_MIRAGE_NET_TRIAL=1h trial; r=$?; w=$(field watcher)
bash "$(C)" sleep-pre > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u && ! marker && ! mark && grep -q "a trial is under way: back to core-net first" "$SIM/out" &&
    waitfor "! alive $w" 10' \
   "sleep-pre during a trial: rolled back to core-net, the trial over"
bash "$S" check > "$SIM/out" 2>&1
ok '[ -e "$(U)" ] && grep -q "left by a suspend that ended a trial, or a switch that did not finish: .* rollback removes it" "$SIM/out"' \
   "after that: the hook stays (it does nothing with core-net-u down), and check says how to remove it"
bash "$(C)" sleep-post > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! up core-net-u && on core-net' "sleep-post after it: core-net-u not started"

# What core-net-u says is its own text: cut short, printable, and never at
# the start of a line where the script's own words are
fresh flood "${GOOD}"; touch "$SIM/status_flood"
short() { [ "$(wc -c < "$1")" -lt "${2:-20000}" ] && ! LC_ALL=C grep -q "[^[:print:]]" "$1"; }
switch; r=$?
ok '[ $r = 0 ] && on core-net-u && short "$SIM/out" && ! grep -q "forged\|xxxxxxxxxx" "$SIM/out" && grep -qxF "core-net-u: ${GOOD}" "$SIM/out"' \
   "switch while NetStatus answers with 50 MB and lines like the script's: its first line only"
bash "$S" status > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && short "$SIM/out" && grep -qxF "core-net-u: ${GOOD}" "$SIM/out" && ! grep -q "^done:\|^PASS\|^x" "$SIM/out"' \
   "status then: 4 KB of it, each line marked as core-net-u's"
rm -f "$SIM/status_flood"
{ echo "Solo5: Bindings version v0.9.3"; echo "== a heading of the script"; printf 'rm\033[2J\n'; head -c 10000000 /dev/zero | tr '\0' y; echo; echo last; } > "$SIM/logs/guest-core-net-u.log"
cp "$SIM/logs/guest-core-net-u.log" "$SIM/logs/guest-core-net-u-dm.log"
bash "$S" logs > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && short "$SIM/out" && [ "$(grep -c "^  last" "$SIM/out")" = 2 ] && [ "$(grep -c "^==" "$SIM/out")" = 3 ]' \
   "logs with a line of 10 MB in them: cut short, the qubes' lines indented"
bash "$S" collect > "$SIM/out" 2>&1; r=$?; d=$(ls -1d "$SIM"/lqstate/reports/*/ | tail -n 1)
ok '[ $r = 0 ] && short "$d/console.log" && short "$d/dm.log" && grep -q "^last" "$d/console.log" && grep -q "^link=1000" "$d/netstatus.txt"' \
   "collect then: the logs it keeps are cut short too"
bash "$S" rollback > /dev/null 2>&1

# uninstall: everything install, switch and collect put in dom0, but never the
# network of a qube
fresh uninstall "${GOOD}"
B="$SIM/build"; mkdir -p "$B" "$SIM/tmp"; export TMPDIR="$SIM/tmp"
{ head -c 514 /dev/zero; printf 'HdrS'; head -c 506 /dev/zero; } > "$B/vmlinuz"
{ printf '\177ELF'; head -c 4092 /dev/zero; } > "$B/initramfs"
head -c 8192 /dev/zero > "$B/modules.img"
(cd "$B" && sha256sum vmlinuz initramfs modules.img > SHA256SUMS)
bash "$S" install buildqube "$B" > /dev/null 2>&1
removed() { [ ! -e "$SIM/vms/core-net-u" ]; }
unremoved() { ! removed && [ -e "$SIM/kdir/vmlinuz" ] && [ -e "$SIM/policy.d/30-lq-mirage-net.policy" ] && [ -d "$SIM/lqstate" ]; }
uninstall() { echo "${ANSWER:-}" | bash "$S" uninstall "$@" > "$SIM/out" 2>&1; }
switch
uninstall --yes; r=$?
ok '[ $r != 0 ] && unremoved && on core-net-u && up core-net-u && grep -q "still on core-net-u: core-fw vault - .* rollback first" "$SIM/out"' \
   "uninstall while switched: refused, names the qubes on core-net-u"
bash "$S" collect > /dev/null 2>&1
echo "core-fw" > "$SIM/lqstate/clients"; uninstall --yes; r=$?
ok '[ $r != 0 ] && unremoved && grep -q "a switch is not over: .* rollback first" "$SIM/out"' "uninstall after a switch that did not finish: refused"
bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && on core-net && unremoved && grep -q "its policy ($SIM/policy.d/30-lq-mirage-net.policy) stay: .* uninstall removes them" "$SIM/out"' \
   "rollback: says that the qube, its kernel and its policy stay, and what removes them"
echo True > "$SIM/prefs/core-net-u/autostart"; uninstall --yes; r=$?
ok '[ $r != 0 ] && unremoved && grep -q "core-net-u runs, or starts with dom0" "$SIM/out"' "uninstall while core-net-u autostarts: refused"
echo False > "$SIM/prefs/core-net-u/autostart"
touch "$SIM/qubesd_down"; uninstall --yes; r=$?; rm -f "$SIM/qubesd_down"
ok '[ $r != 0 ] && unremoved && grep -q "could not list the qubes (does qubesd answer?): nothing was removed; .* uninstall again$" "$SIM/out"' "uninstall while qubesd does not answer: refused"
# qubesd goes away while the question stands
late "^to remove" touch "$SIM/qubesd_down"
bash "$S" uninstall < "$W/late" > "$SIM/out" 2>&1; r=$?; wait $!; rm -f "$SIM/qubesd_down"
ok '[ $r != 0 ] && unremoved && grep -q "^to remove" "$SIM/out" && tail -n 1 "$SIM/out" | grep -q "could not list the qubes (does qubesd answer?): nothing was removed"' \
   "uninstall, qubesd gone while the question stood: nothing removed"
touch "$SIM/fail_get_core-net-u_autostart"; uninstall --yes; r=$?; rm -f "$SIM/fail_get_core-net-u_autostart"
ok '[ $r != 0 ] && unremoved && grep -q "could not read whether core-net-u autostarts" "$SIM/out"' "uninstall, core-net-u's autostart cannot be read: refused"
ANSWER=n uninstall; r=$?
ok '[ $r != 0 ] && unremoved && grep -q "^to remove: qube core-net-u .*$SIM/lqstate" "$SIM/out"' "uninstall: lists what goes, and asks"
bash "$S" uninstall < /dev/null > "$SIM/out" 2>&1; r=$?
ok '[ $r != 0 ] && unremoved && grep -q "nothing was removed" "$SIM/out"' "uninstall with nobody to answer: nothing removed"
touch "$SIM/vms/other" "$SIM/kdir/mine"; mkdir -p "$SIM/prefs/other"; echo mirage-net > "$SIM/prefs/other/kernel"
echo "core-fw 1 boot" > "$SIM/lqstate/fw-restart"; echo core-fw > "$SIM/lqstate/fw-down"
ANSWER=y uninstall; r=$?
ok '[ $r = 0 ] && removed && [ -z "$(ls "$SIM/policy.d")" ] && [ ! -e "$SIM/lqstate" ] && [ -z "$(ls "$SIM/systemd" 2>/dev/null)" ] &&
    on core-net && up core-net && autostart core-net True' \
   "uninstall: the qube, the policy, the units and the state are gone, core-net as it was"
ok '[ -e "$SIM/kdir/vmlinuz" ] && grep -q "$SIM/kdir stays: it is the kernel of other" "$SIM/out"' "uninstall: a kernel that another qube uses stays"
echo other-kernel > "$SIM/prefs/other/kernel"; uninstall --yes; r=$?
ok '[ $r = 0 ] && [ "$(ls "$SIM/kdir")" = mine ] && [ ! -e "$SIM/lqstate" ]' "uninstall again: the kernel goes too, a file of somebody else's stays"
fresh uninstallmany "${GOOD}"
touch "$SIM/many_qubes"; uninstall --yes; r=$?
ok '[ $r = 0 ] && removed && grep -q "^core-net-u is uninstalled$" "$SIM/out"' "uninstall among thousands of qubes: core-net-u is found, and removed"

# whose kernel it is, and which qubes there are, only from an answer
fresh uninstallmute "${GOOD}"
bash "$S" install buildqube "$B" > /dev/null 2>&1
touch "$SIM/vms/other"; mkdir -p "$SIM/prefs/other"; echo mirage-net > "$SIM/prefs/other/kernel"
touch "$SIM/mute_other"; uninstall --yes; r=$?; rm -f "$SIM/mute_other"
ok '[ $r != 0 ] && unremoved && tail -n 1 "$SIM/out" | grep -q "qubesd gives no answer about other (qvm-prefs other tells more): nothing was removed; .* uninstall again$"' \
   "uninstall, qubesd says nothing about a qube: nothing removed, that one is named (the kernel may be its own)"
touch "$SIM/mute_kernel_other" "$SIM/fail_get_other_kernel"; uninstall --yes; r=$?; rm -f "$SIM/fail_get_other_kernel"
ok '[ $r != 0 ] && unremoved && tail -n 1 "$SIM/out" | grep -q "qubesd does not say which kernel other has: nothing was removed; .* uninstall again$"' \
   "or nothing about its kernel alone: nothing removed"
uninstall --yes; r=$?
ok '[ $r = 0 ] && removed && [ -e "$SIM/kdir/vmlinuz" ] && grep -q "$SIM/kdir stays: it is the kernel of other" "$SIM/out"' \
   "its kernel missing from qvm-ls, but qvm-prefs tells it: removed, the kernel that other uses stays"
fresh installask "${GOOD}"
bash "$S" install buildqube "$B" > /dev/null 2>&1
opts='--ipv4=192.168.1.9/24 --ipv4-gateway=192.168.1.1'; echo "$opts" > "$SIM/prefs/core-net-u/kernelopts"
: > "$SIM/log"; echo "0 1" > "$SIM/no_answers"
bash "$S" install buildqube "$B" > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && ! grep -q "^qvm-create" "$SIM/log" && [[ "$(cat "$SIM/prefs/core-net-u/kernelopts")" == *"$opts"* ]]' \
   "install again, one question that fails: the qube is not taken for a new one, its static address stays"
echo "$opts" > "$SIM/prefs/core-net-u/kernelopts"; : > "$SIM/log"; echo "0 3" > "$SIM/no_answers"
bash "$S" install buildqube "$B" > "$SIM/out" 2>&1; r=$?; rm -f "$SIM/no_answers"
ok '[ $r = 1 ] && ! grep -q "^qvm-create" "$SIM/log" && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "$opts" ] &&
    tail -n 1 "$SIM/out" | grep -q "qubesd does not say whether core-net-u exists: the kernel is in place, the qube as it was; .* install again$"' \
   "install again, no answer to that at all: the qube is left as it was, and it says so"
touch "$SIM/fail_get_core-net-u_kernelopts"
bash "$S" install buildqube "$B" > "$SIM/out" 2>&1; r=$?; rm -f "$SIM/fail_get_core-net-u_kernelopts"
ok '[ $r = 1 ] && [ "$(cat "$SIM/prefs/core-net-u/kernelopts")" = "$opts" ] && tail -n 1 "$SIM/out" | grep -q "could not read core-net-u.s kernelopts"' \
   "install again, its kernelopts cannot be read: a static address in them is not written over"

. "$T/guard.sh"

echo "SUMMARY ${passes} passed, ${fails} failed"
exit $((fails > 0))
