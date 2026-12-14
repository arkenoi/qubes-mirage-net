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
for c in qvm-check qvm-ls qvm-create qvm-prefs qvm-start qvm-shutdown qvm-pci qvm-run qvm-features qubes-prefs \
         lspci sudo xl sleep qubes-policy-lint; do
    ln -sf "$T/fake" "$W/bin/$c"
done
export PATH="$W/bin:$PATH"
passes=0 fails=0
ok() {  # condition, name
    if eval "$1"; then echo "PASS $2"; passes=$((passes + 1)); else echo "FAIL $2 [$1]"; fails=$((fails + 1)); fi
}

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
    mkdir -p "$d/0000:00:1c.4" "$d/0000:57:00.0" "$d/0000:00:14.3"; echo 87 > "$d/0000:00:1c.4/secondary_bus_number"
    if [ "${R43:-}" = 1 ]; then touch "$SIM/r43"; nic=dom0_00_1c.4-00_00.0; fi
    echo "core-net|no-strict-reset=True" > "$SIM/assign_${nic}"
    echo "core-net|no-strict-reset=True" > "$SIM/assign_dom0_00_14.3"
    export LQ_MIRAGE_NET_STATE="$SIM/lqstate" LQ_MIRAGE_NET_KDIR="$SIM/kdir" LQ_MIRAGE_NET_SYSFS="$SIM/sys"
    export LQ_MIRAGE_NET_POLICY_DIR="$SIM/policy.d"
    mkdir -p "$SIM/policy.d"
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
    for i in $(seq 100); do up core-net && ! up core-net-u && autostart core-net True && break; /usr/bin/sleep 0.1; done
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
unset TMPDIR

echo "SUMMARY ${passes} passed, ${fails} failed"
exit $((fails > 0))
