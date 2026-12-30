#!/bin/bash
# lq-mirage-net -- run in dom0. Swap liteqube's core-net (the netvm holding
# the physical NIC) for the qubes-mirage-net unikernel, for a wired Intel
# I225/I226 NIC, without touching core-net itself.
#
#   lq-mirage-net.sh check                      # read-only: Qubes, NIC, IOMMU, who uses core-net
#   lq-mirage-net.sh install BUILD_QUBE [DIR]   # kernel dir -> /var/lib/qubes/vm-kernels; create core-net-u
#   lq-mirage-net.sh switch [PCI_DEV]           # NIC + core-net's clients -> core-net-u
#                                               # (PCI_DEV as qvm-pci names it; R4.2's dom0:57_00.0 also works on R4.3)
#   lq-mirage-net.sh status                     # qrexec liteqube.NetStatus (never starts the qube)
#   lq-mirage-net.sh logs                       # consoles and the boot shim's lines
#   lq-mirage-net.sh aspm                       # ASPM L1.2 off on the NIC's link (switch does it)
#   lq-mirage-net.sh guard on|off|status        # a dom0 service that brings the network back after
#                                               # core-net-u crashes (off unless turned on; see below)
#   lq-mirage-net.sh rollback                   # clients back to core-net
#   lq-mirage-net.sh uninstall [--yes]          # remove core-net-u, its kernel, its policy and the
#                                               # saved state (reports too); after rollback only
#
# A trial, to test a build and go back by itself:
#   lq-mirage-net.sh try [BUILD_QUBE [DIR]]     # install (with BUILD_QUBE), switch, test; rolled
#                                               # back after LQ_MIRAGE_NET_TRIAL (15m) unless kept
#   lq-mirage-net.sh keep                       # end the trial, keeping core-net-u (autostart moves)
#   lq-mirage-net.sh extend [DURATION]          # more time: 30m, 90s, 1h (default the trial's length)
#   lq-mirage-net.sh test                       # the checks try runs, again (PASS/WARN/FAIL/SKIP)
#   lq-mirage-net.sh rollback                   # end the trial now, back to core-net
#   lq-mirage-net.sh collect                    # save NetStatus, the logs and xl dmesg now
#   lq-mirage-net.sh report [QUBE]              # send the saved evidence to QUBE (default: the build qube)
#
# DIR defaults to /home/user/devel/qubes-mirage-net/hvmboot/kernel in
# BUILD_QUBE (made by "make kernel-dir" in hvmboot/). install copies files
# from BUILD_QUBE into dom0, which trusts BUILD_QUBE as installing any
# kernel does; the checksums only catch a broken copy. Run again on an
# existing core-net-u, install updates its kernel, memory and vcpus but keeps
# its kernelopts (a static --ipv4=..., say) and autostart;
# LQ_MIRAGE_NET_KERNELOPTS sets kernelopts (default --logs=*:info), and
# LQ_MIRAGE_NET_NAME=NAME puts --net-name=NAME in them (see below).
#
# switch connects the clients only once core-net-u reports a link and an
# address (liteqube.NetStatus, up to LQ_MIRAGE_NET_WAIT seconds, default
# 90). Its qvm-start of core-net-u may take LQ_MIRAGE_NET_START_TIME (180)
# seconds. If that does not happen, or any step after the first client is
# disconnected fails or is interrupted (Ctrl-C, a closed terminal), it rolls
# back to core-net. That rollback, and the rollback command, ignore Ctrl-C
# and a closed terminal (bash ignores Ctrl-\ too: it ends only the command
# running then; kill -KILL stops it). rollback moves back the qubes that use
# core-net-u, and those an unfinished switch had moved; it leaves alone a
# qube whose netvm was set to something else since. It shuts core-net-u
# down (killed if that fails), and kills it if core-net cannot start while
# core-net-u runs (a start that qubesd went on with after switch stopped
# waiting for it), then starts core-net once more. If an unfinished switch
# had begun to shut core-net down, rollback waits until core-net has halted
# (up to LQ_MIRAGE_NET_HALT_TIME, 60 seconds, then kills it) before it
# starts it: a qube going down reads as running, and would not be started
# again. Not if core-net serves a running qube: then it was not going down.
# A question to qubesd that fails (dom0 restarts it in an update) is asked
# up to 3 times, a second apart, and is never taken for a "no". Without an
# answer, also when qubesd says nothing about one qube (which is named then),
# switch, try and uninstall change nothing and rollback moves no qube; each
# says what to type next. switch and try look again once "Proceed?" is
# answered: if core-net's qubes are not the ones shown, nothing is switched.
# Once core-net-u has started, switch and try turn ASPM L1.2 off on the
# NIC's PCIe link (the I226 drops frames while its link wakes from it; a
# guest cannot change it), and put a drop-in in
# /etc/systemd/system/qubes-vm@core-net-u.service.d that does it again
# when core-net-u autostarts at boot (rollback removes it). aspm does it
# by hand (after a restart of dom0 with core-net-u started by hand).
# LQ_MIRAGE_NET_ASPM=keep leaves the link alone.
# switch, try and rollback restart each qube they moved that is a running
# mirage firewall (provides_network, a kernel whose name has "mirage" in it):
# a mirage firewall's uplink (fw-net's) was seen to stay dead after its
# netvm went away and came back, until it restarted. The qubes behind it lose their
# network for that while; Qubes connects them again once it is up.
# LQ_MIRAGE_NET_RESTART_FW=none leaves them running as they are. One that
# does not start again, or could not be shut down: switch names it last and
# exits 1 (core-net-u keeps the network), and for try it is a failed test.
# They are noted as their netvm is changed, until they (or dom0) have been
# restarted: what one command, or one attempt of a rollback, leaves undone,
# the next one does.
#
# Connection notifications: core-net-u calls liteqube.SignalWifi (dom0) as
# core-net does, and liteqube.TorSetAP+NAME (core-tor) only with a network
# name: core-tor deletes Tor's state (its guards) when NAME differs from the
# name it has stored, so give that one (liteqube's wired core-net stores its
# interface, such as eth0):
#   LQ_MIRAGE_NET_NAME=$(qvm-run --no-gui -u root --pass-io core-tor \
#     'cat /rw/config/tor/ap' < /dev/null | head -c 64) lq-mirage-net.sh install ...
# (this starts core-tor if it is halted). install writes the qrexec policy
# for them, /etc/qubes/policy.d/30-lq-mirage-net.policy. core-net-u takes
# qrexec calls from dom0 only, so while switched core-tor's
# liteqube.WifiRequestAP to core-net is refused, without a popup
# (30-lq-mirage-net-switched.policy, removed by rollback), rather than
# starting core-net. The Tor qube is LQ_MIRAGE_NET_TOR (default core-tor),
# for install and switch alike.
#
# try switches as switch does (it asks first), but leaves autostart alone:
# after a restart of dom0, core-net autostarts as before, and the qubes the
# trial moved still name core-net-u as their netvm (status and check say
# so; rollback moves them back). But a qube that autostarts and reaches the
# network through one of them (an AppVM on fw-net, say) starts core-net-u
# at boot, which races core-net for the NIC: roll back after such a
# restart before anything else. try starts a watcher (setsid, its output
# in /var/lib/qubes/lq-mirage-net/watch.log) before the first client is
# disconnected, and does not switch if the watcher does not start. The
# watcher rolls back once the trial's time is up (counted from when the
# clients are connected, in /proc/uptime seconds: dom0's clock is set
# from a qube behind this network), or once core-net-u has stopped (qubesd
# answering), unless keep or rollback came first. If its rollback fails,
# it tries twice more, LQ_MIRAGE_NET_RETRY (60) seconds apart, and tells
# dom0's desktop how each attempt went. A rollback that cannot begin (qubesd
# does not answer, or not about every qube, or its list cannot be saved)
# moves no qube and exits 3.
# One that a failed switch or try began is tried 5 times, 15 seconds
# apart, however it failed: the switch may have left qubes without a netvm.
# After that a trial's watcher goes on trying, as above.
# The watcher rolls back with sudo and no terminal: if sudo asks for a
# password there, it does not start, and try does not switch. If it stops
# other than at the trial's end (a signal other than KILL, a failure), it
# tells the desktop that nothing will roll back by itself. Then try runs test, and rolls back at
# once if a check fails (LQ_MIRAGE_NET_ON_FAIL=stay: leave it up until the
# time is up).
# During a trial, install is refused, and keep and extend refuse a switch
# that did not finish.
#
# test reports: liteqube.NetStatus and the counters that should stay 0; the
# unikernel's console since its boot; IOMMU (DMA) fault lines for the NIC
# in xl dmesg that were not there when the trial started; and a probe: a disposable (lq-mirage-net-probe, from
# LQ_MIRAGE_NET_PROBE, default qubes-prefs default_dispvm; none: no probe)
# connected straight to core-net-u, so a Linux netfront (made with no
# netvm, started, then connected: it never starts core-net-u), that
# resolves LQ_MIRAGE_NET_PROBE_HOST (www.qubes-os.org), connects to its
# port 443 and, with curl, fetches it over HTTPS (and
# LQ_MIRAGE_NET_PROBE_URL, for a speed), within LQ_MIRAGE_NET_PROBE_TIME
# (300) seconds (330 more with a URL). LQ_MIRAGE_NET_KILL_TEST=1 then has the probe send UDP to its
# gateway and kills it while it sends. Every rollback first saves that
# evidence (NetStatus is gone once the qube stops) under
# /var/lib/qubes/lq-mirage-net/reports (the last 10 are kept); report sends
# a qube only what it has not sent it before.
#
# core-net-u is an HVM (PCI passthrough needs one): its stubdomain's QEMU
# boots hvmboot's vmlinuz with the unikernel as the initramfs, both read
# from the kernel's modules.img. Memory: 48 MB guest (LQ_MIRAGE_NET_MEM)
# + a 96 MiB stubdomain (LQ_MIRAGE_NET_STUBDOM_MEM, the qube's stubdom_mem;
# "default": libxl's 128), no VGA. On the hardware, with the unikernel's
# defaults (space_overhead 80, an 8192-entry NAT table), a night of torrents
# peaked at 23 MB of a 64 MB guest's arena, and a 48 MB guest held at 48%
# free; the stubdomain held at 96 MiB.
#
# Suspend: the unikernel cannot suspend itself, and qubesd's suspend hook
# (qubes-suspend.service) suspends or pauses every running qube. switch,
# try and keep write lq-mirage-net-suspend.service, ordered before it: VM is
# halted before dom0 suspends (also if qubesd does not say whether it runs)
# and, after resume (systemd stops the two units in reverse order: once
# qubesd has resumed the other qubes), started again,
# ASPM L1.2 turned off again, and the mirage firewalls it serves restarted
# (as after rollback). During a trial a suspend rolls back first, and the
# hook stays (check says so). LQ_MIRAGE_NET_SUSPEND=none: no such hook.
# rollback removes it. Not yet run on the hardware.
#
# guard on: lq-mirage-net-guard.service. If core-net-u, once kept (or
# switched to), crashes or stops answering, it is started again, and the
# mirage firewalls behind it restarted; if it does not come back, or crashes
# again within 10 minutes, or a fourth time in a day, the network goes back
# to core-net, once, as rollback does, and the guard is off. It leaves
# core-net-u alone after a qvm-shutdown, a rollback, for a suspend, in a
# trial and at dom0's shutdown, and after a stop that shows no mark of a
# crash (a qvm-kill): of that it only tells the desktop. A core-net-u that
# answers but carries no traffic is not noticed.
#
# EXPERIMENTAL. Written in an AppVM; NOT YET RUN on a real dom0.
set -euo pipefail

# for the messages: "$0 ${CMD} again"
CMD=${1:-}
KERNEL=${LQ_MIRAGE_NET_KERNEL:-mirage-net}
KDIR=${LQ_MIRAGE_NET_KDIR:-/var/lib/qubes/vm-kernels/${KERNEL}}
VM=${LQ_MIRAGE_NET_VM:-core-net-u}
OLD=${LQ_NET_VM:-core-net}
MEM=${LQ_MIRAGE_NET_MEM:-48}
STUBDOM_MEM=${LQ_MIRAGE_NET_STUBDOM_MEM:-96}
LABEL=${LQ_LABEL:-gray}
WAIT=${LQ_MIRAGE_NET_WAIT:-90}
# Largest file install copies from the build qube (modules.img is 32 MiB).
MAXFILE=${LQ_MIRAGE_NET_MAXFILE:-$((64 << 20))}
# Non-empty, or Qubes passes no -append and the stubdomain boots no kernel.
# A static address instead of DHCP:
#   --ipv4=192.168.1.10/24 --ipv4-gw=192.168.1.1 --ipv4-dns=192.168.1.1
KOPTS=${LQ_MIRAGE_NET_KERNELOPTS:---logs=*:info}
# As liteqube's NET_NO_STRICT_RESET (2.Network/install.sh) for core-net.
NO_STRICT_RESET=${LQ_NET_NO_STRICT_RESET:-True}
STATE=${LQ_MIRAGE_NET_STATE:-/var/lib/qubes/lq-mirage-net}
SYSFS=${LQ_MIRAGE_NET_SYSFS:-/sys}
POLICY_DIR=${LQ_MIRAGE_NET_POLICY_DIR:-/etc/qubes/policy.d}
POLICY=${POLICY_DIR}/30-lq-mirage-net.policy
SWITCHED=${POLICY_DIR}/30-lq-mirage-net-switched.policy
# The qube that gets liteqube.TorSetAP (core-net-u's --tor-qube must match).
TOR=${LQ_MIRAGE_NET_TOR:-core-tor}
# The network's name for --net-name, if install is to set it.
NAME=${LQ_MIRAGE_NET_NAME:-}
# The NIC, as qvm-pci names it, when switch or try is given none.
DEV=${LQ_MIRAGE_NET_DEV:-}
# A trial's length: N or Nm minutes, Ns seconds, Nh hours.
TRIAL=${LQ_MIRAGE_NET_TRIAL:-15m}
# After a failed test, try rolls back (rollback) or leaves it up (stay).
ON_FAIL=${LQ_MIRAGE_NET_ON_FAIL:-rollback}
# test's probe: a disposable of this template (dispvm: qubes-prefs
# default_dispvm; none: no probe), named PROBE_VM while it runs.
PROBE=${LQ_MIRAGE_NET_PROBE:-dispvm}
PROBE_VM=${LQ_MIRAGE_NET_PROBE_VM:-lq-mirage-net-probe}
PROBE_HOST=${LQ_MIRAGE_NET_PROBE_HOST:-www.qubes-os.org}
PROBE_URL=${LQ_MIRAGE_NET_PROBE_URL:-}
KILL_TEST=${LQ_MIRAGE_NET_KILL_TEST:-}
# Seconds between the watcher's attempts at a rollback that failed (3 in all)
RETRY_S=${LQ_MIRAGE_NET_RETRY:-60}
# Seconds the probe may take (330 more with LQ_MIRAGE_NET_PROBE_URL)
PROBE_TIME=${LQ_MIRAGE_NET_PROBE_TIME:-300}
# Seconds switch's qvm-start of VM may take (qvm-start has no limit of its own)
START_S=${LQ_MIRAGE_NET_START_TIME:-180}
# Seconds rollback waits for OLD to halt, if a switch had begun to shut it down
HALT_S=${LQ_MIRAGE_NET_HALT_TIME:-60}
# The NIC's PCIe link: l1.2-off turns ASPM L1.2 off once VM has started
# (aspm_l12_off); keep leaves it as dom0 has it
ASPM_MODE=${LQ_MIRAGE_NET_ASPM:-l1.2-off}
RESTART_FW=${LQ_MIRAGE_NET_RESTART_FW:-mirage}
SUSPEND_MODE=${LQ_MIRAGE_NET_SUSPEND:-restart}
# seconds the suspend hook waits for another command's lock, then goes on without it
HOOK_LOCK_S=${LQ_MIRAGE_NET_HOOK_LOCK_WAIT:-60}
# where aspm_boot_hook puts its drop-in for VM's autostart unit
SYSTEMD_DIR=${LQ_MIRAGE_NET_SYSTEMD_DIR:-/etc/systemd/system}
DROPIN_DIR=${SYSTEMD_DIR}/qubes-vm@${VM}.service.d
DROPIN=${DROPIN_DIR}/30-lq-mirage-net-aspm.conf
# the suspend hook (suspend_hook)
SLEEP_UNIT_NAME=lq-mirage-net-suspend.service
SLEEP_UNIT=${SYSTEMD_DIR}/${SLEEP_UNIT_NAME}
# the recovery service (guard): seconds between two looks at VM, and after a
# look that found something wrong; how many in a row without an answer are a
# hang; seconds after the guard's start before it acts; and when it goes
# back to OLD: a second crash within WINDOW seconds, or more than DAY a day
GUARD_UNIT_NAME=lq-mirage-net-guard.service
GUARD_UNIT=${SYSTEMD_DIR}/${GUARD_UNIT_NAME}
GUARD_LOG=${STATE}/guard-restarts
GUARD_POLL_S=${LQ_MIRAGE_NET_GUARD_POLL:-30}
GUARD_SOON_S=${LQ_MIRAGE_NET_GUARD_SOON:-5}
GUARD_MISSES=${LQ_MIRAGE_NET_GUARD_MISSES:-5}
GUARD_SETTLE_S=${LQ_MIRAGE_NET_GUARD_SETTLE:-120}
GUARD_WINDOW_S=600
GUARD_DAY=3
LOGDIR=${LQ_MIRAGE_NET_LOGDIR:-/var/log/xen/console}
TRIALF=${STATE}/trial
# the mirage firewalls being restarted (restart_mirage_fws), one a line
FW_DOWN=${STATE}/fw-down
# those that have to be, as their netvm was changed (note_fws): a line each,
# with the xid it runs under and dom0's boot (xids begin again with it)
FW_STALE=${STATE}/fw-restart
# VM was halted for a suspend: start it on resume
SLEEP_MARK=${STATE}/suspended
REPORTS=${STATE}/reports
REPORTS_KEEP=10
# The script itself: try runs the watcher from a copy of it
SELF=$(realpath -- "${BASH_SOURCE[0]}")
SUPPORTED_IDS="8086:15f2 8086:15f3 8086:3100 8086:15f8 8086:15f7 8086:3101 8086:5502 8086:3102 8086:5503 8086:0d9f 8086:125b 8086:125c 8086:125d 8086:125e 8086:125f 8086:15fd"

die() { echo "lq-mirage-net: $*" >&2; exit 1; }
# A rollback that stops before it has moved any qube (the watcher says so)
die_unchanged() { echo "lq-mirage-net: $*" >&2; exit 3; }
# A failed write (a closed terminal) must not stop a rollback: || true
run() { echo "+ $*" || true; "$@"; }
# Text that came from a qube, without terminal control sequences.
printable() { tr -cd '[:print:]\n'; }
# What VM answers to liteqube.NetStatus (stderr as the caller has it), or
# nothing. It is VM's text, so: 10 seconds, 4096 bytes, printable, and
# whoever shows it says whose it is on every line.
# --no-autostart: a qube that stopped must not come back up unnoticed.
# < /dev/null: under timeout, a read from the terminal would stop the call
# (SIGTTIN), and a key pressed now would stall every poll.
ask_status() {
    timeout 10 qvm-run --no-autostart --pass-io --no-gui --service "${VM}" liteqube.NetStatus < /dev/null 9<&- \
        | head -c 4096 | printable || true
}
# The status itself: the first line of it, or "" if there was none
netstatus() { ask_status 2> /dev/null | sed -n 1p; }
# The last LINES of a console log, which a qube wrote (without line ends, if
# it likes): 2 MB and 2000 characters a line at most, printable
log_tail() { sudo tail -c 2000000 "$2" 2>/dev/null | tail -n "$1" | printable | cut -c 1-2000 || true; }
# LC_ALL=C: in another locale [A-Za-z] can match letters such as é
is_qube_name() { local LC_ALL=C; [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_.-]{0,30}$ ]]; }
for q in "${VM}" "${OLD}" "${TOR}" "${PROBE_VM}"; do is_qube_name "${q}" || die "${q}: not a qube name"; done
# A duration: N or Nm minutes, Ns seconds, Nh hours -> seconds; 1 if not one
secs_of() {
    local LC_ALL=C n
    [[ "$1" =~ ^([0-9]{1,6})([smh]?)$ ]] || return 1
    n=$((10#${BASH_REMATCH[1]}))
    [ "${n}" -gt 0 ] || return 1
    case "${BASH_REMATCH[2]}" in s) echo "${n}" ;; h) echo $((n * 3600)) ;; *) echo $((n * 60)) ;; esac
}
TRIAL_S=$(secs_of "${TRIAL}") || die "LQ_MIRAGE_NET_TRIAL=${TRIAL}: a duration such as 15m, 90s or 1h"
[[ "${RETRY_S}" =~ ^[0-9]{1,5}$ ]] || die "LQ_MIRAGE_NET_RETRY=${RETRY_S}: seconds"
[[ "${PROBE_TIME}" =~ ^[1-9][0-9]{0,4}$ ]] || die "LQ_MIRAGE_NET_PROBE_TIME=${PROBE_TIME}: seconds"
[[ "${START_S}" =~ ^[1-9][0-9]{0,4}$ ]] || die "LQ_MIRAGE_NET_START_TIME=${START_S}: seconds"
[[ "${HALT_S}" =~ ^[1-9][0-9]{0,4}$ ]] || die "LQ_MIRAGE_NET_HALT_TIME=${HALT_S}: seconds"
case "${ASPM_MODE}" in l1.2-off|keep) ;; *) die "LQ_MIRAGE_NET_ASPM=${ASPM_MODE}: l1.2-off or keep" ;; esac
case "${SUSPEND_MODE}" in restart|none) ;; *) die "LQ_MIRAGE_NET_SUSPEND=${SUSPEND_MODE}: restart or none" ;; esac
[[ "${HOOK_LOCK_S}" =~ ^[0-9]+$ ]] || die "LQ_MIRAGE_NET_HOOK_LOCK_WAIT=${HOOK_LOCK_S}: seconds"
case "${STUBDOM_MEM}" in
    default) ;;
    *[!0-9]*|'') die "LQ_MIRAGE_NET_STUBDOM_MEM=${STUBDOM_MEM}: MiB (64 to 1024) or default" ;;
    *) [ "${STUBDOM_MEM}" -ge 64 ] && [ "${STUBDOM_MEM}" -le 1024 ] \
           || die "LQ_MIRAGE_NET_STUBDOM_MEM=${STUBDOM_MEM}: MiB (64 to 1024) or default" ;;
esac
case "${RESTART_FW}" in mirage|none) ;; *) die "LQ_MIRAGE_NET_RESTART_FW=${RESTART_FW}: mirage or none" ;; esac
case "${ON_FAIL}" in rollback|stay) ;; *) die "LQ_MIRAGE_NET_ON_FAIL=${ON_FAIL}: rollback or stay" ;; esac
# They go into the probe's shell script, between single quotes
is_host() { local LC_ALL=C; [[ "$1" =~ ^[A-Za-z0-9.-]{1,253}$ ]]; }
is_url() { local LC_ALL=C re='^https?://[A-Za-z0-9._~:/?#@!$&()*+,;=%-]+$'; [[ "$1" =~ ${re} ]]; }
is_host "${PROBE_HOST}" || die "LQ_MIRAGE_NET_PROBE_HOST: a host name"
[ -z "${PROBE_URL}" ] || is_url "${PROBE_URL}" \
    || die "LQ_MIRAGE_NET_PROBE_URL: an http(s) URL without quotes, spaces or brackets"
# as the unikernel takes --net-name
# core-tor makes a directory of it: not . or ..
is_net_name() { local LC_ALL=C; [[ "$1" =~ ^[A-Za-z0-9_.-]{1,31}$ ]] && [ "$1" != . ] && [ "$1" != .. ]; }
# it may come from core-tor (see the top): shown flattened and cut short
[ -z "${NAME}" ] || is_net_name "${NAME}" \
    || die "LQ_MIRAGE_NET_NAME $(printf '%s' "${NAME:0:64}" | LC_ALL=C tr -cd '[:print:]'): 1 to 31 of A-Z a-z 0-9 _ - ., and not . or .."

# A kernel option word that sets --net-name: Cmdliner takes any unambiguous
# prefix of an option, and among core-net-u's options --ne already is one.
net_name_word() { local k=${1%%=*} o=--net-name; [ "${#k}" -ge 4 ] && [ "${k}" = "${o:0:${#k}}" ]; }
has_net_name() {
    local -a w; local o
    read -ra w <<< "$1"
    for o in "${w[@]}"; do net_name_word "${o}" && return 0; done
    return 1
}

# Kernel options $1 with --net-name=$2 in place of any --net-name they had.
with_net_name() {
    local -a w; local o out="" skip=""
    read -ra w <<< "$1"
    for o in "${w[@]}"; do
        if [ -n "${skip}" ]; then skip=""; continue; fi
        if net_name_word "${o}"; then
            case "${o}" in *=*) ;; *) skip=1 ;; esac   # its value is the next word
            continue
        fi
        out="${out:+${out} }${o}"
    done
    echo "${out:+${out} }--net-name=$2"
}

# A qrexec policy file from stdin: shown, checked, put in place. A policy
# file that does not parse makes dom0 deny every qrexec call, so it is
# checked with qubes-policy-lint (in R4.2 and R4.3) and then renamed into
# place: no half-written file is ever read. 1 (nothing changed) on failure.
write_policy() {
    # at the end of a pipeline, in a subshell of its own: a dead terminal
    # or "| tee" must not kill it halfway (and leave its temp file)
    trap '' PIPE
    local file=$1 tmp; tmp=$(mktemp)
    cat > "${tmp}"
    echo "qrexec policy ${file}:"; sed 's/^/  /' "${tmp}"
    if ! command -v qubes-policy-lint >/dev/null 2>&1; then
        echo "  (no qubes-policy-lint in dom0: not checked)"
    elif ! qubes-policy-lint - < "${tmp}"; then
        echo "${file}: qubes-policy-lint refused it; not written" >&2
        rm -f "${tmp}"; return 1
    fi
    # ".new": not a *.policy name, so never read half-written
    if ! run sudo install -m 0644 "${tmp}" "${file}.new" || ! run sudo mv -f "${file}.new" "${file}"; then
        sudo rm -f "${file}.new"; rm -f "${tmp}"; return 1
    fi
    rm -f "${tmp}"
}

# R4.3 splits persistent PCI assignment out of attach ("assign --required");
# R4.2 has "attach --persistent".
pci_assign() {
    local vm=$1 dev=$2 opts=()
    [ "${NO_STRICT_RESET}" = "True" ] && opts=(--option no-strict-reset=true)
    if qvm-pci assign --help >/dev/null 2>&1; then
        run qvm-pci assign --required "${opts[@]}" "${vm}" "${dev}"
    else
        run qvm-pci attach --persistent "${opts[@]}" "${vm}" "${dev}"
    fi
}

# Questions to qubesd. One that fails is no answer: qvm-check exits 1 for a
# "no" and for a qubesd that does not answer (restarted by a dom0 update,
# say) alike, and qvm-ls prints "-" for what it was not told, as for "none".
# So they are asked up to 3 times, a second apart, and what is not known
# then is told from a "no".

# What COMMAND... prints; 1 if it failed each time
ask() {
    local i out
    for i in 1 2 3; do
        [ "${i}" = 1 ] || sleep 1
        if out=$("$@" 2>/dev/null); then printf '%s\n' "${out}"; return 0; fi
    done
    return 1
}
# QUBE's state, in Q_NOW, from one answer: what qvm-ls calls it (Running,
# Halted, Halting, Paused, ...), "gone" (there is no such qube), "unknown"
# (qubesd lists it, but says no state), or "" (no answer)
Q_NOW=""
ask_state() {
    local i list
    for i in 1 2 3; do
        [ "${i}" = 1 ] || sleep 1
        Q_NOW=""
        list=$(qvm-ls --raw-data --fields NAME,STATE 2>/dev/null) && [ -n "${list}" ] || continue
        Q_NOW=$(awk -F'|' -v n="$1" '($1 "") == n {s = $2; f = 1} END {print (f ? s : "gone")}' <<< "${list}")
        case "${Q_NOW}" in ""|-|NA) Q_NOW=unknown ;; *) return 0 ;; esac
    done
    return 0
}
# Does QUBE run (a qube going down does)? Is there such a qube? 0 yes, 1 no, 2 not known
is_running() { ask_state "$1"; case "${Q_NOW}" in ""|unknown) return 2 ;; Halted|gone) return 1 ;; esac; }
is_there() { ask_state "$1"; case "${Q_NOW}" in "") return 2 ;; gone) return 1 ;; esac; }

# NAME is a line of stdin, or the first field of one (qvm-ls --raw-data),
# compared as it is. To the end: with grep -q, which stops at the first
# match, what still writes a long list fails, and pipefail makes that a "no".
has_name() { awk -F'|' -v n="$1" '($1 "") == n {f = 1} END {exit !f}'; }

clients_of() {
    qvm-ls --raw-data --fields NAME,NETVM | awk -F'|' -v n="$1" '$2 == n {print $1}'
}

# Every qube, in QUBES, a line each: NAME|STATE|XID|PROVIDES_NETWORK|KERNEL|
# NETVM|CLASS ("-": none). All that a decision needs from one answer: of
# several questions one may fail, as while qubesd restarts, and that reads as
# "not running", "no firewall" or "no netvm". 1 if qubesd did not answer, or
# not about every qube: for one that it says nothing about, qvm-ls prints "-"
# in the netvm's column too, as for "none". PROVIDES_NETWORK tells the two
# apart: True or False in every answer (dom0 and a RemoteVM have none).
# Then QUBES is what there was of it, and UNREAD names those qubes.
QUBES="" UNREAD=""
all_qubes() {
    local i
    for i in 1 2 3; do
        [ "${i}" = 1 ] || sleep 1
        UNREAD=""
        QUBES=$(qvm-ls --raw-data --fields NAME,STATE,XID,PROVIDES_NETWORK,KERNEL,NETVM,CLASS 2>/dev/null) || QUBES=""
        [ -n "${QUBES}" ] || continue
        UNREAD=$(awk -F'|' '$4 != "True" && $4 != "False" && $7 != "AdminVM" && $7 != "RemoteVM" {printf "%s ", $1}' <<< "${QUBES}")
        [ -n "${UNREAD}" ] || return 0
    done
    return 1
}
# QUBE's property PROP asked for by itself, into column COL of QUBES; 1 (and
# QUBE in UNREAD) without an answer
fill_in() {
    local v
    v=$(ask qvm-prefs -- "$1" "$3") || { UNREAD+="$1 "; return 1; }
    [ -n "${v}" ] && [ "${v}" != None ] || return 0
    QUBES=$(awk -F'|' -v OFS='|' -v n="$1" -v c="$2" -v v="${v}" '($1 "") == n {$c = v} 1' <<< "${QUBES}")
}
# all_qubes, and every "-" in the netvm's column is a "none": qubesd can fail
# to tell a qube's netvm alone. One question about all of them, which names
# those that are networked after all; each of these is then asked for by
# itself. Likewise the kernel of a qube on VM or OLD that provides network:
# is it a mirage firewall? The caller moves QUBES anyway: no answer about
# those is a "none".
all_netvms() {
    local i q v provides="" others="" out
    all_qubes || return 1
    while IFS='|' read -r q _ _ v _; do
        case " ${VM} ${OLD} " in *" ${q} "*) continue ;; esac   # they have none
        # (one that provides network is always "networked")
        if [ "${v}" = True ]; then provides+=" ${q}"; else others+=" ${q}"; fi
    done < <(awk -F'|' '$6 == "-" && ($4 == "True" || $4 == "False")' <<< "${QUBES}")
    for i in 1 2 3; do
        [ -n "${others}" ] || break
        [ "${i}" = 1 ] || sleep 1
        # exit 1: "None of qubes: networked", or no answer
        out=$(qvm-check --networked ${others} 2>&1) || true
        grep -q ': networked$' <<< "${out}" || continue
        others=$(sed -n '/None of /d; s/^\(.* \)\{0,1\}\([^ ]*\): networked$/\2/p' <<< "${out}")
        break
    done
    for q in ${provides} ${others}; do
        fill_in "${q}" 6 netvm && continue
        case " $* " in *" ${q} "*) UNREAD="" ;; *) return 1 ;; esac
    done
    for q in $(awk -F'|' -v a="${VM}" -v b="${OLD}" '$4 == "True" && $5 == "-" && ($6 == a || $6 == b) {print $1}' <<< "${QUBES}"); do
        fill_in "${q}" 5 kernel || return 1
    done
}
# Why there was no whole answer (all_qubes, all_netvms), for a message
no_list() {
    if [ -n "${UNREAD}" ]; then
        echo "qubesd gives no answer about ${UNREAD% } (qvm-prefs ${UNREAD%% *} tells more)"
    else
        echo "could not list the qubes (does qubesd answer?)"
    fi
}
# The qubes of LIST (all_qubes) with the netvm NETVM
clients_in() { awk -F'|' -v n="$2" '$6 == n {print $1}' <<< "$1"; }
# QUBE as LIST has it: Q_STATE is what qvm-ls calls it (Running, Halted,
# Halting, Paused, ...), "gone" if LIST has no such qube, "unknown" if LIST is
# empty (qubesd did not answer) or says nothing about its state, or nothing
# but that of one that is not halted; Q_XID, "-" if not known (-1: it stopped
# meanwhile); Q_NETVM; and Q_FW, its kernel if it is a mirage firewall
# (provides_network, and "mirage" in the kernel's name), else empty
look_up() {
    local line net kernel
    Q_STATE=unknown; Q_XID=-; Q_NETVM=""; Q_FW=""
    [ -n "$1" ] || return 0
    line=$(awk -F'|' -v n="$2" '($1 "") == n' <<< "$1")
    if [ -z "${line}" ]; then Q_STATE=gone; return 0; fi
    IFS='|' read -r _ Q_STATE Q_XID net kernel Q_NETVM _ <<< "${line}"
    case "${Q_STATE} ${net}" in
        " "*|"- "*|"NA "*) Q_STATE=unknown ;;
        "Halted "*|*" True"|*" False") ;;
        *) Q_STATE=unknown ;;
    esac
    [ "${Q_XID}" != -1 ] || Q_XID=-
    [ "${Q_NETVM}" != - ] || Q_NETVM=""
    case "${net} ${kernel}" in "True "*mirage*) Q_FW=${kernel} ;; esac
}

# PCI devices. Qubes R4.2 names one by its bus address (dom0:57_00.0); R4.3
# by its path from a root bus (dom0:00_1c.4-00_00.0 is function 00.0 on the
# bus behind the bridge at 00:1c.4) and takes dom0:PORT:DEVICE_ID as well.
# A device is told by its SBDF (0000:57:00.0), which lspci takes, never by
# the description qvm-pci prints (R4.3's is "Network: ...").

# A qvm-pci id -> the device's SBDF, through sysfs, as R4.3's
# qubes.utils.path_to_sbdf resolves it; nothing if it does not resolve.
sbdf_of() {
    local p=$1 seg=0000 part dev="" offset=0 f
    case "${p}" in dom0:*) p=${p#dom0:} ;; *) return 0 ;; esac
    p=${p%%:*}
    if [[ "${p}" =~ ^([0-9a-f]{4})_(.+)$ ]]; then seg=${BASH_REMATCH[1]}; p=${BASH_REMATCH[2]}; fi
    local -a parts; IFS=- read -r -a parts <<< "${p}"
    for part in "${parts[@]}"; do
        [ "${offset}" != -1 ] || return 0   # a path through a device that is no bridge
        [[ "${part}" =~ ^([0-9a-f]{2})_([0-9a-f]{2})\.([0-7])$ ]] || return 0
        dev=$(printf '%s:%02x:%s.%s' "${seg}" $((16#${BASH_REMATCH[1]} + offset)) "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
        f=${SYSFS}/bus/pci/devices/${dev}
        [ -e "${f}" ] || [ -L "${f}" ] || return 0
        if [ -r "${f}/secondary_bus_number" ]; then
            offset=$(cat "${f}/secondary_bus_number")   # decimal; 255: config space unreadable
            [[ "${offset}" =~ ^[0-9]{1,3}$ ]] && [ "$((10#${offset}))" != 255 ] || return 0
            offset=$((10#${offset}))
        else
            offset=-1
        fi
    done
    [ -z "${dev}" ] || echo "${dev}"
}

# dom0's PCI devices as qvm-pci names them; 1 if qvm-pci list fails
qvm_ids() {
    local out; out=$(ask qvm-pci list) || return 1
    echo "${out}" | awk '$1 ~ /^dom0:/ {print $1}' | sort -u
}

# DEV as this dom0's qvm-pci names it (the device with the same SBDF);
# nothing if it lists no such device, 1 if qvm-pci list fails
qvm_id_of() {
    local s id ids; s=$(sbdf_of "$1"); [ -n "${s}" ] || return 0
    ids=$(qvm_ids) || return 1
    for id in ${ids}; do
        if [ "$(sbdf_of "${id}")" = "${s}" ]; then echo "${id}"; return 0; fi
    done
}

pci_id_of() {
    local s; s=$(sbdf_of "$1")
    [ -n "${s}" ] && lspci -n -s "${s}" | awk '{print $3}'
}

is_supported() { case " ${SUPPORTED_IDS} " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# The I225/I226 NICs, by PCI id; 1 if qvm-pci list fails
find_nic() {
    local ids id; ids=$(qvm_ids) || return 1
    for id in ${ids}; do is_supported "$(pci_id_of "${id}" || true)" && echo "${id}"; done
    return 0
}

# Is DEV an I225/I226 the driver knows? Says why not and returns 1.
check_dev() {
    local dev=$1 id
    id=$(pci_id_of "${dev}" || true)
    if [ -z "${id}" ]; then
        echo "${dev}: no such PCI device (qvm-pci list names them)" >&2
        return 1
    fi
    if is_supported "${id}"; then echo "${dev}: ${id}, supported by the igc driver"
    else echo "${dev} is ${id}, not an I225/I226 the igc driver knows" >&2; return 1; fi
}

# Is DEV (as qvm-pci names it) assigned or attached to VM already? R4.3
# lists assignments only with --assignments ("*VM (required: ...)"); R4.2
# lists them anyway ("VM (no-strict-reset=True)"). A wrong "no" makes the
# assignment fail before anything changed; a wrong "yes" makes VM start
# without the NIC, which wait_healthy catches.
assigned_to() {
    { qvm-pci list --assignments 2>/dev/null || qvm-pci list 2>/dev/null; } | awk -v d="$2" -v vm="$1" '
        $1 == d {
            n = split(substr($0, length($1) + 1), w, /, |  +/)
            for (i = 1; i <= n; i++) { x = w[i]; sub(/^\*/, "", x); sub(/ \(.*$/, "", x); if (x == vm) found = 1 }
        }
        END { exit !found }'
}

# The I226's erratum (Linux 0325143b59c6, FreeBSD igc_disable_broken_l1_2):
# its PCIe link takes longer to wake from ASPM L1.2 than its receive FIFO
# lasts at 1 Gb/s, so frames are dropped (NetStatus: missed, with no_desc
# 0). Linux's and FreeBSD's drivers turn L1.2 off for it (FreeBSD for the
# I225 too), but a guest cannot (Xen's QEMU refuses config space above
# 0xFF, where the bit is; a Linux core-net's own fix does nothing either),
# so dom0 does, through Linux's per-link ASPM control. Seen on a NUC: 1.4%
# of frames dropped, none once L1.2 was off, downloads 3 times faster; L1.1
# can stay on. switch, try and aspm do it; for VM's autostart at dom0's
# boot, aspm_boot_hook. Never fails the caller.
aspm_file() { echo "${SYSFS}/bus/pci/devices/$1/link/l1_2_aspm"; }
aspm_l12_off() {
    local sbdf=$1 f
    [ "${ASPM_MODE}" != keep ] || return 0
    if [ -z "${sbdf}" ]; then echo "ASPM L1.2: the NIC's PCI address is not known: left as it is" >&2 || true; return 0; fi
    f=$(aspm_file "${sbdf}")
    if [ ! -e "${f}" ]; then
        echo "ASPM L1.2: dom0 has no per-link control for ${sbdf} (${f}): left as it is; frames may be dropped (status: missed)" >&2 || true
        return 0
    fi
    # 1, then 0, every time. The file shows the kernel's view of the link,
    # and a 0 the kernel thinks is there already writes nothing; but when a
    # qube that had the NIC stops, pciback restores its config space from
    # the copy it took at boot, L1.2 on. The 1 makes the kernel write the
    # link's config again, and the 0 then turns L1.2 off and sets the
    # kernel's own lock against it (a later ASPM policy change keeps it
    # off; a 0 read here does not show that lock).
    echo 1 | sudo tee "${f}" > /dev/null 2>&1 || true
    if echo 0 | sudo tee "${f}" > /dev/null 2>&1 && [ "$(cat "${f}" 2>/dev/null)" = 0 ]; then
        echo "ASPM L1.2 off on ${sbdf}'s link (the I226 drops frames while it wakes from it; until dom0 restarts)" || true
        aspm_boot_hook "${f}" || true
    else
        echo "ASPM L1.2: could not turn it off on ${sbdf}'s link (${f}): frames may be dropped (status: missed)" >&2 || true
    fi
    return 0
}
# dom0's restart undoes it, and VM then autostarts (qubesd runs
# qubes-vm@VM.service at boot) without this script: a drop-in for that
# unit does the same once VM has started ("+": as root, whatever the
# unit's user; "-": it never fails the start). rollback removes it. Not
# for a start by hand after a dom0 restart: aspm does it then.
aspm_boot_hook() {
    local f=$1 want
    want=$(printf '%s\n' "# lq-mirage-net.sh: ASPM L1.2 off on the NIC's link once ${VM} has started at boot (rollback removes this)" \
        "[Service]" "ExecStartPost=-+/bin/sh -c 'echo 1 > ${f}; echo 0 > ${f}'")
    [ "$(cat "${DROPIN}" 2>/dev/null)" != "${want}" ] || return 0
    if sudo mkdir -p "${DROPIN_DIR}" && printf '%s\n' "${want}" | sudo tee "${DROPIN}" > /dev/null; then
        sudo systemctl daemon-reload > /dev/null 2>&1 || true
        echo "ASPM L1.2: off again whenever ${VM} autostarts at dom0's boot (${DROPIN})" || true
    else
        echo "ASPM L1.2: could not write ${DROPIN}: after dom0 restarts, run $0 aspm" >&2 || true
    fi
    return 0
}
aspm_boot_unhook() {
    [ -e "${DROPIN}" ] || return 0
    sudo rm -f "${DROPIN}" || return 0
    sudo rmdir "${DROPIN_DIR}" 2> /dev/null || true
    sudo systemctl daemon-reload > /dev/null 2>&1 || true
}
# The suspend hook: a unit in sleep.target, ordered before qubesd's own
# (which suspends or pauses every running qube: the unikernel cannot
# suspend). Its start, before dom0 suspends, halts VM (sleep-pre); its
# stop, after resume (systemd stops the two in reverse order: after
# qubesd has resumed the others), starts VM again (sleep-post). It runs
# the copy of this script in STATE (the watcher's; install refreshes it)
# with the settings that matter there; others take their defaults.
# Written by switch, try and keep, removed by rollback. Failures are told
# and never stop the caller.
suspend_hook() {
    local want copy=${STATE}/lq-mirage-net.sh
    if [ "${SUSPEND_MODE}" = none ]; then suspend_unhook; return 0; fi
    if [ "$(realpath -m -- "${copy}")" != "${SELF}" ]; then
        if ! run sudo install -m 0755 "${SELF}" "${copy}"; then
            echo "suspend: could not copy this script to ${copy}: no suspend hook; do not suspend dom0 while ${VM} runs" >&2 || true
            return 0
        fi
    fi
    want=$(printf '%s\n' \
        "# lq-mirage-net.sh (qubes-mirage-net, EXPERIMENTAL): ${VM} halted before dom0 suspends, started again on resume (rollback removes this)" \
        "[Unit]" "Description=${VM} halted before suspend, started again on resume (lq-mirage-net)" \
        "Before=sleep.target qubes-suspend.service" "StopWhenUnneeded=yes" \
        "[Service]" "Type=oneshot" "RemainAfterExit=yes" \
        "TimeoutStartSec=$((HOOK_LOCK_S + 2 * HALT_S + 2 * START_S + 30))" \
        "TimeoutStopSec=$((HOOK_LOCK_S + 4 * START_S + HALT_S + 60))" \
        "Environment=\"LQ_MIRAGE_NET_VM=${VM}\" \"LQ_NET_VM=${OLD}\" \"LQ_MIRAGE_NET_STATE=${STATE}\" \"LQ_MIRAGE_NET_SYSTEMD_DIR=${SYSTEMD_DIR}\"" \
        "Environment=\"LQ_MIRAGE_NET_SYSFS=${SYSFS}\" \"LQ_MIRAGE_NET_ASPM=${ASPM_MODE}\" \"LQ_MIRAGE_NET_RESTART_FW=${RESTART_FW}\" \"LQ_MIRAGE_NET_TOR=${TOR}\"" \
        "Environment=\"LQ_MIRAGE_NET_HALT_TIME=${HALT_S}\" \"LQ_MIRAGE_NET_START_TIME=${START_S}\" \"LQ_MIRAGE_NET_HOOK_LOCK_WAIT=${HOOK_LOCK_S}\"" \
        "ExecStart=/bin/bash ${copy} sleep-pre" "ExecStop=/bin/bash ${copy} sleep-post" \
        "[Install]" "WantedBy=sleep.target")
    if [ "$(cat "${SLEEP_UNIT}" 2>/dev/null)" != "${want}" ]; then
        if ! { sudo mkdir -p "${SYSTEMD_DIR}" && printf '%s\n' "${want}" | sudo tee "${SLEEP_UNIT}" > /dev/null; }; then
            echo "suspend: could not write ${SLEEP_UNIT}: do not suspend dom0 while ${VM} runs" >&2 || true
            return 0
        fi
        sudo systemctl daemon-reload > /dev/null 2>&1 || true
    fi
    if sudo systemctl enable "${SLEEP_UNIT_NAME}" > /dev/null 2>&1; then
        echo "suspend: ${VM} is halted before dom0 suspends and started again on resume (${SLEEP_UNIT})" || true
    else
        echo "suspend: could not enable ${SLEEP_UNIT_NAME}: do not suspend dom0 while ${VM} runs" >&2 || true
    fi
    return 0
}
suspend_unhook() {
    [ -e "${SLEEP_UNIT}" ] || return 0
    sudo systemctl disable "${SLEEP_UNIT_NAME}" > /dev/null 2>&1 || true
    sudo rm -f "${SLEEP_UNIT}" "${SLEEP_MARK}" || return 0
    sudo systemctl daemon-reload > /dev/null 2>&1 || true
}

# Before dom0 suspends (the hook's start, as root). A trial rolls back
# (the watcher would roll back once VM stopped, or after resume, racing
# sleep-post); the hook stays (it does nothing with VM down; check says
# so, rollback removes it).
IN_SLEEP_HOOK=""
hook_lock() {
    LOCK_WAIT=${HOOK_LOCK_S} lock && return 0
    echo "$1: another lq-mirage-net command held the lock for ${HOOK_LOCK_S} s: going on without it" >&2 || true
}
# VM down, for a suspend or after one (WHEN: suspend or resume)
halt_vm() {
    run qvm-shutdown --wait --force --timeout "${HALT_S}" "${VM}" || run qvm-kill "${VM}" \
        || echo "$1: ${VM} would not stop" >&2 || true
}
cmd_sleep_pre() {
    local r=0
    hook_lock suspend
    if [ -e "${TRIALF}" ]; then
        echo "suspend: a trial is under way: back to ${OLD} first" || true
        IN_SLEEP_HOOK=1
        if ( trap '' INT TERM HUP PIPE; set +e; cmd_rollback ); then return 0; fi
        # VM must not run into the suspend all the same. No mark: after
        # resume the trial's watcher sees that it stopped, and rolls back
        is_running "${VM}" || r=$?
        [ "${r}" != 1 ] || return 0
        echo "suspend: not back on ${OLD} (above): halting ${VM} all the same; after resume the trial's watcher rolls back, or type: $0 rollback" >&2 || true
    else
        sudo rm -f "${SLEEP_MARK}" || true
        # whether VM runs, and who is behind it, from one answer. "Not
        # running" only if qubesd says so: VM cannot take a suspend
        all_qubes || true
        look_up "${QUBES}" "${VM}"
        case "${Q_STATE}" in
            Halted|gone)
                echo "suspend: ${VM} is not running: nothing to do" || true
                return 0 ;;
            unknown) echo "suspend: qubesd does not say whether ${VM} runs: halting it all the same" >&2 || true ;;
        esac
        # before the halt: resume starts it again even if the halt fails half-way,
        # and the mirage firewalls, even if qubesd does not list them then
        sudo touch "${SLEEP_MARK}" || true
        note_fws "${QUBES}" $(clients_in "${QUBES}" "${VM}") || true
        echo "suspend: halting ${VM}; the qubes behind it are without network until resume" || true
    fi
    halt_vm suspend
    return 0
}

# After resume (the hook's stop, as root, once qubesd has resumed the
# other qubes): VM again, up to 3 tries; L1.2 off again (the NIC comes back
# from dom0's suspend with its boot-time config); the mirage firewalls it
# serves restarted. Only if sleep-pre halted it.
cmd_sleep_post() {
    local i up="" nics d
    hook_lock resume
    if [ ! -e "${SLEEP_MARK}" ]; then
        echo "resume: ${VM} was not halted for the suspend: nothing to do" || true
        return 0
    fi
    sudo rm -f "${SLEEP_MARK}" || true
    # (no answer: VM is started all the same; it cannot while OLD has the NIC)
    if is_running "${OLD}"; then
        echo "resume: ${OLD} is running: ${VM} not started" >&2 || true
        return 0
    fi
    # one that would not halt before the suspend (qubesd did not answer, say)
    # went through it with the NIC, whose state is lost
    if is_running "${VM}"; then
        echo "resume: ${VM} was not halted before the suspend: restarting it" || true
        halt_vm resume
    fi
    for i in 1 2 3; do
        if { [ "${i}" != 1 ] && is_running "${VM}"; } || start_limited "${VM}"; then up=1; break; fi
        echo "resume: ${VM} did not start (try ${i} of 3)" >&2 || true
        [ "${i}" = 3 ] || sleep 10
    done
    if [ -z "${up}" ]; then
        echo "resume: ${VM} did not start: the qubes behind it are without network; lq-mirage-net.sh rollback goes back to ${OLD}" >&2 || true
        return 0
    fi
    echo "resume: ${VM} started again" || true
    if nics=$(find_nic 2>/dev/null); then
        for d in ${nics}; do aspm_l12_off "$(sbdf_of "${d}")"; done
    elif [ "${ASPM_MODE}" != keep ]; then
        echo "resume: ASPM L1.2 left as it is (qvm-pci list failed): $0 aspm turns it off" >&2 || true
    fi
    RESTART_WHY="${VM}'s restart after resume"
    all_netvms || echo "resume: $(no_list); a mirage firewall behind ${VM} that is not restarted now needs it: qvm-shutdown --wait --force, then qvm-start it" >&2 || true
    note_fws "${QUBES}" $(clients_in "${QUBES}" "${VM}") || true
    restart_mirage_fws
    return 0
}

cmd_aspm() {
    local nics d n=0
    nics=$(find_nic) || die "could not list dom0's PCI devices (qvm-pci list failed)"
    for d in ${nics}; do aspm_l12_off "$(sbdf_of "${d}")"; n=$((n + 1)); done
    [ "${n}" != 0 ] || die "no supported NIC in dom0's PCI devices"
}

cmd_check() {
    echo "== Qubes"; cat /etc/qubes-release 2>/dev/null || true
    # xl needs root
    local xi; xi=$(sudo xl info 2>/dev/null | grep -E 'virt_caps|xen_version' || true)
    echo "== IOMMU (sudo xl info: virt_caps)"; echo "${xi:-(sudo xl info told nothing)}"
    echo "== Ethernet controllers"; lspci -nn | grep -i ethernet || true
    echo "== qvm-pci"; qvm-pci list --with-sbdf 2>/dev/null || qvm-pci list || echo "(qvm-pci list failed)"
    local nics d; nics=$(find_nic) || nics="(qvm-pci list failed)"
    echo "== candidate NIC(s): ${nics:-none}"
    local sb a hint="switch, try and $0 aspm turn it off: the I226 drops frames while it wakes"
    [ "${ASPM_MODE}" != keep ] || hint="LQ_MIRAGE_NET_ASPM=keep: left as it is"
    for d in ${nics}; do
        check_dev "${d}" || true
        [[ "${d}" == dom0:* ]] || continue   # not a device: qvm-pci list failed
        sb=$(sbdf_of "${d}")
        if [ -z "${sb}" ]; then echo "${d}: ASPM L1.2: its PCI address is not known"; continue; fi
        a=$(cat "$(aspm_file "${sb}")" 2>/dev/null || true)
        case "${a}" in
            0) echo "${d}: ASPM L1.2 off on its link" ;;
            1) echo "${d}: ASPM L1.2 on on its link (${hint})" ;;
            *) echo "${d}: ASPM L1.2 on its link: no per-link control in dom0 for ${sb}" ;;
        esac
    done
    if [ -e "${DROPIN}" ]; then echo "== ${DROPIN}: turns ASPM L1.2 off when ${VM} autostarts"; fi
    if [ -e "${SLEEP_UNIT}" ]; then
        echo "== ${SLEEP_UNIT}: ${VM} halted before dom0 suspends, started again on resume"
        if [ ! -e "${TRIALF}" ] && [ "$(qvm-prefs "${VM}" autostart 2>/dev/null)" = False ]; then
            echo "   (left by a suspend that ended a trial, or a switch that did not finish: $0 rollback removes it)"
        fi
    fi
    echo "== qubes using ${OLD} as netvm: $(clients_of "${OLD}" | tr '\n' ' ')"
    echo "== ${OLD}: $(qvm-prefs "${OLD}" virt_mode 2>/dev/null) memory=$(qvm-prefs "${OLD}" memory 2>/dev/null)"
    echo "== clockvm=$(qubes-prefs clockvm) updatevm=$(qubes-prefs updatevm) default_netvm=$(qubes-prefs default_netvm)"
    if qvm-check --quiet "${VM}" 2>/dev/null; then
        echo "== ${VM}: $(qvm-prefs "${VM}" virt_mode) kernel=$(qvm-prefs "${VM}" kernel) kernelopts=$(qvm-prefs "${VM}" kernelopts)"
        echo "== qubes using ${VM} as netvm: $(clients_of "${VM}" | tr '\n' ' ')"
    fi
    local f; for f in "${POLICY}" "${SWITCHED}"; do
        if [ -e "${f}" ]; then echo "== ${f}:"; grep -v '^#' "${f}" | sed 's/^/  /'; else echo "== ${f}: none"; fi
    done
    trial_report
    warn_switched
}

# The rule switch writes: TOR asks OLD by name at its boot
# (liteqube.WifiRequestAP). VM takes calls from dom0 only, so the call is
# refused, without a popup, rather than starting OLD.
switched_rule() { echo "liteqube.WifiRequestAP  *  ${TOR}  ${OLD}  deny notify=no"; }
# SWITCHED holds just that rule (an earlier version's sent the call to VM)
switched_current() { [ "$(grep -v '^#' "${SWITCHED}" 2>/dev/null | tr -s ' ')" = "$(switched_rule | tr -s ' ')" ]; }
write_switched() {
    {
        echo "# Written by lq-mirage-net.sh switch, removed by its rollback: while ${OLD}"
        echo "# is down, ${TOR}'s liteqube.WifiRequestAP to it is refused (${VM} takes"
        echo "# qrexec calls from dom0 only), rather than starting ${OLD}."
        switched_rule
    } | write_policy "${SWITCHED}"
}

# Switched (VM autostarts, or runs while OLD does not) but without that
# rule: a failed policy write in switch, or a file removed by hand; or the
# file holds another rule, such as an earlier version's.
warn_switched() {
    if [ -e "${SWITCHED}" ]; then
        switched_current \
            || echo "warning: ${SWITCHED} holds another rule than switch writes now" \
                    "($(switched_rule | tr -s ' ')); install, or rollback then switch, rewrites it" >&2
        return 0
    fi
    if [ "$(qvm-prefs "${VM}" autostart 2>/dev/null)" = True ] \
        || { is_running "${VM}" && ! is_running "${OLD}" && [ "${Q_NOW}" = Halted ]; }; then
        echo "warning: ${VM} stands in for ${OLD}, but ${SWITCHED} is missing:" \
             "${TOR}'s liteqube.WifiRequestAP at its boot would try to start ${OLD}." \
             "rollback, then switch, writes it; its one rule: $(switched_rule | tr -s ' ')" >&2
    fi
}

cmd_install() {
    local src_vm=${1:?build qube} src_dir=${2:-/home/user/devel/qubes-mirage-net/hvmboot/kernel}
    # it would replace the build under test, which keep would then make for good
    [ ! -e "${TRIALF}" ] || die "a trial is under way: $0 keep or $0 rollback first"
    local tmp f want got; tmp=$(mktemp -d)
    # /tmp is dom0 memory: the copies go however install ends, and a qube
    # cannot send more than MAXFILE bytes a file.
    COPY=""
    trap "[ -z \"\${COPY}\" ] || kill \"\${COPY}\" 2>/dev/null || true; rm -rf '${tmp}'" EXIT
    for f in vmlinuz initramfs modules.img SHA256SUMS; do
        # (the build qube may be started for it) timeout ends its whole
        # process group: qvm-run alone would leave its qrexec-client, which
        # holds the pipe open for as long as the build qube sends nothing.
        # A Ctrl-C does not reach that group, so it is run in the background
        # and waited for: install ends at once, and its EXIT trap the copy.
        timeout 600 bash -o pipefail -c 'qvm-run --pass-io --no-gui "$1" "$2" | head -c "$3"' - \
            "${src_vm}" "cat '${src_dir}/${f}'" "${MAXFILE}" < /dev/null > "${tmp}/${f}" 9<&- &
        COPY=$!
        wait "${COPY}" || die "${f}: could not copy it from ${src_vm} (missing, over ${MAXFILE} bytes, or not done in 10 minutes?)"
        COPY=""
    done
    # Each file against its line, computed here: no "sha256sum -c" on a list
    # the qube wrote, and nothing it wrote goes to the terminal.
    echo "sha256 (compare with the build qube's SHA256SUMS):"
    for f in vmlinuz initramfs modules.img; do
        want=$(awk -v f="${f}" '$2 == f || $2 == "*" f {print $1; exit}' "${tmp}/SHA256SUMS")
        got=$(sha256sum < "${tmp}/${f}" | cut -d' ' -f1)
        [ -n "${want}" ] && [ "${want}" = "${got}" ] || die "${f}: checksum does not match SHA256SUMS"
        echo "  ${got}  ${f}"
    done
    head -c 4 "${tmp}/initramfs" | grep -q $'\x7fELF' || die "initramfs is not an ELF unikernel"
    grep -q 'HdrS' <(head -c 1024 "${tmp}/vmlinuz") || die "vmlinuz is not the hvmboot image"
    run sudo mkdir -p "${KDIR}" "${STATE}"
    run sudo install -m 0644 "${tmp}/vmlinuz" "${tmp}/initramfs" "${tmp}/modules.img" "${KDIR}/"
    rm -rf "${tmp}"; trap - EXIT

    local there=0 cur=""
    is_there "${VM}" || there=$?
    [ "${there}" != 2 ] || die "qubesd does not say whether ${VM} exists: the kernel is in place, the qube as it was; $0 ${CMD} again"
    if [ "${there}" = 1 ]; then
        [ -z "${NAME}" ] || KOPTS=$(with_net_name "${KOPTS}" "${NAME}")
        run qvm-create --class StandaloneVM --label "${LABEL}" \
            --property virt_mode=hvm --property kernel="${KERNEL}" \
            --property kernelopts="${KOPTS}" \
            --property memory="${MEM}" --property maxmem=0 --property vcpus=1 \
            --property provides_network=True --property netvm= \
            --property include_in_backups=False \
            "${VM}"
    else
        # an update: kernelopts as they are, unless given or empty (the
        # stubdomain boots no kernel without them). No answer is not "empty":
        # a static address would go
        if [ -z "${LQ_MIRAGE_NET_KERNELOPTS:+set}" ]; then
            cur=$(ask qvm-prefs -- "${VM}" kernelopts) \
                || die "could not read ${VM}'s kernelopts (does qubesd answer?): the kernel is in place, the qube as it was; $0 ${CMD} again"
            [ -z "${cur}" ] || KOPTS=${cur}
        fi
        [ -z "${NAME}" ] || KOPTS=$(with_net_name "${KOPTS}" "${NAME}")
        run qvm-prefs --quiet --set "${VM}" kernel "${KERNEL}"
        # "--": qvm-prefs takes a value that starts with "--" and has no
        # space for an option of its own, and refuses it
        run qvm-prefs --quiet --set -- "${VM}" kernelopts "${KOPTS}"
        run qvm-prefs --quiet --set "${VM}" memory "${MEM}"
        run qvm-prefs --quiet --set "${VM}" maxmem 0
        run qvm-prefs --quiet --set "${VM}" vcpus 1
    fi
    # the stubdomain's memory, from the next start
    if [ "${STUBDOM_MEM}" = default ]; then
        run qvm-prefs --quiet --default "${VM}" stubdom_mem
    else
        run qvm-prefs --quiet --set "${VM}" stubdom_mem "${STUBDOM_MEM}"
    fi
    run qvm-features "${VM}" no-default-kernelopts 1
    run qvm-features "${VM}" video-model none
    run qvm-features "${VM}" qubes-firewall 1
    run qvm-features "${VM}" servicevm 1
    run qvm-features "${VM}" skip-update 1
    # its connection notifications, as liteqube allows OLD's (40-config-liteqube.policy)
    {
        echo "# Written by lq-mirage-net.sh install (qubes-mirage-net, EXPERIMENTAL):"
        echo "# ${VM}'s connection notifications, as liteqube allows ${OLD}'s."
        echo "liteqube.SignalWifi  *  ${VM}  dom0  allow"
        echo "liteqube.Error  *  ${VM}  dom0  allow"
        # (no answer: the rule is written; it does no harm without that qube)
        there=0; is_there "${TOR}" || there=$?
        [ "${there}" = 1 ] || echo "liteqube.TorSetAP  *  ${VM}  ${TOR}  allow autostart=no"
        # @anyvm does not match dom0
        echo "liteqube.TorSetAP  *  ${VM}  @adminvm  deny notify=no"
        echo "liteqube.TorSetAP  *  ${VM}  @anyvm  deny notify=no"
    } | write_policy "${POLICY}" || {
        if [ -e "${POLICY}" ]; then
            echo "${POLICY} not written: the one there stays in force" >&2
        else
            echo "${POLICY} not written: dom0 will refuse ${VM}'s notifications, each refusal with a popup" \
                 "(SignalWifi and Error the first time only; TorSetAP, with --net-name, every time)." \
                 "Fix it and install again, or add --notify=false to its kernelopts" >&2
        fi
    }
    # switched by an earlier version: its switched policy, as switch writes it now
    if [ -e "${SWITCHED}" ] && ! switched_current; then
        write_switched || echo "${SWITCHED} not rewritten: it holds another rule than switch writes now" >&2
    fi
    echo "installed ${KDIR}; qube ${VM} (HVM, ${MEM} MB, stubdomain ${STUBDOM_MEM} MiB, kernelopts '${KOPTS}')"
    # the suspend hook runs a copy of this script: the new one from now on
    [ ! -e "${SLEEP_UNIT}" ] || suspend_hook
    if [ -e "${GUARD_UNIT}" ]; then   # so does the guard
        [ "$(realpath -m -- "${STATE}/lq-mirage-net.sh")" = "${SELF}" ] || run sudo install -m 0755 "${SELF}" "${STATE}/lq-mirage-net.sh" || true
        sudo systemctl try-restart "${GUARD_UNIT_NAME}" > /dev/null 2>&1 || true
    fi
    has_net_name "${KOPTS}" \
        || echo "no --net-name: ${VM} sends ${TOR} no liteqube.TorSetAP, and Tor keeps its state as it is" \
                "(LQ_MIRAGE_NET_NAME=the name in ${TOR}'s /rw/config/tor/ap sends it)"
    echo "${src_vm}" | sudo tee "${STATE}/build-qube" > /dev/null || true
    [ -n "${IN_TRY:-}" ] || echo "next: $0 try (a trial that rolls back by itself), or $0 switch"
}

# Until VM reports a link and an address (liteqube.NetStatus), at most WAIT
# seconds; 1 at once if it reports a failure, or if qubesd says twice in a
# row that it does not run.
wait_healthy() {
    local deadline=$((SECONDS + WAIT)) s="" down=0
    while [ "${SECONDS}" -lt "${deadline}" ]; do
        s=$(netstatus)
        case "${s}" in
            FAILED:*) echo "${VM}: ${s}" >&2; return 1 ;;
            *link=down*|*"uplink=[none]"*) ;;
            link=*) echo "${VM}: ${s}"; return 0 ;;
        esac
        if vm_stopped; then down=$((down + 1)); else down=0; fi
        [ "${down}" -lt 2 ] || { echo "${VM} is not running" >&2; return 1; }
        sleep 3
    done
    echo "${VM}: no link and address after ${WAIT}s; last status: ${s:-none}" >&2
    return 1
}

# The steps that leave qubes without a network if they stop halfway. Every
# failure returns 1 (set -e does not apply in a function called from "if")
# and the caller rolls back.
switch_over() {
    local clients=$1 sbdf=$2 list=$3 c
    for c in ${clients}; do
        run qvm-prefs --quiet --set "${c}" netvm '' || return 1
        # each with its own netvm's change: one that keeps its netvm needs no
        # restart. (Stopped just before this: rollback finds the qube without
        # a netvm, and notes it.)
        note_fws "${list}" "${c}" || return 1
    done
    # for rollback: OLD may still be going down when this stops (a Ctrl-C,
    # or qvm-shutdown giving up); removed once the switch is done
    boot_id | sudo tee "${STATE}/old-stopping" > /dev/null || return 1
    run qvm-shutdown --wait "${OLD}" || return 1
    start_limited "${VM}" || return 1
    aspm_l12_off "${sbdf}" || true
    wait_healthy || return 1
    for c in ${clients}; do run qvm-prefs --quiet --set "${c}" netvm "${VM}" || return 1; done
}

# switch, and try's switch: MODE switch moves autostart; MODE try leaves
# it, starts the trial's watcher before the first client is disconnected,
# then tests.
cmd_switch() { switch_common switch "$@"; }

# Refuses (dies) unless nothing stands in for OLD: no trial, VM halted (with
# "absent-ok": or not created yet, as install will), and no qube on it. The
# list that says so stays in QUBES ("sure": all_netvms, before a change).
switch_ready() {
    local mine read=all_qubes
    if [ -e "${TRIALF}" ]; then
        trial_this_boot || die "a trial was under way when dom0 restarted ($(trial_get token)): $0 rollback first"
        die "a trial is under way: $0 keep, or $0 rollback (then try again)"
    fi
    [ "${1:-}" != sure ] || read=all_netvms
    "${read}" || die "$(no_list): nothing switched; $0 ${CMD} again"
    look_up "${QUBES}" "${VM}"
    case "${Q_STATE}" in
        Halted) ;;
        gone) [ "${1:-}" = absent-ok ] || die "${VM} does not exist; run install first" ;;
        unknown) die "qubesd does not say whether ${VM} runs: nothing switched; $0 ${CMD} again" ;;
        *) die "${VM} is running already (switched before?); $0 rollback goes back to ${OLD}" ;;
    esac
    mine=$(clients_in "${QUBES}" "${VM}")
    [ -z "${mine}" ] || die "these qubes use ${VM} already: $(echo ${mine}); $0 rollback first"
}

switch_common() {
    local mode=$1; shift
    switch_ready
    local dev=${1:-${DEV}} clients now ok qid dvm list halted stale
    clients=$(clients_in "${QUBES}" "${OLD}")
    [ ! -e "${STATE}/clients" ] \
        || die "an earlier switch did not finish (${STATE}/clients lists the qubes it moved): $0 rollback first"
    if [ -z "${dev}" ]; then
        dev=$(find_nic) || die "qvm-pci list failed (does qubesd answer?): nothing switched; $0 ${CMD} again"
        [ "$(echo "${dev}" | wc -w)" = 1 ] \
            || die "found NIC(s) '$(echo ${dev})': name one: $0 switch DEV, or LQ_MIRAGE_NET_DEV=DEV $0 try (as qvm-pci list names it)"
    fi
    check_dev "${dev}" || die "not switching"
    qid=$(qvm_id_of "${dev}") || die "qvm-pci list failed (does qubesd answer?): nothing switched; $0 ${CMD} again"
    [ -n "${qid}" ] || die "${dev}: qvm-pci lists no such device; name it as qvm-pci list does"
    [ "${qid}" = "${dev}" ] || { echo "${dev} is ${qid} for this dom0's qvm-pci"; dev=${qid}; }
    local how="" restarts=""
    [ "${NO_STRICT_RESET}" = "True" ] && how=", no-strict-reset as liteqube sets for ${OLD} (LQ_NET_NO_STRICT_RESET=False: require a reset)"
    [ -n "${clients}" ] || die "no qube uses ${OLD} as its netvm: nothing to switch"
    cat <<EOT
About to:
  - assign ${dev} to ${VM} as well${how}; ${OLD} keeps its assignment, for rollback
  - disconnect ${OLD}'s clients: $(echo ${clients})
  - shut down ${OLD} (any other device it holds, such as WiFi, goes with it)
  - start ${VM} and wait up to ${WAIT}s for a link and an address
EOT
    [ "${RESTART_FW}" = none ] || restarts="; restart the mirage firewalls among them"
    if [ "${mode}" = switch ]; then
        echo "  - connect those clients to it${restarts}; autostart: ${VM} on, ${OLD} off"
    else
        dvm=""; ! probe_dvm > /dev/null || dvm=${DVM}
        cat <<EOT
  - connect those clients to it${restarts}; autostart unchanged (after a restart of dom0, ${OLD}
    autostarts as before, and $0 rollback moves the clients back to it)
  - test it: NetStatus, its console, xl dmesg$([ -z "${dvm}" ] || echo "; a disposable of ${dvm}, connected straight to it")
  - roll back at once if a test fails (LQ_MIRAGE_NET_ON_FAIL=${ON_FAIL}), and in any case
    after ${TRIAL} unless you run: $0 keep
EOT
    fi
    echo "  - if anything fails after the first disconnect: back to ${OLD}"
    read -r -p "Proceed? [y/N] " ok
    [ "${ok}" = y ] || [ "${ok}" = Y ] || die "nothing done"
    # the question may have stood for long: all of it again, before anything
    # changes. Moved are the qubes that were named, nobody else, and no one
    # who has another netvm by now. (note_fws takes this list too.)
    switch_ready sure
    list=${QUBES}
    now=$(clients_in "${list}" "${OLD}")
    [ "${now}" = "${clients}" ] \
        || die "the qubes on ${OLD} changed while the question stood: named were $(echo ${clients}), now they are $(echo ${now:-none}); nothing switched; $0 ${CMD} again"
    if assigned_to "${VM}" "${dev}"; then
        echo "${dev} is assigned to ${VM} already"
    else
        pci_assign "${VM}" "${dev}"
    fi
    sudo mkdir -p "${STATE}"
    # the watcher, before the first client is disconnected: no trial without it
    [ "${mode}" = switch ] || trial_start "${dev}" \
        || die "the trial's watcher did not start: nothing switched (${dev} stays assigned to ${VM} as well)"
    # for rollback, before the first client is disconnected; removed once
    # the switch is done, or rolled back
    echo "${clients}" | sudo tee "${STATE}/clients" > /dev/null
    # interrupted (Ctrl-C while waiting, a closed terminal, or the pipe to a
    # "| tee" that died with it): back to OLD, as on a failure
    trap 'rollback_after "interrupted"' INT TERM HUP PIPE
    switch_over "${clients}" "$(sbdf_of "${dev}")" "${list}" || rollback_after "switch failed (see: $0 logs)"
    # before the trial's time starts, and while an interruption still rolls back
    RESTART_WHY="the move to ${VM}"
    restart_mirage_fws ${clients}
    RESTART_WHY=""
    if [ "${mode}" = switch ]; then
        autostart_to_vm || rollback_after "${AUTOSTART_FAILED}"
    else
        # the trial's time starts now; from now on the watcher also rolls
        # back if VM stops
        trial_deadline "${TRIAL_S}" && trial_set switched 1 || rollback_after "the trial's end not set"
    fi
    # switched_rule. Written while an interruption still rolls back, which
    # removes it.
    write_switched || echo "${SWITCHED} not written: ${TOR} would start ${OLD} at its boot" >&2
    # done: no list left (a Ctrl-C until the trap goes still rolls back)
    sudo rm -f "${STATE}/clients" "${STATE}/old-stopping"
    trap - INT TERM HUP PIPE
    # after the trap: its message must not roll back a switch whose output is gone
    suspend_hook
    echo "done: $(echo ${clients}) use ${VM}"
    if [ "${mode}" = switch ]; then
        halted=$(halted_fws)
        stale=$(stale_fws)
        [ -n "${halted}${stale}" ] || return 0
        [ -z "${stale}" ] || echo "but not restarted, so their uplink may not follow the move: ${stale}- qvm-shutdown --wait --force, then qvm-start them" >&2
        [ -z "${halted}" ] || echo "but not running, the qubes behind them without network: ${halted}- start them with qvm-start" >&2
        return 1
    fi
    if ! cmd_test; then
        if [ "${ON_FAIL}" = stay ]; then
            echo "a test failed; LQ_MIRAGE_NET_ON_FAIL=stay: ${VM} stays up until the trial ends" >&2
        else
            ROLLBACK_REASON=test-failed rollback_after "a test failed"
        fi
    fi
    trial_report
}

# qvm-start of QUBE, for at most START_S seconds. --foreground: a Ctrl-C
# reaches qvm-start, and the caller's trap runs at once; -k: KILL if TERM
# does not end it. Only the client stops: qubesd may go on starting the
# qube, which rollback then shuts down. 9<&-: it never holds the lock.
start_limited() {
    local r=0
    echo "+ qvm-start $1" || true
    timeout --foreground -k 10 "${START_S}" qvm-start "$1" 9<&- || r=$?
    if [ "${r}" = 124 ] || [ "${r}" = 137 ]; then
        echo "qvm-start $1: no answer in ${START_S} s (LQ_MIRAGE_NET_START_TIME)" >&2 || true
    fi
    return "${r}"
}

# Autostart from OLD to VM, cleared before set: stopped in between,
# neither autostarts, never both. 1 (AUTOSTART_FAILED says what) if either fails.
AUTOSTART_FAILED=""
autostart_to_vm() {
    run qvm-prefs --quiet --set "${OLD}" autostart False || { AUTOSTART_FAILED="autostart of ${OLD} not cleared"; return 1; }
    run qvm-prefs --quiet --set "${VM}" autostart True || { AUTOSTART_FAILED="autostart of ${VM} not set"; return 1; }
}

# A new trial's marker and watcher (try, before the first disconnect).
# The trial's time is set again once the clients are connected.
trial_start() {
    local dev=$1 token sbdf p faults=""
    token=$(cat /proc/sys/kernel/random/uuid) || return 1
    sbdf=$(sbdf_of "${dev}")
    # the NIC's DMA fault lines in xl dmesg now, for test to tell new ones;
    # none saved if they could not be read: test cannot tell then
    if [ -z "${sbdf}" ] || faults=$(iommu_lines "${sbdf}"); then
        { [ -z "${faults}" ] || printf '%s\n' "${faults}"; } | sudo tee "${STATE}/faults-at-start" > /dev/null || return 1
    else
        sudo rm -f "${STATE}/faults-at-start" || return 1
    fi
    printf '%s\n' "token=${token}" "boot_id=$(boot_id)" "started=$(date +%s)" "length=${TRIAL_S}" \
        "deadline=$(($(uptime_s) + TRIAL_S))" "ends=$(($(date +%s) + TRIAL_S))" \
        "dev=${dev}" "sbdf=${sbdf}" | trial_put || return 1
    if ! p=$(start_watcher "${token}") || ! trial_set watcher "${p}"; then
        sudo rm -f "${TRIALF}"; return 1
    fi
    echo "trial ${token}: watcher pid ${p} (${STATE}/watch.log)"
}

cmd_try() {
    switch_ready absent-ok
    if [ $# -gt 0 ]; then IN_TRY=1 cmd_install "$@"; fi
    switch_common try
}

cmd_keep() {
    [ -e "${TRIALF}" ] || die "no trial is under way (switch moves to ${VM} for good without one)"
    trial_this_boot || die "dom0 restarted during the trial: $0 rollback, then try again"
    [ ! -e "${STATE}/clients" ] || die "the trial's switch did not finish (${STATE}/clients): $0 rollback"
    local r=0 still
    still="still a trial (back to ${OLD} at about $(hhmm "$(trial_get ends)"))"
    is_running "${VM}" || r=$?
    [ "${r}" != 1 ] || die "${VM} is not running: nothing to keep; $0 rollback"
    [ "${r}" != 2 ] || die "qubesd does not say whether ${VM} runs: ${still}; $0 keep again"
    if ! autostart_to_vm; then
        # as before, and never both: they would race for the NIC
        run qvm-prefs --quiet --set "${VM}" autostart False && run qvm-prefs --quiet --set "${OLD}" autostart True \
            || AUTOSTART_FAILED+=", nor could it be put back (neither may start with dom0)"
        die "${AUTOSTART_FAILED}: ${still}; $0 keep again"
    fi
    run sudo rm -f "${TRIALF}"
    suspend_hook
    echo "kept: ${VM} stands in for ${OLD}, and autostarts in its place; the trial's watcher ends by itself"
}

cmd_extend() {
    local s
    [ -e "${TRIALF}" ] || die "no trial is under way"
    if [ -n "${1:-}" ]; then
        s=$(secs_of "$1") || die "extend DURATION: such as 30m, 90s or 1h"
    else
        s=$(trial_get length); [[ "${s}" =~ ^[0-9]+$ ]] || s=${TRIAL_S}
    fi
    trial_this_boot || die "dom0 restarted during the trial: $0 rollback"
    [ ! -e "${STATE}/clients" ] || die "the trial's switch did not finish (${STATE}/clients): $0 rollback"
    local r=0
    is_running "${VM}" || r=$?
    [ "${r}" != 1 ] || die "${VM} is not running: $0 rollback"
    [ "${r}" != 2 ] || die "qubesd does not say whether ${VM} runs: the trial's end is as it was; $0 extend again"
    # a watcher first: the end moves only if one runs (it waits for this
    # command's lock before it looks at the end)
    if ! watcher_alive; then
        local p; p=$(start_watcher "$(trial_get token)") && trial_set watcher "${p}" \
            || die "no watcher could be started; the trial's end is as it was"
        echo "a new watcher: pid ${p}"
    fi
    trial_deadline "${s}" || die "could not set the trial's end"
    trial_report
}

# From switch: back to OLD, whatever comes. A second Ctrl-C, or a terminal
# that is gone (writes fail), must not stop the rollback half-way.
# Nor must a qubesd that does not answer for a moment: the clients may have
# no netvm already, and after switch nobody else tries again. Each attempt is
# in a subshell: a die in it ends only that attempt (3: nothing was moved).
rollback_after() {
    trap '' INT TERM HUP PIPE
    set +e
    echo "$1: rolling back to ${OLD}" >&2
    local n c left=""
    for n in 1 2 3 4 5; do
        ( cmd_rollback )
        case $? in
            0) exit 1 ;;   # rolled back; the switch has failed all the same
            3) ;;
            *) EVIDENCE_SAVED=1 ;;
        esac
        [ "${n}" = 5 ] || { echo "the rollback failed (attempt ${n} of 5): again in 15 s" >&2; sleep 15; }
    done
    for c in $(cat "${STATE}/clients" 2>/dev/null); do
        [ "$(qvm-prefs -- "${c}" netvm 2>/dev/null)" = "${OLD}" ] || left="${left}${c} "
    done
    if [ -n "${left}" ]; then
        echo "NOT rolled back: ${OLD} may be down, and these qubes may have no netvm now: ${left}" >&2
    elif [ -s "${STATE}/clients" ]; then
        echo "NOT wholly rolled back: the qubes use ${OLD} again, but a later step failed (above)" >&2
    else
        echo "NOT rolled back: ${OLD}'s qubes still use ${VM}" >&2
    fi
    echo "Once that is repaired and qvm-ls answers, run: $0 rollback" >&2
    # the trial's watcher holds on: it tries next, as when the time is up
    if [ -e "${TRIALF}" ] && trial_deadline "${RETRY_S}"; then
        echo "The trial's watcher tries in ${RETRY_S} s, too (${STATE}/watch.log)" >&2
    fi
    exit 1
}

# One command at a time changes things (a trial's watcher included): a
# lock on STATE, held on fd 9 until the script ends. Commands it starts
# that could outlive it get 9<&-.
LOCKED=""
lock() {
    [ -z "${LOCKED}" ] || return 0
    # no sudo when STATE is there: the watcher needs none to take the lock
    [ -d "${STATE}" ] || sudo mkdir -p "${STATE}" || die "${STATE}: cannot make it"
    exec 9< "${STATE}" || die "${STATE}: cannot open it to lock it"
    if ! flock -n 9; then
        echo "waiting for another lq-mirage-net command (a trial's watcher, say) to finish..." >&2
        # LOCK_WAIT: at most that many seconds (the suspend hook), else 1
        if [ -n "${LOCK_WAIT:-}" ]; then flock -w "${LOCK_WAIT}" 9 || return 1; else flock 9; fi
    fi
    LOCKED=1
}
unlock() { exec 9<&-; LOCKED=""; }

# Monotonic seconds (dom0's clock is set from a qube behind this network)
uptime_s() { awk '{ print int($1) }' /proc/uptime; }
boot_id() { cat /proc/sys/kernel/random/boot_id; }
hhmm() { date -d "@$1" +%H:%M 2>/dev/null || echo "?"; }

# The trial's marker, TRIALF: key=value lines. token names the trial (a
# watcher acts only for its own), boot_id the dom0 boot it ran in,
# deadline its end in uptime_s, ends the same in epoch seconds (shown only).
trial_get() { sed -n "s/^$1=//p" "${TRIALF}" 2>/dev/null | head -n 1 || true; }
# the marker from stdin, renamed into place: never half-written
trial_put() {
    local tmp r=0; tmp=$(mktemp)
    cat > "${tmp}"
    sudo install -m 0644 "${tmp}" "${TRIALF}.new" && sudo mv -f "${TRIALF}.new" "${TRIALF}" || r=1
    rm -f "${tmp}"; return "${r}"
}
# KEY VALUE ...: those fields changed, the others kept
trial_set() {
    local cur; cur=$(cat "${TRIALF}") || return 1
    while [ $# -ge 2 ]; do
        cur=$(printf '%s\n' "${cur}" | grep -v "^$1=" || true)$'\n'"$1=$2"
        shift 2
    done
    printf '%s\n' "${cur}" | sed '/^$/d' | trial_put
}
trial_this_boot() { [ -e "${TRIALF}" ] && [ "$(trial_get boot_id)" = "$(boot_id)" ]; }
# The trial ends in SECONDS from now
trial_deadline() { trial_set deadline $(($(uptime_s) + $1)) ends $(($(date +%s) + $1)); }

watcher_alive() {
    local p t; p=$(trial_get watcher); t=$(trial_get token)
    [[ "${p}" =~ ^[0-9]+$ ]] && [ -n "${t}" ] || return 1
    kill -0 "${p}" 2>/dev/null && tr '\0' ' ' 2>/dev/null < "/proc/${p}/cmdline" | grep -q -- " watch ${t} "
}

# Starts the watcher of trial TOKEN, from a copy of this script (the user
# may copy a new one over it meanwhile), in a session of its own (no
# Ctrl-C, no hangup from this terminal). Prints its pid once it runs.
start_watcher() {
    local token=$1 log=${STATE}/watch.log i p
    # (run from that copy, it is the copy already)
    if [ "$(realpath -m -- "${STATE}/lq-mirage-net.sh")" != "${SELF}" ]; then
        run sudo install -m 0755 "${SELF}" "${STATE}/lq-mirage-net.sh" >&2 || return 1
    fi
    [ ! -e "${log}" ] || sudo mv -f "${log}" "${log}.1" || return 1
    sudo install -m 0644 -o "$(id -un)" /dev/null "${log}" || return 1
    setsid bash "${STATE}/lq-mirage-net.sh" watch "${token}" >> "${log}" 2>&1 < /dev/null 9<&- &
    for i in $(seq 100); do
        p=$(sed -n "s/^.* watching trial ${token} (pid \([0-9]*\))\$/\1/p" "${log}" | tail -n 1)
        if [ -n "${p}" ] && kill -0 "${p}" 2>/dev/null; then echo "${p}"; return 0; fi
        command -p sleep 0.1
    done
    { echo "the watcher did not start; ${log}:"; tail -n 5 "${log}" | printable | sed 's/^/  /'; } >&2 || true
    return 1
}

# VM has stopped: qubesd says so. No answer (it is restarted by a dom0
# update, say) is not a stop.
vm_stopped() { local r=0; is_running "${VM}" || r=$?; [ "${r}" = 1 ]; }

# A rollback is due (WHY: expired or stopped): the trial's time is up, or
# VM has stopped
rollback_due() {
    local dl; dl=$(trial_get deadline); [[ "${dl}" =~ ^[0-9]+$ ]] || dl=0
    [ "$(uptime_s)" -ge "${dl}" ] || { [ "$1" = stopped ] && vm_stopped; }
}

# The trial's watcher (try starts it). Rolls back once the trial's time is
# up, or once VM has stopped (seen twice, 5 s apart, after the switch),
# if the trial is still the same one, as it is when it holds the lock.
cmd_watch() {
    local token=${1:-} dl why gone=0 r
    [[ "${token}" =~ ^[0-9a-f-]{36}$ ]] || die "watch: not a trial token"
    # it rolls back with sudo, with no terminal to give a password on
    sudo -n true 2>/dev/null \
        || die "trial ${token}: sudo asks for a password here (no terminal), so this watcher could not roll back: not watching"
    WATCH_TOKEN=${token}
    trap watch_exit EXIT
    echo "$(date '+%F %T') watching trial ${token} (pid $$)"
    while :; do
        if [ "$(trial_get token)" != "${token}" ]; then
            echo "$(date '+%F %T') trial ${token} is over (kept or rolled back)"; WATCH_DONE=1; return 0
        fi
        why=""
        dl=$(trial_get deadline); [[ "${dl}" =~ ^[0-9]+$ ]] || dl=0
        if [ "$(uptime_s)" -ge "${dl}" ]; then
            why=expired
        elif [ "$(trial_get switched)" = 1 ] && vm_stopped; then
            gone=$((gone + 1)); [ "${gone}" -lt 2 ] || why=stopped
        else
            gone=0
        fi
        if [ -n "${why}" ]; then
            lock   # waits for a command under way (try, keep, extend, test, rollback)
            if [ "$(trial_get token)" = "${token}" ] && rollback_due "${why}"; then
                r=0; watch_rollback "${token}" "${why}" || r=$?
                [ "${r}" = 2 ] || { WATCH_DONE=1; return 0; }
            fi
            unlock
            gone=0
            continue
        fi
        dl=$((dl - $(uptime_s)))
        [ "${dl}" -le 5 ] || dl=5
        [ "${dl}" -ge 1 ] || dl=1
        command -p sleep "${dl}"
    done
}

# The watcher ends other than by the trial's end or its own rollback (a
# kill, a failure): nothing rolls back by itself now, which the desktop is told
WATCH_DONE="" WATCH_TOKEN=""
watch_exit() {
    [ -z "${WATCH_DONE}" ] || return 0
    echo "$(date '+%F %T') trial ${WATCH_TOKEN}: the watcher stops before the trial's end: nothing rolls back by itself" || true
    desktop "The trial of ${VM}: its watcher stopped before the trial's end, so nothing will roll back by itself. ${STATE}/watch.log says why; run ${STATE}/lq-mirage-net.sh rollback (or extend, which starts another watcher)"
}

# On dom0's desktop, if this session has one
desktop() { timeout 10 notify-send "lq-mirage-net" "$1" > /dev/null 2>&1 < /dev/null 9<&- || true; }

# The watcher's rollback (it holds the lock): up to 3 attempts, RETRY_S
# apart with the lock let go in between, each in a subshell (a die in it
# ends only that attempt), each told to the desktop as it went. Returns 2
# if, between attempts, the rollback stopped being due (extend, or VM
# running again after an attempt that changed nothing).
watch_rollback() {
    local token=$1 why=$2 what rc halted stale n=1
    trap '' INT TERM HUP PIPE
    set +e
    case "${why}" in
        stopped) what="ended: ${VM} stopped" ;;
        *) what="was not kept in time" ;;
    esac
    while :; do
        echo "$(date '+%F %T') trial ${token} ${what}: rolling back to ${OLD} (attempt ${n} of 3)"
        ( ROLLBACK_REASON=${why} cmd_rollback )
        rc=$?
        echo "$(date '+%F %T') trial ${token}: rollback ended (${rc})"
        if [ "${rc}" = 0 ]; then
            halted=$(halted_fws)
            stale=$(stale_fws)
            desktop "The trial of ${VM} ${what}: back on ${OLD}${halted:+, but not running: ${halted% }}${stale:+, but not restarted: ${stale% }} (${STATE}/watch.log)"
            return 0
        fi
        if [ "${rc}" = 3 ]; then
            desktop "The trial of ${VM} ${what}, but the rollback could not start (attempt ${n} of 3; no qube was moved): ${STATE}/watch.log says why$([ "${n}" -lt 3 ] || echo "; no more attempts: run ${STATE}/lq-mirage-net.sh rollback")"
        else
            desktop "The trial of ${VM} ${what}, and the rollback FAILED (attempt ${n} of 3): qubes may have no network. ${STATE}/watch.log says why; then run: ${STATE}/lq-mirage-net.sh rollback"
        fi
        [ "${n}" -lt 3 ] || return 1
        n=$((n + 1))
        unlock
        command -p sleep "${RETRY_S}"
        lock
        if [ "$(trial_get token)" != "${token}" ]; then
            echo "$(date '+%F %T') trial ${token} ended meanwhile (kept or rolled back)"; return 0
        fi
        if ! rollback_due "${why}"; then
            echo "$(date '+%F %T') trial ${token}: no longer due (extended, or ${VM} running again): watching again"
            return 2
        fi
    done
}

# The lines of the unikernel's console log since its last boot
since_boot() { awk '/Solo5: Bindings version/ { n = 0 } { b[n++] = $0 } END { for (i = 0; i < n; i++) print b[i] }'; }

# xl dmesg lines that report a DMA (IOMMU) fault for the device SBDF:
# VT-d "DMAR:[DMA Read] Request device [SBDF] fault addr ...", AMD-Vi
# "IO_PAGE_FAULT: SBDF ..." (not iommu=debug's map and unmap lines). Not
# the first line: once Xen's console ring has wrapped (it drops bytes, not
# lines), that is the tail of an older line, which would match no saved one.
# 1 if xl dmesg fails: that is not "no fault".
iommu_lines() {
    local d; d=$(sudo xl dmesg 2>/dev/null | printable) || return 1
    sed 1d <<< "${d}" | grep -a -i -F -- "$1" | grep -a -i 'fault' || true
}
# Those lines on stdin that are not among the lines of file $1 (each line
# of $1 matches one line once): new since $1 was saved, even if Xen's
# console ring has dropped some of the old ones since. A new fault the
# same as one already there when $1 was saved is missed.
lines_not_in() { awk 'FILENAME == ARGV[1] { b[$0]++; next } { if (b[$0] > 0) b[$0]--; else print }' "$1" -; }

# Saves what shows how VM did, before a rollback stops it: NetStatus (gone
# once it stops), its console since its boot, the stubdomain's log, xl
# dmesg. In REPORTS/DATE-WHY-PID; the last REPORTS_KEEP are kept. Each
# step may fail (a log not there yet) without ending it. CLIENTS: the qubes
# on VM, if the caller knows them.
collect() {
    local why=$1 d old r=0 runs=yes
    shift
    d=${REPORTS}/$(date +%Y%m%d-%H%M%S)-${why}-$$
    sudo install -d -m 0755 -o "$(id -un)" "${REPORTS}" "${d}" || return 1
    is_running "${VM}" || r=$?
    case "${r}" in 1) runs=no ;; 2) runs="not known" ;; esac
    {
        echo "lq-mirage-net.sh evidence (${why}), $(date '+%F %T %z')"
        echo "${VM}: running=${runs}" \
             "kernel=$(qvm-prefs "${VM}" kernel 2>/dev/null) kernelopts=$(qvm-prefs "${VM}" kernelopts 2>/dev/null)"
        echo "== ${KDIR}"; (cd "${KDIR}" 2>/dev/null && sha256sum vmlinuz initramfs modules.img)
        echo "== trial"; cat "${TRIALF}" 2>/dev/null || echo none
        [ $# != 0 ] || set -- $(clients_of "${VM}")
        echo "== qubes using ${VM}: $*"
    } > "${d}/info.txt" 2>&1
    if [ "${r}" != 1 ]; then
        ask_status > "${d}/netstatus.txt" 2>&1 || true
    fi
    log_tail 20000 "${LOGDIR}/guest-${VM}.log" | since_boot > "${d}/console.log" || true
    log_tail 500 "${LOGDIR}/guest-${VM}-dm.log" > "${d}/dm.log" || true
    sudo xl dmesg 2>/dev/null | tail -n 2000 | printable > "${d}/xl-dmesg.txt" || true
    for old in $(ls -1d "${REPORTS}"/*/ 2>/dev/null | head -n -"${REPORTS_KEEP}" || true); do sudo rm -rf -- "${old}" || true; done
    echo "evidence saved in ${d}"
}

# Sends the saved evidence it has not sent to QUBE before (QUBE's
# qfile-unpacker refuses a file that exists, and stops there, keeping what
# it unpacked): one directory at a time, each listed once it is there
cmd_report() {
    local q=${1:-} d new="" sent n=0
    [ -n "${q}" ] || q=$(cat "${STATE}/build-qube" 2>/dev/null || true)
    [ -n "${q}" ] || die "report QUBE: the qube to send ${REPORTS} to"
    is_qube_name "${q}" || die "${q}: not a qube name"
    sent=${STATE}/reports-sent-${q}
    vm_stopped || collect report || true
    for d in $(ls -1d "${REPORTS}"/*/ 2>/dev/null | sed 's:/$::' || true); do
        grep -qxF -- "${d##*/}" "${sent}" 2>/dev/null || new="${new} ${d}"
    done
    if [ -z "${new}" ]; then echo "nothing new to send to ${q} (${sent} lists what was)"; return 0; fi
    for d in ${new}; do
        run qvm-copy-to-vm "${q}" "${d}" \
            || die "${d##*/} did not reach ${q} (${n} sent before it). If part of it is there, in" \
                   "~/QubesIncoming/dom0/${d##*/}, remove it in ${q}; then $0 report ${q} again"
        echo "${d##*/}" | sudo tee -a "${sent}" > /dev/null
        n=$((n + 1))
    done
    echo "sent to ${q}: ~/QubesIncoming/dom0/ (${n} director(ies))"
}

# test: one line per check, PASS WARN FAIL or SKIP, and INFO lines
T_PASS=0 T_WARN=0 T_FAIL=0 T_SKIP=0
t_line() {
    local k=$1; shift
    echo "${k} $*" || true
    case "${k}" in
        PASS) T_PASS=$((T_PASS + 1)) ;; WARN) T_WARN=$((T_WARN + 1)) ;;
        FAIL) T_FAIL=$((T_FAIL + 1)) ;; SKIP) T_SKIP=$((T_SKIP + 1)) ;;
    esac
}

# The probe's disposable template, in DVM; says why not (SKIP) and returns
# 1 if none
DVM=""
probe_dvm() {
    local d=${PROBE}
    DVM=""
    case "${d}" in
        none) t_line SKIP "probe: LQ_MIRAGE_NET_PROBE=none"; return 1 ;;
        dispvm) d=$(qubes-prefs default_dispvm 2>/dev/null || true) ;;
    esac
    if [ -z "${d}" ] || [ "${d}" = None ] || [ "${d}" = "-" ]; then
        t_line SKIP "probe: no default disposable template (qubes-prefs default_dispvm); LQ_MIRAGE_NET_PROBE=NAME names one"
        return 1
    fi
    is_qube_name "${d}" || { t_line SKIP "probe: ${d}: not a qube name"; return 1; }
    # a Whonix workstation reaches nothing without its gateway
    local tags tmpl
    if ! tags=$(ask qvm-tags "${d}" list) || ! tmpl=$(ask qvm-prefs -- "${d}" template); then
        t_line SKIP "probe: could not read ${d}'s tags and template (does qubesd answer?)"
        return 1
    fi
    if has_name anon-vm <<< "${tags}" || [[ "${tmpl}" == *whonix* ]]; then
        t_line SKIP "probe: ${d} is a Whonix workstation; LQ_MIRAGE_NET_PROBE=NAME of another disposable template"
        return 1
    fi
    if [ "$(qvm-prefs "${d}" template_for_dispvms 2>/dev/null || true)" != True ]; then
        t_line SKIP "probe: ${d} is not a disposable template (template_for_dispvms)"
        return 1
    fi
    DVM=${d}
}

# The probe qube is this script's: it set the feature lq-mirage-net-probe,
# or it is a disposable of that name made while STATE/probe-creating named
# it (written before qvm-create, removed once the feature is set): stopped
# before the feature was set, or in qvm-create, which makes the qube first
# and then sets its properties one by one
probe_ours() {
    [ "$(qvm-features "${PROBE_VM}" lq-mirage-net-probe 2>/dev/null || true)" = 1 ] && return 0
    [ "$(cat "${STATE}/probe-creating" 2>/dev/null)" = "${PROBE_VM}" ] \
        && [ "$(qvm-prefs "${PROBE_VM}" klass 2>/dev/null || true)" = DispVM ]
}

# The probe qube goes, if it is this script's
probe_cleanup() {
    local i r=0
    is_there "${PROBE_VM}" || r=$?
    [ "${r}" != 1 ] || return 0
    if [ "${r}" = 2 ]; then
        echo "qubesd does not say whether test's probe is still there: if it is, qvm-kill ${PROBE_VM}" >&2 || true
        return 0
    fi
    if ! probe_ours; then
        echo "${PROBE_VM} exists but is not this script's probe: left as it is" >&2
        return 0
    fi
    run qvm-kill "${PROBE_VM}" > /dev/null 2>&1 || true
    if is_there "${PROBE_VM}"; then run qvm-remove --force "${PROBE_VM}" > /dev/null 2>&1 || true; fi
    # Qubes removes an auto_cleanup disposable once it has stopped
    for i in $(seq 20); do
        r=0; is_there "${PROBE_VM}" || r=$?
        if [ "${r}" = 1 ]; then sudo rm -f "${STATE}/probe-creating"; return 0; fi
        [ "${r}" != 2 ] || break
        sleep 0.5
    done
    echo "${PROBE_VM} is still there" >&2
}

# The script the probe runs (bash -s, as its default user)
probe_script() {
    cat <<EOS
h='${PROBE_HOST}'; url='${PROBE_URL}'; a=; ok=; i=0
while [ \$i -lt 12 ]; do
    a=\$(getent ahostsv4 "\$h" 2>/dev/null | awk 'NR == 1 { print \$1 }')
    if [ -n "\$a" ] && timeout 10 bash -c "exec 3<>/dev/tcp/\$a/443" 2>/dev/null; then ok=1; break; fi
    i=\$((i + 1)); sleep 5
done
echo "dns \${a:-none}"
if [ -n "\$ok" ]; then echo "tcp ok after \$i retries"; else echo "tcp failed"; fi
if command -v curl > /dev/null 2>&1; then
    echo "https \$(curl -sS -m 30 -o /dev/null -w '%{http_code} %{time_total}s' "https://\$h/" 2>&1 | tail -n 1)"
    [ -z "\$url" ] || echo "download \$(curl -sS -m 300 -o /dev/null -w '%{size_download} bytes at %{speed_download} B/s' "\$url" 2>&1 | tail -n 1)"
else
    echo "https no curl in this qube"
    [ -z "\$url" ] || echo "download no curl in this qube"
fi
EOS
}

# Runs the script that function $3 prints in the probe qube, for up to $1
# seconds; PROBE_OUT is its output (at most $2 bytes). In the background
# and waited for, so a Ctrl-C or hangup runs the caller's trap at once: the
# terminal's signals do not reach qvm-run, which timeout puts in a process
# group of its own (and bash runs a trap only once a command in the
# foreground has ended). The trap kills the probe, which ends qvm-run.
# timeout signals its whole process group (qvm-run's qrexec-client too,
# which holds the pipe), so a wedged probe cannot hold test past $1. No
# part of it holds the lock (9<&-): the trap's exit is not delayed for it.
# --no-autostart: a probe that stopped is not started again (nor its netvm).
PROBE_TMP=""
probe_run() {
    PROBE_OUT=""
    PROBE_TMP=$(mktemp) || return 0
    { "$3" | timeout "$1" qvm-run --no-autostart --pass-io --no-gui "${PROBE_VM}" 'bash -s' 2>/dev/null \
        | printable | head -c "$2" > "${PROBE_TMP}"; } 9<&- &
    wait $! || true
    PROBE_OUT=$(cat "${PROBE_TMP}")
    rm -f "${PROBE_TMP}"; PROBE_TMP=""
}

# UDP to its gateway (VM), until it is killed
flood_script() {
    cat <<'EOS'
g=$(qubesdb-read /qubes-gateway 2>/dev/null)
[ -n "$g" ] || { echo "no gateway"; exit 1; }
nohup bash -c 'exec 3>/dev/udp/'"$g"'/9; while :; do printf "%1400s" "" >&3 2>/dev/null; done' > /dev/null 2>&1 &
echo "flood to $g"
EOS
}

test_status() {
    local s=$1 k v
    case "${s}" in
        "") t_line FAIL "status: no answer from liteqube.NetStatus (no qrexec agent? $0 logs)"; return ;;
        FAILED:*) t_line FAIL "status: ${s}"; return ;;
        *link=down*|*"uplink=[none]"*) t_line FAIL "status: no link or no address: ${s%% mac=*}"; return ;;
        link=*) t_line PASS "status: ${s%% mac=*}" ;;
        *) t_line FAIL "status: not understood: ${s:0:200}"; return ;;
    esac
    # counters that stay 0 when all is well
    for k in rx_errors bad_checksum unparseable uplink_write_errors tx_hold_timeouts tx_stalls tx_restarts client_tx_null client_tx_unreadable rx_oom_drops client_oom_drops async_errors; do
        v=$(sed -n "s/.* ${k}=\([0-9]*\).*/\1/p" <<< "${s}")
        [ -z "${v}" ] || [ "${v}" = 0 ] || t_line WARN "counter ${k}=${v} (README: NetStatus fields)"
    done
    v=$(sed -n 's/.* mem_free=\([0-9]*\)%.*/\1/p' <<< "${s}")
    [ -z "${v}" ] || [ "${v}" -ge 20 ] || t_line WARN "counter mem_free=${v}%: little memory left"
}

test_console() {
    local log=${LOGDIR}/guest-${VM}.log body errs n
    body=$(log_tail 20000 "${log}" | since_boot)
    if [ -z "${body}" ]; then t_line SKIP "console: ${log} empty or unreadable"; return; fi
    errs=$(grep -a -E '\[ERROR\]|Solo5: (ABORT|solo5_abort|trap|Trap|unhandled event)|^Fatal error|Assertion' <<< "${body}" || true)
    if [ -n "${errs}" ]; then
        t_line FAIL "console: $(wc -l <<< "${errs}") error line(s) since ${VM} booted; the first:"
        head -n 5 <<< "${errs}" | cut -c 1-200 | sed 's/^/    /'
    else
        t_line PASS "console: no error line since ${VM} booted ($(wc -l <<< "${body}") lines)"
    fi
    n=$(grep -a -c '\[WARNING\]' <<< "${body}" || true)
    if [ "${n:-0}" != 0 ]; then
        t_line WARN "console: ${n} warning line(s); the most frequent:"
        grep -a '\[WARNING\]' <<< "${body}" | sed 's/^[^ ]* //' | cut -c 1-160 | sort | uniq -c | sort -rn | head -n 3 | sed 's/^/    /'
    fi
}

test_iommu() {
    local sbdf="" lines n dev
    if trial_this_boot; then sbdf=$(trial_get sbdf); fi
    if [ -z "${sbdf}" ]; then
        dev=$(find_nic 2>/dev/null || true)
        [ "$(echo "${dev}" | wc -w)" != 1 ] || sbdf=$(sbdf_of "${dev}")
    fi
    if [ -z "${sbdf}" ]; then t_line SKIP "iommu: which NIC? (LQ_MIRAGE_NET_DEV)"; return; fi
    if trial_this_boot && [ "$(trial_get sbdf)" = "${sbdf}" ] && [ -e "${STATE}/faults-at-start" ]; then
        lines=$(iommu_lines "${sbdf}" | lines_not_in "${STATE}/faults-at-start") \
            || { t_line SKIP "iommu: xl dmesg could not be read (sudo xl dmesg)"; return; }
        n=$(grep -c . <<< "${lines}" || true)
        if [ "${n}" != 0 ]; then
            t_line FAIL "iommu: ${n} DMA fault line(s) for ${sbdf} in xl dmesg since the trial started; the last:"
            tail -n 3 <<< "${lines}" | cut -c 1-200 | sed 's/^/    /'
        else
            t_line PASS "iommu: no new DMA fault line for ${sbdf} in xl dmesg since the trial started"
        fi
        return
    fi
    lines=$(iommu_lines "${sbdf}") || { t_line SKIP "iommu: xl dmesg could not be read (sudo xl dmesg)"; return; }
    n=$(grep -c . <<< "${lines}" || true)
    if [ "${n}" != 0 ]; then
        t_line WARN "iommu: ${n} DMA fault line(s) for ${sbdf} in xl dmesg (since dom0 booted, not only this run); the last:"
        tail -n 3 <<< "${lines}" | cut -c 1-200 | sed 's/^/    /'
    else
        t_line PASS "iommu: no DMA fault line for ${sbdf} in xl dmesg"
    fi
}

test_probe() {
    local dvm out dns tcp https dl t=${PROBE_TIME}
    probe_dvm || return 0
    dvm=${DVM}
    probe_cleanup
    # (no answer is no fault of VM's: SKIP, which rolls no trial back)
    local r=0
    is_there "${PROBE_VM}" || r=$?
    case "${r}" in
        0) t_line FAIL "probe: ${PROBE_VM} exists already, not as this script's"; return ;;
        2) t_line SKIP "probe: qubesd does not say whether ${PROBE_VM} exists already"; return ;;
    esac
    r=0; is_running "${VM}" || r=$?
    case "${r}" in
        1) t_line FAIL "probe: ${VM} is not running"; return ;;
        2) t_line SKIP "probe: qubesd does not say whether ${VM} runs"; return ;;
    esac
    trap 'probe_cleanup; rm -f "${PROBE_TMP}"; exit 130' INT TERM HUP
    # Made with no netvm, started, and only then connected to VM: Qubes
    # starts a qube's halted netvm with it, but refuses to connect a running
    # qube to a halted netvm, so the probe never starts VM (stopped, say,
    # since the check above), which would hide that it stopped.
    sudo tee "${STATE}/probe-creating" <<< "${PROBE_VM}" > /dev/null || true
    if ! run qvm-create --class DispVM --template "${dvm}" --label red \
            --property netvm= --property auto_cleanup=True "${PROBE_VM}"; then
        t_line FAIL "probe: could not create ${PROBE_VM} from ${dvm}"; probe_cleanup; trap - INT TERM HUP; return
    fi
    if qvm-features "${PROBE_VM}" lq-mirage-net-probe 1; then sudo rm -f "${STATE}/probe-creating"; fi
    echo "probe: ${PROBE_VM} (from ${dvm}) starts"
    if ! run qvm-start "${PROBE_VM}"; then
        t_line FAIL "probe: ${PROBE_VM} did not start"; probe_cleanup; trap - INT TERM HUP; return
    fi
    if ! run qvm-prefs --quiet --set "${PROBE_VM}" netvm "${VM}"; then
        t_line FAIL "probe: ${PROBE_VM} could not be connected to ${VM} (stopped since?)"; probe_cleanup; trap - INT TERM HUP; return
    fi
    [ -z "${PROBE_URL}" ] || t=$((t + 330))
    echo "probe: connected to ${VM}; up to $(((t + 59) / 60)) minutes"
    probe_run "${t}" 4096 probe_script; out=${PROBE_OUT}
    dns=$(sed -n 's/^dns //p' <<< "${out}" | head -n 1)
    tcp=$(sed -n 's/^tcp //p' <<< "${out}" | head -n 1)
    https=$(sed -n 's/^https //p' <<< "${out}" | head -n 1)
    dl=$(sed -n 's/^download //p' <<< "${out}" | head -n 1)
    if [ -z "${out}" ]; then
        t_line FAIL "probe: no answer from ${PROBE_VM} (did it start? qrexec?)"
    elif [[ "${tcp}" == ok* ]]; then
        t_line PASS "probe: ${PROBE_HOST} resolved (${dns}) and its port 443 reached (${tcp}) by a Linux client of ${VM}"
    else
        t_line FAIL "probe: ${PROBE_HOST}: dns ${dns:-?}, tcp ${tcp:-?} (a Linux client of ${VM})"
    fi
    case "${https}" in
        [23][0-9][0-9]" "*) t_line PASS "probe: HTTPS GET https://${PROBE_HOST}/: ${https}" ;;
        "") t_line SKIP "probe: no HTTPS answer line" ;;
        *curl*) t_line SKIP "probe: ${https}" ;;
        *) t_line FAIL "probe: HTTPS GET https://${PROBE_HOST}/: ${https:0:200} (TCP connects but data does not pass: MTU, checksums, offload?)" ;;
    esac
    if [ -n "${dl}" ]; then echo "INFO probe: ${PROBE_URL}: ${dl}"
    elif [ -n "${PROBE_URL}" ]; then t_line WARN "probe: no result for ${PROBE_URL} (cut by the ${t} s limit?)"; fi
    [ -z "${KILL_TEST}" ] || test_kill
    probe_cleanup
    trap - INT TERM HUP
}

# The probe killed while it sends: does VM go on?
test_kill() {
    local out s
    is_running "${PROBE_VM}" || { t_line SKIP "kill: ${PROBE_VM} is not running, or qubesd does not say so"; return; }
    probe_run 30 512 flood_script; out=${PROBE_OUT}
    case "${out}" in "flood to "*) ;; *) t_line SKIP "kill: the probe did not start sending (${out:0:100})"; return ;; esac
    sleep 3
    run qvm-kill "${PROBE_VM}" > /dev/null 2>&1 || { t_line SKIP "kill: qvm-kill ${PROBE_VM} failed"; return; }
    sleep 5
    s=$(netstatus)
    [ -n "${s}" ] || { sleep 3; s=$(netstatus); }
    # (its answer shows that it runs: asking never starts it)
    if [[ "${s}" == link=* ]]; then
        t_line PASS "kill: ${VM} answers after a client was killed while sending (${out})"
        echo "INFO kill: $(grep -o -E '(client_tx_null|client_tx_unreadable|client_busy_drops|async_errors)=[0-9]+' <<< "${s}" | tr '\n' ' ')"
    else
        t_line FAIL "kill: after a client was killed while sending, ${VM}: ${s:0:200}"
    fi
}

cmd_test() {
    local c s
    set +e
    T_PASS=0 T_WARN=0 T_FAIL=0 T_SKIP=0
    echo "== test ${VM} (EXPERIMENTAL)"
    if vm_stopped; then
        t_line FAIL "running: ${VM} is not running"
        test_console
    else
        case "${Q_NOW}" in
            ""|unknown) t_line WARN "running: qubesd does not say whether ${VM} runs" ;;
            *) t_line PASS "running: ${VM}" ;;
        esac
        s=$(netstatus)
        # one call lost is no fault: once more
        [ -n "${s}" ] || { sleep 3; s=$(netstatus); }
        test_status "${s}"
        test_console
        test_iommu
        echo "INFO qubes using ${VM}: $(clients_of "${VM}" | tr '\n' ' ')"
        test_probe
    fi
    for c in $(halted_fws); do t_line FAIL "firewall: ${c} did not start again after its restart: qvm-start ${c}"; done
    for c in $(stale_fws); do
        t_line FAIL "firewall: ${c} was not restarted after its netvm was changed: its uplink may be dead: qvm-shutdown --wait --force ${c} && qvm-start ${c}"
    done
    echo "not tested here: a link flap (unplug the cable 10 s, then link_flaps), a large download" \
         "(LQ_MIRAGE_NET_PROBE_URL), a client killed while sending (LQ_MIRAGE_NET_KILL_TEST=1)," \
         "clients other than the probe (fw-net, say, a mirage one), Windows clients, suspend"
    echo "test: ${T_PASS} pass, ${T_WARN} warn, ${T_FAIL} fail, ${T_SKIP} skip"
    [ "${T_FAIL}" = 0 ]
}

# The trial's state, for status and check
trial_report() {
    if [ ! -e "${TRIALF}" ]; then
        [ ! -s "${STATE}/watch.log" ] || echo "last trial's watcher: $(tail -n 1 "${STATE}/watch.log" | printable)"
        return 0
    fi
    if ! trial_this_boot; then
        echo "warning: a trial of ${VM} was under way when dom0 last restarted; the qubes it moved" \
             "may still name ${VM} as their netvm: $0 rollback" >&2
        ! qvm-check --quiet --running "${VM}" 2>/dev/null \
            || echo "warning: ${VM} is running (started as some qube's netvm), with no watcher and no time limit" >&2
        return 0
    fi
    # the watcher's last word on this trial: a rollback under way or failed
    local last; last=$(grep -a -F -- "trial $(trial_get token)" "${STATE}/watch.log" 2>/dev/null | tail -n 1 | printable)
    case "${last}" in
        *": rolling back to "*|*": rollback ended ("[1-9]*)
            echo "warning: the trial's watcher began a rollback, which is under way or failed (${STATE}/watch.log):" >&2
            tail -n 4 "${STATE}/watch.log" | printable | sed 's/^/    /' >&2
            echo "  if it is not under way (status shows no watcher, or a FAILED notice came): $0 rollback" >&2
            watcher_alive || echo "  (the watcher is not running)" >&2
            return 0 ;;
    esac
    [ ! -e "${STATE}/clients" ] \
        || echo "warning: a switch is under way, or did not finish: qubes in ${STATE}/clients may have no netvm;" \
                "if no switch is running, $0 rollback" >&2
    local left; left=$(( $(trial_get deadline) - $(uptime_s) ))
    [ "${left}" -ge 0 ] || left=0
    echo "trial since $(hhmm "$(trial_get started)"): back to ${OLD} at about $(hhmm "$(trial_get ends)")" \
         "(in about $(((left + 59) / 60)) min) unless: $0 keep   ($0 extend 30m: more time)"
    watcher_alive \
        || echo "warning: the trial's watcher (pid $(trial_get watcher)) is not running: nothing rolls back by itself;" \
                "$0 extend starts another, $0 keep or $0 rollback ends the trial" >&2
}

cmd_status() {
    trial_report
    warn_switched
    [ ! -e "${GUARD_UNIT}" ] || guard_report
    local s r=0
    is_running "${VM}" || r=$?
    [ "${r}" != 1 ] || { echo "${VM} is not running"; return 0; }
    [ "${r}" != 2 ] || echo "qubesd does not say whether ${VM} runs"
    # its errors too
    s=$(ask_status 2>&1 | sed "s/^/${VM}: /")
    echo "${s:-${VM}: no answer from liteqube.NetStatus (10 s at most; $0 logs)}"
}

cmd_logs() {
    echo "== xl dmesg (boot shim and hvmloader write to port 0xe9)"
    sudo xl dmesg | grep -a -E 'hvmboot|d[0-9]+\) (HVM|Loading|Booting|Invoking)' | tail -n 20 | printable | cut -c 1-2000 | sed 's/^/  /' || true
    # the qubes' lines are indented: the headings are the script's
    echo "== ${LOGDIR}/guest-${VM}.log (the unikernel)"
    log_tail 60 "${LOGDIR}/guest-${VM}.log" | sed 's/^/  /'
    echo "== ${LOGDIR}/guest-${VM}-dm.log (stubdomain: QEMU, PCI passthrough)"
    log_tail 40 "${LOGDIR}/guest-${VM}-dm.log" | sed 's/^/  /'
}

# A switch in this boot began to shut OLD down and did not finish
old_stopping() { [ "$(cat "${STATE}/old-stopping" 2>/dev/null)" = "$(boot_id)" ]; }

# Does a running qube use OLD as its netvm? 0 yes, 1 no, 2 not known.
# (Rollback's own are disconnected by now: their "-" is a "none".)
old_serves() {
    local c
    all_netvms $(cat "${STATE}/clients" 2>/dev/null) || return 2
    for c in $(clients_in "${QUBES}" "${OLD}"); do
        look_up "${QUBES}" "${c}"
        [ "${Q_STATE}" = Halted ] || return 0
    done
    return 1
}

# OLD halted, as a switch began: let it finish going down (qvm-shutdown
# --wait may refuse a qube already going down, or wait for it and kill it
# after --timeout), up to HALT_S seconds, then kill it. 0 once it is known
# to be halted. Not if OLD serves a running qube: qubesd refuses switch's
# qvm-shutdown (no --force) of a netvm that does, so OLD was not going down
# (its shutdown refused), or was started again since (by hand, say). Nor if
# that is not known: 1, and the caller stops (OLD may be on its way down, so
# it must not take OLD for running either).
old_halt() {
    local i r=0
    old_serves || r=$?
    case "${r}" in
        0)
            echo "${OLD} serves a running qube: it was not going down, and is not stopped now"
            return 0 ;;
        2)
            echo "$(no_list): ${OLD} may serve a running qube, and is not stopped by force" >&2
            return 1 ;;
    esac
    run qvm-shutdown --wait --force --timeout "${HALT_S}" "${OLD}" || true
    for i in $(seq "${HALT_S}"); do
        r=0; is_running "${OLD}" || r=$?
        [ "${r}" = 0 ] || break
        command -p sleep 1
    done
    if [ "${r}" = 0 ]; then
        run qvm-kill "${OLD}" || true
        is_running "${OLD}" || true
    fi
    [ "${Q_NOW}" = Halted ]
}

# FILE (FW_DOWN or FW_STALE) holds LINES from now on; without lines it goes
fw_save() {
    if [ -n "$2" ]; then printf '%s\n' "$2" | sudo tee "$1" > /dev/null
    elif [ -e "$1" ]; then sudo rm -f "$1"; fi
}
# QUBE's line in FILE goes; and is there one?
fw_forget() { fw_save "$1" "$(awk -v n="$2" '($1 "") != n' "$1" 2>/dev/null)" || true; }
fw_listed() { [ -n "$(awk -v n="$2" '($1 "") == n' "$1" 2>/dev/null)" ]; }

# The netvm of QUBES is being changed: those that LIST (all_qubes) shows as
# mirage firewalls, running or not known to be halted, go into FW_STALE, which
# holds them until they have been restarted, whichever command does that and
# however this one ends.
note_fws() {
    local list=$1 c boot add=""
    shift
    [ "${RESTART_FW}" = mirage ] || return 0
    boot=$(boot_id) || return 1
    for c in "$@"; do
        look_up "${list}" "${c}"
        case "${Q_STATE}" in Halted|gone) continue ;; esac
        [ -z "${Q_FW}" ] || add+="${c} ${Q_XID} ${boot}"$'\n'
    done
    [ -z "${add}" ] || fw_save "${FW_STALE}" \
        "$({ printf '%s' "${add}"; cat "${FW_STALE}" 2>/dev/null; } | awk '!seen[$1]++')"
}
# QUBE, which has the xid XID now (-: not known), is noted there and has not
# been started since (by hand, say: every start gives it another xid)
fw_stale() {
    local was
    was=$(awk -v n="$1" -v b="$(boot_id)" '($1 "") == n && $3 == b {print $2}' "${FW_STALE}" 2>/dev/null) || true
    [ -n "${was}" ] || return 1
    [ "${was}" = - ] || [ "$2" = - ] || [ "${was}" = "$2" ]
}

# The last step of a switch and of a rollback: restart the mirage firewalls
# among QUBES, and those noted earlier (note_fws) that still wait for it.
# Never fails: the qubes are moved by then. FW_DOWN names those it has begun
# to shut down, until they have started again: one that an interruption or a
# failure left halted is started by the next one, whichever command that is.
# One is in both lists until it has halted: it may be on its way down.
restart_mirage_fws() {
    local c net why="${OLD}'s return"
    [ -z "${RESTART_WHY:-}" ] || why=${RESTART_WHY}
    # by its xid now: one started since it was noted had the old netvm, or none
    if [ $# != 0 ]; then
        all_qubes || true
        note_fws "${QUBES}" "$@" || true
    fi
    for c in $({ cut -d' ' -f1 "${FW_STALE}"; cat "${FW_DOWN}"; } 2>/dev/null | awk '!seen[$0]++'); do
        all_qubes || true   # (what there is about this one is enough)
        look_up "${QUBES}" "${c}"
        case "${Q_STATE}" in
        unknown)   # it stays noted
            [ "${RESTART_FW}" = mirage ] || fw_listed "${FW_DOWN}" "${c}" || continue
            ;;
        gone)   # removed since: forgotten
            fw_forget "${FW_STALE}" "${c}"; fw_forget "${FW_DOWN}" "${c}"
            continue
            ;;
        Halted)
            if ! fw_listed "${FW_DOWN}" "${c}"; then
                fw_forget "${FW_STALE}" "${c}"   # halted by someone else: its next start will do
                continue
            fi
            echo "${c}: a mirage firewall that an earlier restart left halted, starting it"
            if run qvm-start --skip-if-running "${c}"; then
                fw_forget "${FW_STALE}" "${c}"; fw_forget "${FW_DOWN}" "${c}"
                continue
            fi
            ;;
        *)
            if ! fw_stale "${c}" "${Q_XID}"; then   # started since, by hand, say
                fw_forget "${FW_STALE}" "${c}"; fw_forget "${FW_DOWN}" "${c}"
                continue
            fi
            [ "${RESTART_FW}" = mirage ] || continue
            if [ -z "${Q_FW}" ]; then   # it has another kernel now
                fw_forget "${FW_STALE}" "${c}"
                continue
            fi
            # without a netvm it would need another restart once it has one
            net=${Q_NETVM}
            if [ -z "${net}" ] && net=$(ask qvm-prefs -- "${c}" netvm) && [ "${net:-None}" = None ]; then
                echo "${c}: a mirage firewall without a netvm now: not restarted before it has one" >&2
                continue
            fi
            echo "${c}: a mirage firewall (kernel ${Q_FW}), restarting it: its uplink may not follow ${why}; the qubes behind it are without network until it is up (LQ_MIRAGE_NET_RESTART_FW=none: not)"
            fw_listed "${FW_DOWN}" "${c}" || fw_save "${FW_DOWN}" "$({ cat "${FW_DOWN}" 2>/dev/null; echo "${c}"; })" || true
            if run qvm-shutdown --wait --force "${c}"; then
                fw_forget "${FW_STALE}" "${c}"   # any start will do now
                if run qvm-start "${c}"; then fw_forget "${FW_DOWN}" "${c}"; continue; fi
            fi
            ;;
        esac
        echo "could not restart ${c}: qvm-shutdown --wait --force ${c} && qvm-start ${c}" >&2
    done
    return 0
}
# Those that did not come back, each followed by a space (also one that qubesd
# says nothing about: it was going down). One that runs again goes off the
# list: halted later on purpose, it is not to be started. Not while it still
# waits for its restart: it may be on its way down.
halted_fws() {
    local c
    [ -s "${FW_DOWN}" ] || return 0
    all_qubes || true
    for c in $(cat "${FW_DOWN}"); do
        look_up "${QUBES}" "${c}"
        case "${Q_STATE}" in
            gone) fw_forget "${FW_DOWN}" "${c}" ;;
            Halted|unknown) printf '%s ' "${c}" ;;
            *) fw_stale "${c}" "${Q_XID}" || fw_forget "${FW_DOWN}" "${c}" ;;
        esac
    done
}
# Those that run, but were not restarted, likewise
stale_fws() {
    local c
    [ "${RESTART_FW}" = mirage ] && [ -s "${FW_STALE}" ] || return 0
    all_qubes || true
    for c in $(cut -d' ' -f1 "${FW_STALE}"); do
        look_up "${QUBES}" "${c}"
        case "${Q_STATE}" in Halted|gone) continue ;; esac
        ! fw_stale "${c}" "${Q_XID}" || printf '%s ' "${c}"
    done
}

# EVIDENCE_SAVED: rollback_after's earlier attempt got past that
EVIDENCE_SAVED=""
cmd_rollback() {
    local clients list left c r=0 failed="" auto_failed=""
    # test's disposable goes (it is not moved to OLD)
    probe_cleanup || true
    left=$(cat "${STATE}/clients" 2>/dev/null || true)
    # any qube using VM now (one that qubesd says nothing about, as while it
    # restarts, must not read as "none": it would stay on a halted VM), and
    # those an unfinished switch or rollback moved (it left their list)
    # unless their netvm was set to something else since
    all_netvms ${left} || die_unchanged "$(no_list): no qube moved back; $0 rollback again"
    list=${QUBES}
    clients=$(clients_in "${list}" "${VM}")
    # what shows how VM did, before it stops
    look_up "${list}" "${VM}"
    case "${Q_STATE}" in Halted|gone) r=1 ;; esac
    if [ -z "${EVIDENCE_SAVED}" ] && { [ "${r}" = 0 ] || [ -e "${TRIALF}" ]; }; then
        collect "${ROLLBACK_REASON:-rollback}" ${clients} || echo "evidence not saved" >&2
    fi
    for c in ${left}; do
        look_up "${list}" "${c}"
        [ "${Q_STATE}" != gone ] || continue   # removed since
        case "${Q_NETVM}" in
            ""|"${VM}") clients="${clients} ${c}" ;;
            "${OLD}") ;;
            *) echo "${c}: netvm ${Q_NETVM} now, left as it is" ;;
        esac
    done
    clients=$(printf '%s\n' ${clients} | sort -u)
    # the list again, before any disconnect: a rollback that stops half-way
    # can be run again without forgetting anyone
    if [ -n "${clients}" ]; then
        { sudo mkdir -p "${STATE}" && echo ${clients} | sudo tee "${STATE}/clients" > /dev/null; } \
            || die_unchanged "could not save the list of qubes to move (${STATE}/clients): no qube moved back"
    fi
    # from now on (no step above changed anything) TOR's
    # liteqube.WifiRequestAP goes to OLD again
    [ ! -e "${SWITCHED}" ] || run sudo rm -f "${SWITCHED}" || echo "could not remove ${SWITCHED}" >&2
    note_fws "${list}" ${clients} || echo "could not write ${FW_STALE}: a mirage firewall may stay without its restart" >&2
    for c in ${clients}; do run qvm-prefs --quiet --set "${c}" netvm '' || true; done
    run qvm-shutdown --wait --force "${VM}" || true
    # a VM that does not shut down holds the NIC that OLD needs (nobody uses
    # it any more: killed also if qubesd does not say whether it runs)
    vm_stopped || run qvm-kill "${VM}" || true
    if old_stopping; then
        old_halt || die "${OLD} has not halted (or qubesd does not answer); $(echo ${clients}) have no netvm. Run $0 rollback again"
        # halted: a rollback run again does not stop it again
        sudo rm -f "${STATE}/old-stopping" || true
    fi
    if ! run qvm-start --skip-if-running "${OLD}"; then
        # a start of VM that qubesd went on with after switch stopped waiting
        # for it (a Ctrl-C, START_S) may have taken the NIC meanwhile
        { ! vm_stopped && { run qvm-kill "${VM}" || true; } && run qvm-start --skip-if-running "${OLD}"; } \
            || die "${OLD} did not start; $(echo ${clients}) have no netvm. Fix ${OLD}, then run $0 rollback again"
    fi
    for c in ${clients}; do
        run qvm-prefs --quiet --set "${c}" netvm "${OLD}" || { echo "could not reconnect ${c} to ${OLD}" >&2; failed+=" ${c}"; }
    done
    # a VM that would still start with dom0 (keep, switch) races OLD for the
    # NIC then. Not if it is gone
    if ! run qvm-prefs --quiet --set "${VM}" autostart False; then
        r=0; is_there "${VM}" || r=$?
        [ "${r}" = 1 ] || [ "$(ask qvm-prefs -- "${VM}" autostart || true)" = False ] \
            || auto_failed="${VM} may still autostart, and take the NIC from ${OLD} when dom0 starts: run $0 rollback again, or qvm-prefs ${VM} autostart False"$'\n'
    fi
    run qvm-prefs --quiet --set "${OLD}" autostart True \
        || auto_failed+="${OLD} would not autostart: run $0 rollback again, or qvm-prefs ${OLD} autostart True"$'\n'
    aspm_boot_unhook || true
    # not from the hook itself (it stays, and does nothing with VM down)
    [ -n "${IN_SLEEP_HOOK}" ] || suspend_unhook || true
    guard_unhook || true
    # the firewalls that are back, also when a step above failed: the next
    # attempt leaves out what is on OLD already
    [ -z "${failed}${auto_failed}" ] || restart_mirage_fws ${clients}
    if [ -n "${failed}" ]; then
        echo "not back on ${OLD}:${failed}; fix that, then run $0 rollback again" >&2
        return 1
    fi
    if [ -n "${auto_failed}" ]; then
        printf '%s' "${auto_failed}" >&2
        return 1
    fi
    # a trial ends here (its watcher sees the marker gone); on a failure
    # above it stays, and status says so
    sudo rm -f "${STATE}/clients" "${STATE}/old-stopping" "${TRIALF}"
    echo "back on ${OLD}; ${VM} keeps its NIC assignment (it can only start while ${OLD} is down)"
    [ ! -e "${POLICY}" ] || echo "${VM}, its kernel and its policy (${POLICY}) stay: $0 uninstall removes them"
    restart_mirage_fws ${clients}
}

# The recovery service (guard on; off unless asked for): a dom0 unit, run as
# the user who turned it on, that watches VM once it has been kept (or
# switched to) and brings the network back if VM crashes or hangs. It never
# touches the NIC's assignment. It acts only if
#   - VM stands in for OLD for good: it autostarts, OLD does not run, and no
#     trial, unfinished switch or suspend is under way; and
#   - it has seen VM answer liteqube.NetStatus since VM last started; and
#   - nobody asked VM to stop: qubesd tells its listeners of every
#     qvm-shutdown before it begins (domain-pre-shutdown; dom0's own shutdown
#     is one too); and
#   - VM stopped and left a mark of a crash (the unikernel's abort, trap or
#     non-zero exit on its console, or Xen's own line for that domain), or it
#     runs and did not answer NetStatus GUARD_MISSES times in a row.
# A stop without such a mark may be a qvm-kill, of which qubesd tells
# nobody: then it only says so on the desktop.
# It starts VM again (and the mirage firewalls behind it, as after a resume).
# If that fails, or it has done so in the last GUARD_WINDOW_S seconds, or
# GUARD_DAY times in 24 hours, it goes back to OLD as rollback does, which
# turns the guard off: it cannot go round in circles.
GUARD_LISTEN='
import asyncio, sys
import qubesadmin, qubesadmin.events
WORDS = {"domain-pre-shutdown": "pre", "domain-shutdown-failed": "failed", "domain-start": "start",
         "domain-stopped": "stop", "domain-shutdown": "stop"}
def handle(subject, event, **kwargs):
    if event == "connection-established":
        print("connected", flush=True)
    elif subject is not None and str(subject) == sys.argv[1] and event in WORDS:
        print(WORDS[event], flush=True)
app = qubesadmin.Qubes()
events = qubesadmin.events.EventsDispatcher(app, enable_cache=False)
events.add_handler("*", handle)
asyncio.run(events.listen_for_events(vm=app.domains.get_blind(sys.argv[1]), reconnect=False))
'
IN_GUARD=""
G_ARMED="" G_ASKED="" G_SINCE=0 G_MISSES=0 G_XID=-
glog() { echo "$(date '+%F %T') $*" || true; }

# Does VM stand in for OLD, with nothing under way? Files only: cheap
guard_quiet() { [ ! -e "${TRIALF}" ] && [ ! -e "${STATE}/clients" ] && [ ! -e "${SLEEP_MARK}" ]; }
# and qubesd says that it was kept (no answer: no)
guard_kept() {
    local r=0
    [ "$(ask qvm-prefs -- "${VM}" autostart || true)" = True ] || return 1
    is_running "${OLD}" || r=$?
    [ "${r}" = 1 ]
}

# One word from the listener
guard_event() {
    case "$1" in
        # what was asked of VM before is not known: a while must pass first
        connected) G_ARMED=""; G_ASKED=""; G_SINCE=$(($(uptime_s) + GUARD_SETTLE_S)) ;;
        pre) G_ARMED=""; G_ASKED=1; glog "${VM} was asked to stop: left alone until it has started again" ;;
        failed) G_ASKED=""; G_SINCE=$(($(uptime_s) + GUARD_SETTLE_S)) ;;
        start) G_ARMED=""; G_ASKED=""; G_SINCE=0; G_MISSES=0; glog "${VM} was started" ;;
    esac
}
# what it has said until now (qubesd tells of a request before it carries it
# out, so it is there once VM has stopped)
guard_drain() {
    local ev r
    while :; do
        r=0; IFS= read -r -t 1 ev <&8 || r=$?
        [ "${r}" = 0 ] || break
        guard_event "${ev}"
    done
    [ "${r}" -gt 128 ] || die "guard: the connection to qubesd ended"
}

# VM's state and xid, from one answer, in Q_STATE and Q_XID
guard_look() {
    local list
    list=$(timeout 30 qvm-ls --raw-data --fields NAME,STATE,XID "${VM}" 2>/dev/null) || list=""
    Q_STATE=$(awk -F'|' -v n="${VM}" '($1 "") == n {print $2}' <<< "${list}")
    Q_XID=$(awk -F'|' -v n="${VM}" '($1 "") == n {print $3}' <<< "${list}")
}

# Why VM, which had the xid XID, stopped: the crash's line, or nothing
guard_mark() {
    local i m
    for i in 1 2 3; do
        [ "${i}" = 1 ] || command -p sleep 2   # its last lines may be on their way
        m=$(log_tail 20000 "${LOGDIR}/guest-${VM}.log" | since_boot \
            | grep -a -E 'Solo5: (ABORT: |trap: |solo5_abort\(\) called|solo5_exit\([1-9][0-9]*\) called)' | tail -n 1 || true)
        [ -n "${m}" ] || [[ ! "$1" =~ ^[0-9]+$ ]] || m=$(sudo -n xl dmesg 2>/dev/null | printable \
            | grep -a -E "d$1v[0-9]+ Triple fault|[Dd]omain $1 .*crashed|d$1v[0-9]+ .*domain_crash" | tail -n 1 || true)
        [ -z "${m}" ] || { cut -c 1-300 <<< "${m}"; return 0; }
    done
}

# Its restarts of VM, "BOOT_ID UPTIME" a line: how many in the last S seconds
guard_count() {
    awk -v b="$(boot_id)" -v t="$(($(uptime_s) - $1))" '$1 == b && $2 >= t {n++} END {print n + 0}' "${GUARD_LOG}" 2>/dev/null || echo 0
}
guard_note() {
    { tail -n 50 "${GUARD_LOG}" 2>/dev/null; echo "$(boot_id) $(uptime_s)"; } | sudo tee "${GUARD_LOG}.new" > /dev/null \
        && sudo mv -f "${GUARD_LOG}.new" "${GUARD_LOG}"
}

# VM up again: it answers, link and address or not (the cable may be out)
guard_wait() {
    local end=$((SECONDS + WAIT)) s
    while [ "${SECONDS}" -lt "${end}" ]; do
        s=$(netstatus)
        case "${s}" in FAILED:*) glog "${VM}: ${s}"; return 1 ;; link=*) glog "${VM}: ${s}"; return 0 ;; esac
        ! vm_stopped || return 1
        command -p sleep 2
    done
    return 1
}

# WHY (crashed, or hung), under the lock and with everything looked at
# again. 0: VM runs, or it was left alone; 1: back on OLD, or no way there
guard_recover() {
    local why=$1 mark=$2 nics d n rc bad=""
    lock
    guard_drain
    if [ -z "${G_ARMED}" ] || ! guard_quiet || ! guard_kept; then
        unlock; glog "${VM} ${why}, but it was asked to stop, or does not stand in for ${OLD} now: left alone"; return 0
    fi
    guard_look
    case "${why} ${Q_STATE}" in
        "crashed Halted") ;;
        "hung Running") [ -z "$(ask_status 2>/dev/null)" ] || { unlock; G_MISSES=0; return 0; } ;;
        *) unlock; glog "${VM} is ${Q_STATE:-not known to qubesd} now: left alone"; return 0 ;;
    esac
    # (asked just now, while NetStatus was awaited)
    guard_drain
    [ -n "${G_ARMED}" ] || { unlock; return 0; }
    glog "${VM} ${why}: ${mark}"
    collect "${why}" || glog "evidence not saved"
    EVIDENCE_SAVED=1
    if [ "$(guard_count "${GUARD_WINDOW_S}")" -gt 0 ]; then
        bad="again, within $((GUARD_WINDOW_S / 60)) minutes"
    elif [ "$(guard_count 86400)" -ge "${GUARD_DAY}" ]; then
        bad="more than ${GUARD_DAY} times in a day"
    elif ! guard_note; then
        bad="and ${GUARD_LOG} could not be written"
    else
        all_netvms || glog "$(no_list): a mirage firewall behind ${VM} may stay without its restart"
        note_fws "${QUBES}" $(clients_in "${QUBES}" "${VM}") || true
        [ "${why}" != hung ] || run qvm-kill "${VM}" || true
        if start_limited "${VM}"; then
            if nics=$(find_nic 2>/dev/null); then
                for d in ${nics}; do aspm_l12_off "$(sbdf_of "${d}")"; done
            fi
            if guard_wait; then
                RESTART_WHY="${VM}'s restart"
                restart_mirage_fws
                RESTART_WHY=""
                guard_drain
                G_ARMED=1; G_MISSES=0; EVIDENCE_SAVED=""
                [ -z "${G_ASKED}" ] || G_ARMED=""
                guard_look; G_XID=${Q_XID}
                n=$(halted_fws)
                unlock
                desktop "${VM} ${why} and was started again${n:+, but not running: ${n% }}. If it does so again soon, the network goes back to ${OLD}. (${REPORTS})"
                glog "${VM} runs again"
                return 0
            fi
        fi
        bad="and did not come back"
    fi
    glog "${VM} ${why} ${bad}: back to ${OLD}"
    # as when rollback is typed: nothing stops it half-way
    trap '' INT TERM HUP PIPE
    for n in 1 2 3; do
        rc=0; ( set +e; ROLLBACK_REASON=${why}; IN_GUARD=1; cmd_rollback ) || rc=$?
        [ "${rc}" != 0 ] || break
        glog "rollback ended (${rc}), attempt ${n} of 3"
        [ "${n}" = 3 ] || command -p sleep "${RETRY_S}"
    done
    # rollback turned the guard off, unless it failed
    IN_GUARD=1 guard_unhook || true
    if [ "${rc}" = 0 ]; then
        n=$(halted_fws)
        desktop "${VM} ${why} ${bad}: back on ${OLD}${n:+, but not running: ${n% }}. The guard is off. (${REPORTS})"
    else
        desktop "${VM} ${why} ${bad}, and the way back to ${OLD} FAILED: qubes may have no network. Run ${STATE}/lq-mirage-net.sh rollback"
    fi
    return 1
}

# One look at VM. Sets G_NEXT, the seconds until the next one; 1: it is over
guard_tick() {
    local mark
    G_NEXT=${GUARD_POLL_S}
    guard_quiet || { G_ARMED=""; G_MISSES=0; return 0; }
    guard_look
    case "${Q_STATE}" in
        Running)
            if [ -n "$(ask_status 2>/dev/null)" ]; then
                G_MISSES=0; G_XID=${Q_XID}
                if [ -z "${G_ARMED}${G_ASKED}" ] && [ "$(uptime_s)" -ge "${G_SINCE}" ]; then
                    G_ARMED=1; glog "${VM} answers: watching it"
                fi
                return 0
            fi
            [ -n "${G_ARMED}" ] || return 0
            G_MISSES=$((G_MISSES + 1)); G_NEXT=${GUARD_SOON_S}
            glog "${VM} runs, but did not answer NetStatus (${G_MISSES} of ${GUARD_MISSES})"
            [ "${G_MISSES}" -ge "${GUARD_MISSES}" ] || return 0
            guard_recover hung "${G_MISSES} questions without an answer"
            ;;
        Halted)
            G_MISSES=0
            [ -n "${G_ARMED}" ] || return 0
            guard_drain
            [ -n "${G_ARMED}" ] || return 0
            mark=$(guard_mark "${G_XID}")
            if [ -n "${mark}" ]; then guard_recover crashed "${mark}"; return; fi
            G_ARMED=""
            guard_quiet && guard_kept || return 0
            desktop "${VM} stopped, and not by a crash that I can see, so I left it alone. If that was not you: qvm-start ${VM}, or ${STATE}/lq-mirage-net.sh rollback"
            glog "${VM} stopped, with no mark of a crash: left alone (qvm-kill, say)"
            ;;
        # going down, or no answer (qubesd restarting), or paused
        *) G_MISSES=0; [ -z "${G_ARMED}" ] || G_NEXT=${GUARD_SOON_S} ;;
    esac
}

cmd_guard_run() {
    local ev r lpid
    sudo -n true 2>/dev/null || die "guard: sudo asks for a password here (no terminal): it could not start ${VM} again"
    exec 8< <(exec python3 -I -u -c "${GUARD_LISTEN}" "${VM}" 2>&1)
    lpid=$!
    # shellcheck disable=SC2064
    trap "kill ${lpid} 2>/dev/null || true" EXIT
    glog "guard of ${VM} (pid $$)"
    r=0; IFS= read -r -t 60 ev <&8 || r=$?
    [ "${r} ${ev}" = "0 connected" ] || die "guard: no events from qubesd: $(printable <<< "${ev}" | cut -c 1-300)"
    guard_event connected
    G_NEXT=1
    while :; do
        r=0; IFS= read -r -t "${G_NEXT}" ev <&8 || r=$?
        if [ "${r}" = 0 ]; then
            guard_event "${ev}"
            [ "${ev}" = stop ] || continue
        elif [ "${r}" -le 128 ]; then
            die "guard: the connection to qubesd ended"   # systemd starts it again
        fi
        guard_tick || return 0
    done
}

guard_on() {
    local copy=${STATE}/lq-mirage-net.sh want uid
    uid=$(id -u)
    [ "${uid}" != 0 ] || die "guard on: as your own user, not as root (it tells your desktop what it did)"
    ! [ -e "${TRIALF}" ] || die "a trial is under way, and its watcher looks after it: $0 keep first"
    [ ! -e "${STATE}/clients" ] || die "a switch did not finish (${STATE}/clients): $0 rollback first"
    guard_kept || die "${VM} does not stand in for ${OLD} for good (or qubesd does not say so): $0 keep, or switch, first"
    sudo -n true 2>/dev/null || die "sudo asks for a password: the guard, which has no terminal, could not start ${VM} again"
    python3 -I -c 'import qubesadmin.events' 2>/dev/null || die "python3's qubesadmin.events is missing: the guard could not tell a crash from a shutdown"
    if [ "$(realpath -m -- "${copy}")" != "${SELF}" ]; then
        run sudo install -m 0755 "${SELF}" "${copy}" || die "could not copy this script to ${copy}"
    fi
    want=$(printf '%s\n' \
        "# lq-mirage-net.sh (qubes-mirage-net, EXPERIMENTAL): ${VM} started again after a crash, ${OLD} if that does not help (guard off, rollback and uninstall remove this)" \
        "[Unit]" "Description=Recovery of ${VM} after a crash (lq-mirage-net)" \
        "After=qubesd.service qubes-core.service qubes-vm@${VM}.service" \
        "[Service]" "User=$(id -un)" "Restart=on-failure" "RestartSec=30" "TimeoutStopSec=120" \
        "Environment=\"DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${uid}/bus\" \"DISPLAY=${DISPLAY:-:0}\"" \
        "Environment=\"LQ_MIRAGE_NET_VM=${VM}\" \"LQ_NET_VM=${OLD}\" \"LQ_MIRAGE_NET_STATE=${STATE}\" \"LQ_MIRAGE_NET_SYSTEMD_DIR=${SYSTEMD_DIR}\"" \
        "Environment=\"LQ_MIRAGE_NET_SYSFS=${SYSFS}\" \"LQ_MIRAGE_NET_ASPM=${ASPM_MODE}\" \"LQ_MIRAGE_NET_RESTART_FW=${RESTART_FW}\" \"LQ_MIRAGE_NET_TOR=${TOR}\"" \
        "Environment=\"LQ_MIRAGE_NET_KERNEL=${KERNEL}\" \"LQ_MIRAGE_NET_KDIR=${KDIR}\" \"LQ_MIRAGE_NET_LOGDIR=${LOGDIR}\" \"LQ_MIRAGE_NET_POLICY_DIR=${POLICY_DIR}\"" \
        "Environment=\"LQ_MIRAGE_NET_HALT_TIME=${HALT_S}\" \"LQ_MIRAGE_NET_START_TIME=${START_S}\" \"LQ_MIRAGE_NET_WAIT=${WAIT}\" \"LQ_MIRAGE_NET_RETRY=${RETRY_S}\"" \
        "ExecStart=/bin/bash ${copy} guard-run" \
        "[Install]" "WantedBy=multi-user.target")
    { sudo mkdir -p "${SYSTEMD_DIR}" && printf '%s\n' "${want}" | sudo tee "${GUARD_UNIT}" > /dev/null; } \
        || { guard_unhook; die "could not write ${GUARD_UNIT}"; }
    sudo rm -f "${GUARD_LOG}"
    { sudo systemctl daemon-reload && sudo systemctl enable "${GUARD_UNIT_NAME}" && sudo systemctl restart "${GUARD_UNIT_NAME}"; } > /dev/null 2>&1 \
        || { guard_unhook; die "could not start ${GUARD_UNIT_NAME}: the guard is off"; }
    echo "guard on: if ${VM} crashes or hangs it is started again, and if that does not help the network goes back to ${OLD}"
    echo "off: $0 guard off (rollback does that too); what it does: journalctl -u ${GUARD_UNIT_NAME}"
}
# also from rollback and uninstall. The guard itself must not wait for its
# own end: it leaves once it is done
guard_unhook() {
    [ -e "${GUARD_UNIT}" ] || return 0
    if [ -n "${IN_GUARD}" ]; then sudo systemctl disable "${GUARD_UNIT_NAME}" > /dev/null 2>&1 || true
    else sudo systemctl disable --now "${GUARD_UNIT_NAME}" > /dev/null 2>&1 || true; fi
    sudo rm -f "${GUARD_UNIT}" "${GUARD_LOG}" "${GUARD_LOG}.new" || return 1
    sudo systemctl daemon-reload > /dev/null 2>&1 || true
}
guard_report() {
    if [ ! -e "${GUARD_UNIT}" ]; then echo "guard: off"; return 0; fi
    if systemctl is-active --quiet "${GUARD_UNIT_NAME}" 2>/dev/null; then echo "guard: on; it started ${VM} again $(guard_count 86400) times in 24 hours"
    else echo "guard: on, but NOT running: journalctl -u ${GUARD_UNIT_NAME} says why"; fi
}
cmd_guard() {
    case "${1:-status}" in
        on) lock; guard_on ;;
        off)
            [ -e "${GUARD_UNIT}" ] || { echo "guard: off already"; return 0; }
            lock; guard_unhook || die "could not remove ${GUARD_UNIT}"
            echo "guard off: ${VM} is left as it is" ;;
        status) guard_report ;;
        *) die "guard on|off|status" ;;
    esac
}

# For uninstall: every qube there is, in QUBES; none may be on VM, and VM may
# neither run nor start with dom0. A question without an answer (qubesd
# restarting) is no "no": it dies.
list_unused() {
    local q users auto
    all_netvms || die "$(no_list): nothing was removed; $0 uninstall again"
    # (is it another qube's kernel? "-": it has none, or qubesd did not say)
    for q in $(awk -F'|' -v n="${VM}" '$5 == "-" && $4 != "-" && $1 != n {print $1}' <<< "${QUBES}"); do
        fill_in "${q}" 5 kernel || die "qubesd does not say which kernel ${q} has: nothing was removed; $0 uninstall again"
    done
    users=$(clients_in "${QUBES}" "${VM}" | tr '\n' ' ')
    [ -z "${users}" ] || die "still on ${VM}: ${users}- $0 rollback first, or give them another netvm; nothing was removed"
    there || return 0
    auto=$(ask qvm-prefs -- "${VM}" autostart) || die "could not read whether ${VM} autostarts; nothing was removed; $0 uninstall again"
    look_up "${QUBES}" "${VM}"
    [ "${Q_STATE}" != unknown ] || die "qubesd does not say whether ${VM} runs: nothing was removed; $0 uninstall again"
    if [ "${auto}" = True ] || [ "${Q_STATE}" != Halted ]; then
        die "${VM} runs, or starts with dom0: $0 rollback first; nothing was removed"
    fi
}
there() { has_name "${VM}" <<< "${QUBES}"; }

# Removes what install, switch and the reports left in dom0. Not while VM
# is in use or would start with dom0: that needs a rollback first. Run
# again, it removes what an earlier one could not.
cmd_uninstall() {
    local yes="" ok="" users f
    case "${1:-}" in "") ;; --yes) yes=1 ;; *) die "uninstall [--yes]" ;; esac
    if [ -e "${TRIALF}" ] || [ -e "${STATE}/clients" ]; then
        die "a trial or a switch is not over: $0 rollback first; nothing was removed"
    fi
    list_unused
    echo "to remove: qube ${VM} (its kernelopts and NIC assignment too), ${KDIR}, ${POLICY}, ${STATE} (the saved reports too)"
    if [ -z "${yes}" ]; then
        read -r -p "Proceed? [y/N] " ok || true
        [ "${ok}" = y ] || [ "${ok}" = Y ] || die "nothing was removed"
    fi
    # all of it again: the question may have stood for long
    [ -n "${yes}" ] || list_unused
    if there; then   # (qubesd refuses to remove one that runs)
        run qvm-remove --quiet --force "${VM}" || die "${VM} could not be removed; the rest was left as it is"
    fi
    sudo rm -f -- "${POLICY}" "${POLICY}.new" "${SWITCHED}" "${SWITCHED}.new"
    aspm_boot_unhook
    suspend_unhook
    guard_unhook || true
    # another qube on this kernel would not start without it
    users=$(awk -F'|' -v n="${VM}" -v k="${KERNEL}" '$5 == k && $1 != n {print $1}' <<< "${QUBES}" | tr '\n' ' ')
    if [ -n "${users}" ]; then
        echo "${KDIR} stays: it is the kernel of ${users}" >&2
    elif [ -d "${KDIR}" ]; then
        for f in vmlinuz initramfs modules.img; do sudo rm -f -- "${KDIR}/${f}"; done
        sudo rmdir -- "${KDIR}" || echo "${KDIR} stays: it holds files install did not put there" >&2
    fi
    for f in old-stopping fw-down fw-restart suspended faults-at-start probe-creating watch.log watch.log.1 build-qube lq-mirage-net.sh; do
        sudo rm -f -- "${STATE}/${f}"
    done
    sudo rm -f -- "${STATE}"/reports-sent-*
    sudo rm -rf -- "${REPORTS}"
    sudo rmdir -- "${STATE}" || echo "${STATE} stays: it holds files this script did not put there" >&2
    echo "${VM} is uninstalled"
}

# "exit" on the line of "esac": bash has read it before the command runs,
# so a new copy of this file put in place meanwhile is never read
case "${1:-}" in
    check)    cmd_check ;;
    install)  shift; lock; cmd_install "$@" ;;
    switch)   shift; lock; cmd_switch "$@" ;;
    try)      shift; lock; cmd_try "$@" ;;
    keep)     lock; cmd_keep ;;
    extend)   shift; lock; cmd_extend "$@" ;;
    test)     lock; cmd_test ;;
    status)   cmd_status ;;
    guard)    shift; cmd_guard "$@" ;;
    guard-run) cmd_guard_run ;;          # lq-mirage-net-guard.service
    logs)     cmd_logs ;;
    aspm)     cmd_aspm ;;
    collect)  lock; collect manual || die "could not save in ${REPORTS}" ;;
    report)   shift; lock; cmd_report "$@" ;;
    # as when switch rolls back: no Ctrl-C, hangup or broken pipe stops it
    rollback) lock; trap '' INT TERM HUP PIPE; set +e; cmd_rollback ;;
    uninstall) shift; lock; cmd_uninstall "$@" ;;
    watch)    shift; cmd_watch "$@" ;;   # started by try
    sleep-pre)  cmd_sleep_pre ;;         # lq-mirage-net-suspend.service
    sleep-post) cmd_sleep_post ;;
    *) awk 'NR > 1 && /^set -euo pipefail/ {exit} NR > 1' "$0"; exit 2 ;;
esac; exit $?
