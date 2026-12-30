# The recovery service (guard), sourced by run.sh: GUARD_ONLY=1 run.sh runs
# this alone.
export LQ_MIRAGE_NET_GUARD_POLL=1 LQ_MIRAGE_NET_GUARD_SOON=1 LQ_MIRAGE_NET_GUARD_SETTLE=1
GU() { echo "$SIM/systemd/lq-mirage-net-guard.service"; }
# switched for good, the guard on and watching (as its unit would start it)
guarded() {
    fresh "$@"; switch
    bash "$S" guard on > "$SIM/out" 2>&1 || return 1
    guard_go
}
guard_go() {
    LQ_MIRAGE_NET_WAIT=${GW:-10} LQ_MIRAGE_NET_RETRY=1 setsid bash "$SIM/lqstate/lq-mirage-net.sh" guard-run > "$SIM/guard" 2>&1 < /dev/null &
    GPID=$!; echo $GPID > "$SIM/guard_pid"; : > "$SIM/log"
    said "answers: watching it"
}
said() { local i; for i in {1..200}; do ! grep -q -- "$1" "$SIM/guard" || return 0; /usr/bin/sleep 0.1; done; return 1; }
ended() { local i; for i in {1..200}; do kill -0 $GPID 2>/dev/null || return 0; /usr/bin/sleep 0.1; done; return 1; }
guard_end() { kill $GPID 2>/dev/null; wait $GPID 2>/dev/null; return 0; }
boots() { echo "Solo5: Bindings version v0.9.3" >> "$SIM/logs/guest-core-net-u.log"; }
gone() { rm -f "$SIM/running/core-net-u"; echo stop >> "$SIM/events"; }   # it stops, whoever did it
crash() { printf '%s\n' "Solo5: trap: type=#PF ec=0x0 rip=0x1" "Solo5: ABORT: cpu_x86_64.c:181: Fatal trap" >> "$SIM/logs/guest-core-net-u.log"; gone; }
starts() { grep -c "^qvm-start core-net-u\$" "$SIM/log"; }
alone() { [ "$(starts)" = 0 ] && ! grep -q "^qvm-start.* core-net\$\|^qvm-kill\|^qvm-pci\|netvm\|autostart" "$SIM/log"; }
told() { grep "^notify-send" "$SIM/log" | grep -q -- "$1"; }

fresh offbydefault "${GOOD}"; switch
ok '[ ! -e "$(GU)" ] && ! grep -qi "guard" "$SIM/out" "$SIM/log"' "guard: off unless asked for"
bash "$S" guard > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -qx "guard: off" "$SIM/out"' "guard status: off"
bash "$S" guard on > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && grep -qx "User=$(id -un)" "$(GU)" && grep -qx "ExecStart=/bin/bash $SIM/lqstate/lq-mirage-net.sh guard-run" "$(GU)" &&
    grep -qx "Restart=on-failure" "$(GU)" && grep -q "^systemctl enable lq-mirage-net-guard.service" "$SIM/log" && cmp -s "$S" "$SIM/lqstate/lq-mirage-net.sh"' \
   "guard on: its unit, run as the user from a copy of the script"
bash "$S" guard off > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ ! -e "$(GU)" ] && grep -q "^systemctl disable --now lq-mirage-net-guard.service" "$SIM/log" && on core-net-u && up core-net-u' \
   "guard off: the unit stopped and removed, core-net-u left as it is"
bash "$S" guard on > /dev/null 2>&1; bash "$S" rollback > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ ! -e "$(GU)" ] && on core-net' "rollback: turns the guard off"
bash "$S" guard on > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && [ ! -e "$(GU)" ] && grep -q "does not stand in for core-net" "$SIM/out"' "guard on after a rollback: refused"
bash "$S" uninstall --yes > "$SIM/out" 2>&1; r=$?
ok '[ $r = 0 ] && [ -z "$(ls "$SIM/systemd")" ] && [ ! -e "$SIM/lqstate" ]' "uninstall after a guard: nothing left"
fresh guardtrial "${GOOD}"; echo y | bash "$S" try > /dev/null 2>&1
bash "$S" guard on > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && [ ! -e "$(GU)" ] && grep -q "a trial is under way" "$SIM/out"' "guard on in a trial: refused"
bash "$S" rollback > /dev/null 2>&1
fresh guardpy "${GOOD}"; switch; touch "$SIM/no_qubesadmin"
bash "$S" guard on > "$SIM/out" 2>&1; r=$?
ok '[ $r = 1 ] && [ ! -e "$(GU)" ] && grep -q "qubesadmin.events is missing" "$SIM/out"' "guard on without qubesadmin: refused"

guarded guardcrash "${GOOD}"; r=$?
ok '[ $r = 0 ]' "guard: watches once core-net-u has answered"
echo mirage-fw > "$SIM/prefs/core-fw/kernel" 2>/dev/null || { mkdir -p "$SIM/prefs/core-fw"; echo mirage-fw > "$SIM/prefs/core-fw/kernel"; }
echo True > "$SIM/prefs/core-fw/provides_network"
echo 1 > "$SIM/sys/bus/pci/devices/0000:57:00.0/link/l1_2_aspm"
bash "$S" status > "$SIM/out" 2>&1; ok 'grep -q "^guard: on; it started core-net-u again 0 times" "$SIM/out"' "status: shows the guard"
crash; said "runs again"; r=$?
ok '[ $r = 0 ] && up core-net-u && ! up core-net && on core-net-u && [ "$(starts)" = 1 ] && told "crashed and was started again" &&
    ! grep -q "^qvm-pci .*assign\|^qvm-pci .*attach\|autostart" "$SIM/log"' "a crash: core-net-u started again, once, and the desktop told"
ok 'grep -q "^qvm-shutdown --wait --force core-fw$" "$SIM/log" && grep -q "^qvm-start core-fw$" "$SIM/log" && up core-fw &&
    [ "$(cat "$SIM/sys/bus/pci/devices/0000:57:00.0/link/l1_2_aspm")" = 0 ]' "then the mirage firewall behind it, and ASPM L1.2 off again"
ok 'ls "$SIM"/lqstate/reports/*-crashed-*/console.log > /dev/null 2>&1' "the crash's evidence saved"
boots; crash; ended; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u && autostart core-net True && autostart core-net-u False && [ "$(starts)" = 1 ] &&
    [ ! -e "$(GU)" ] && told "again, within 10 minutes: back on core-net. The guard is off"' \
   "a second crash within 10 minutes: back to core-net, the guard off and ended"
ok '! pgrep -f "tail -n 0 -f $SIM/events" > /dev/null' "its listener is gone too"

guarded guardday "${GOOD}"
u=$(awk '{print int($1)}' /proc/uptime); b=$(cat /proc/sys/kernel/random/boot_id)
printf '%s\n' "$b $((u - 700))" "$b $((u - 800))" "other-boot $((u - 5))" > "$SIM/lqstate/guard-restarts"
crash; said "runs again"; r=$?; guard_end
ok '[ $r = 0 ] && up core-net-u' "a third crash in a day, 10 minutes after the last: started again"
printf '%s\n' "$b $((u - 700))" "$b $((u - 800))" "$b $((u - 900))" > "$SIM/lqstate/guard-restarts"
boots; guard_go; crash; ended; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && [ "$(starts)" = 0 ] && told "more than 3 times in a day: back on core-net"' "a fourth: back to core-net"

guarded guardnostart "${GOOD}"; touch "$SIM/fail_start_core-net-u"; crash; ended; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && [ "$(starts)" = 1 ] && told "did not come back: back on core-net"' "a crash, and it does not start again: one try, then core-net"
GW=2 guarded guardmute "${GOOD}"; crash; echo 1000 > "$SIM/hush_core-net-u"; ended; r=$?
ok '[ $r = 0 ] && on core-net && up core-net && ! up core-net-u' "a crash, it starts but never answers: core-net"
guarded guardnoway "${GOOD}"; touch "$SIM/fail_start_core-net-u" "$SIM/fail_start_core-net"; crash; ended; r=$?
ok '[ $r = 0 ] && [ "$(grep -c "^qvm-start --skip-if-running core-net$" "$SIM/log")" -le 6 ] && [ ! -e "$(GU)" ] && told "FAILED: qubes may have no network"' \
   "neither starts: three attempts at the way back, says so, and ends"

guarded guardhang "${GOOD}"; echo 3 > "$SIM/hush_core-net-u"; said "(3 of 5)"; /usr/bin/sleep 3
ok 'alone && ! told .' "three questions without an answer, then one: nothing done"
echo 6 > "$SIM/hush_core-net-u"; said "runs again"; r=$?
ok '[ $r = 0 ] && grep -q "^qvm-kill core-net-u" "$SIM/log" && [ "$(starts)" = 1 ] && up core-net-u && told "hung and was started again"' "no answer five times in a row: killed and started again"
guard_end

# what the user, or another command, did on purpose
guarded guardshut "${GOOD}"; crash() { :; }
PATH="$W/bin:$PATH" qvm-shutdown --wait --force core-net-u; /usr/bin/sleep 5
ok 'alone && ! told . && ! up core-net-u && ! up core-net && kill -0 $GPID' "qvm-shutdown of core-net-u: left alone"
qvm-start core-net-u; said "was started"; for i in 1 2 3 4 5; do [ "$(grep -c "answers: watching" "$SIM/guard")" = 2 ] || /usr/bin/sleep 1; done
ok '[ "$(grep -c "answers: watching" "$SIM/guard")" = 2 ]' "started again by hand: watched again"
: > "$SIM/log"; boots; qvm-kill core-net-u; said "no mark of a crash"; /usr/bin/sleep 2
ok '[ "$(starts)" = 0 ] && ! up core-net-u && ! up core-net && told "so I left it alone"' "qvm-kill of core-net-u: left alone, only says so"
guard_end
eval 'crash() { printf "%s\n" "Solo5: solo5_exit(2) called" >> "$SIM/logs/guest-core-net-u.log"; gone; }'
guarded guardasked "${GOOD}"; echo pre >> "$SIM/events"; crash; /usr/bin/sleep 5
ok 'alone && ! told .' "it crashes while it shuts down as asked: left alone"
guard_end
guarded guardhungshut "${GOOD}"; echo 1000 > "$SIM/hush_core-net-u"; said "(2 of 5)"; echo pre >> "$SIM/events"; /usr/bin/sleep 7
ok 'alone && ! told . && up core-net-u' "a hung one that somebody is shutting down: left to them"
guard_end
guarded guardpause "${GOOD}"; echo 1000 > "$SIM/hush_core-net-u"; touch "$SIM/na_core-net-u"; /usr/bin/sleep 8
ok 'alone && ! told .' "qubesd does not say how it is (or it is paused): left alone"
guard_end
guarded guardqubesd "${GOOD}"; touch "$SIM/qubesd_down"; /usr/bin/sleep 8; rm -f "$SIM/qubesd_down"
ok 'alone && ! told .' "qubesd does not answer: left alone"
pkill -f "tail -n 0 -f $SIM/events"; ended; r=$?
ok '[ $r = 0 ] && grep -q "the connection to qubesd ended" "$SIM/guard" && alone' "qubesd's connection ends: so does the guard (systemd starts it again)"
guarded guardrollback "${GOOD}"; bash "$S" rollback > "$SIM/out" 2>&1; r=$?; ended; r2=$?
ok '[ $r = 0 ] && [ $r2 = 0 ] && on core-net && up core-net && ! up core-net-u && [ "$(starts)" = 0 ]' "rollback by hand, the guard running: core-net, and the guard ends"
guarded guardrace "${GOOD}"
# a crash while a rollback holds the lock: the guard waits, then leaves it
exec 7< "$SIM/lqstate"; flock 7; crash; /usr/bin/sleep 4
ok '[ "$(starts)" = 0 ]' "a crash while another command is under way: waits for it"
touch "$SIM/running/core-net"; rm -f "$SIM/running/core-net-u"; exec 7<&-; said "left alone"; r=$?
ok '[ $r = 0 ] && [ "$(starts)" = 0 ] && ! up core-net-u && up core-net' "and does nothing once core-net runs"
guard_end
guarded guardsleep "${GOOD}"; bash "$SIM/lqstate/lq-mirage-net.sh" sleep-pre > "$SIM/out" 2>&1; crash; /usr/bin/sleep 4
ok '[ "$(starts)" = 0 ] && ! up core-net-u && ! told .' "halted for a suspend: left alone"
boots; bash "$SIM/lqstate/lq-mirage-net.sh" sleep-post > "$SIM/out" 2>&1; /usr/bin/sleep 4
ok '[ "$(starts)" = 1 ] && up core-net-u && ! told .' "resume starts it, once, not the guard"
guard_end
guarded guardlate "${GOOD}"; guard_end; crash
LQ_MIRAGE_NET_RETRY=1 setsid bash "$SIM/lqstate/lq-mirage-net.sh" guard-run > "$SIM/guard" 2>&1 < /dev/null & GPID=$!; /usr/bin/sleep 6
ok 'alone && ! told . && kill -0 $GPID' "core-net-u down already when the guard starts: left alone"
guard_end
fresh guardnoev "${GOOD}"; switch; touch "$SIM/no_events"
bash "$S" guard-run > "$SIM/guard" 2>&1; r=$?
ok '[ $r = 1 ] && grep -q "no events from qubesd: fake: no qubesd" "$SIM/guard"' "guard without qubesd's events: does not watch"
unset LQ_MIRAGE_NET_GUARD_POLL LQ_MIRAGE_NET_GUARD_SOON LQ_MIRAGE_NET_GUARD_SETTLE
