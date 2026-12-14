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
#   lq-mirage-net.sh rollback                   # clients back to core-net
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
# 90). If that does not happen, or any step after the first client is
# disconnected fails or is interrupted (Ctrl-C, a closed terminal), it rolls
# back to core-net; that rollback ignores Ctrl-C and a closed terminal
# (Ctrl-\ still stops it). rollback moves back the qubes that use
# core-net-u, and those an unfinished switch had moved; it leaves alone a
# qube whose netvm was set to something else since.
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
# core-net-u is an HVM (PCI passthrough needs one): its stubdomain's QEMU
# boots hvmboot's vmlinuz with the unikernel as the initramfs, both read
# from the kernel's modules.img. Memory: 64 MB guest + the 128 MB stubdomain
# (libxl default), no VGA. Suspend (S3) is untested: the unikernel has no
# suspend support.
#
# EXPERIMENTAL. Written in an AppVM; NOT YET RUN on a real dom0.
set -euo pipefail

KERNEL=${LQ_MIRAGE_NET_KERNEL:-mirage-net}
KDIR=${LQ_MIRAGE_NET_KDIR:-/var/lib/qubes/vm-kernels/${KERNEL}}
VM=${LQ_MIRAGE_NET_VM:-core-net-u}
OLD=${LQ_NET_VM:-core-net}
MEM=${LQ_MIRAGE_NET_MEM:-64}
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
SUPPORTED_IDS="8086:15f2 8086:15f3 8086:3100 8086:15f8 8086:15f7 8086:3101 8086:5502 8086:3102 8086:5503 8086:0d9f 8086:125b 8086:125c 8086:125d 8086:125e 8086:125f 8086:15fd"

die() { echo "lq-mirage-net: $*" >&2; exit 1; }
# A failed write (a closed terminal) must not stop a rollback: || true
run() { echo "+ $*" || true; "$@"; }
# Text that came from a qube, without terminal control sequences.
printable() { tr -cd '[:print:]\n'; }
# LC_ALL=C: in another locale [A-Za-z] can match letters such as é
is_qube_name() { local LC_ALL=C; [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_.-]{0,30}$ ]]; }
for q in "${VM}" "${OLD}" "${TOR}"; do is_qube_name "${q}" || die "${q}: not a qube name"; done
# as the unikernel takes --net-name
is_net_name() { local LC_ALL=C; [[ "$1" =~ ^[A-Za-z0-9_.-]{1,31}$ ]]; }
# it may come from core-tor (see the top): shown flattened and cut short
[ -z "${NAME}" ] || is_net_name "${NAME}" \
    || die "LQ_MIRAGE_NET_NAME $(printf '%s' "${NAME:0:64}" | LC_ALL=C tr -cd '[:print:]'): 1 to 31 of A-Z a-z 0-9 _ - ."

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

clients_of() {
    qvm-ls --raw-data --fields NAME,NETVM | awk -F'|' -v n="$1" '$2 == n {print $1}'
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
    local out; out=$(qvm-pci list 2>/dev/null) || return 1
    echo "${out}" | awk '$1 ~ /^dom0:/ {print $1}' | sort -u
}

# DEV as this dom0's qvm-pci names it (the device with the same SBDF)
qvm_id_of() {
    local s id ids; s=$(sbdf_of "$1"); [ -n "${s}" ] || return 0
    ids=$(qvm_ids) || return 0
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

cmd_check() {
    echo "== Qubes"; cat /etc/qubes-release 2>/dev/null || true
    echo "== IOMMU (xl info virt_caps)"; xl info 2>/dev/null | grep -E 'virt_caps|xen_version' || true
    echo "== Ethernet controllers"; lspci -nn | grep -i ethernet || true
    echo "== qvm-pci"; qvm-pci list --with-sbdf 2>/dev/null || qvm-pci list || echo "(qvm-pci list failed)"
    local nics d; nics=$(find_nic) || nics="(qvm-pci list failed)"
    echo "== candidate NIC(s): ${nics:-none}"
    for d in ${nics}; do check_dev "${d}" || true; done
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
    qvm-check --quiet "${VM}" 2>/dev/null || return 0
    if [ "$(qvm-prefs "${VM}" autostart 2>/dev/null)" = True ] \
        || { qvm-check --quiet --running "${VM}" 2>/dev/null && ! qvm-check --quiet --running "${OLD}" 2>/dev/null; }; then
        echo "warning: ${VM} stands in for ${OLD}, but ${SWITCHED} is missing:" \
             "${TOR}'s liteqube.WifiRequestAP at its boot would try to start ${OLD}." \
             "rollback, then switch, writes it; its one rule: $(switched_rule | tr -s ' ')" >&2
    fi
}

cmd_install() {
    local src_vm=${1:?build qube} src_dir=${2:-/home/user/devel/qubes-mirage-net/hvmboot/kernel}
    local tmp f want got; tmp=$(mktemp -d)
    # /tmp is dom0 memory: the copies go however install ends, and a qube
    # cannot send more than MAXFILE bytes a file.
    trap "rm -rf '${tmp}'" EXIT
    for f in vmlinuz initramfs modules.img SHA256SUMS; do
        qvm-run --pass-io --no-gui "${src_vm}" "cat '${src_dir}/${f}'" < /dev/null | head -c "${MAXFILE}" > "${tmp}/${f}" \
            || die "${f}: could not copy it from ${src_vm} (missing, or over ${MAXFILE} bytes?)"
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
    run sudo mkdir -p "${KDIR}"
    run sudo install -m 0644 "${tmp}/vmlinuz" "${tmp}/initramfs" "${tmp}/modules.img" "${KDIR}/"
    rm -rf "${tmp}"; trap - EXIT

    if ! qvm-check --quiet "${VM}" 2>/dev/null; then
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
        # stubdomain boots no kernel without them)
        local cur; cur=$(qvm-prefs "${VM}" kernelopts 2>/dev/null || true)
        [ -n "${LQ_MIRAGE_NET_KERNELOPTS:+set}" ] || [ -z "${cur}" ] || KOPTS=${cur}
        [ -z "${NAME}" ] || KOPTS=$(with_net_name "${KOPTS}" "${NAME}")
        run qvm-prefs --quiet --set "${VM}" kernel "${KERNEL}"
        # "--": qvm-prefs takes a value that starts with "--" and has no
        # space for an option of its own, and refuses it
        run qvm-prefs --quiet --set -- "${VM}" kernelopts "${KOPTS}"
        run qvm-prefs --quiet --set "${VM}" memory "${MEM}"
        run qvm-prefs --quiet --set "${VM}" maxmem 0
        run qvm-prefs --quiet --set "${VM}" vcpus 1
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
        if qvm-check --quiet "${TOR}" 2>/dev/null; then
            echo "liteqube.TorSetAP  *  ${VM}  ${TOR}  allow autostart=no"
        fi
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
    echo "installed ${KDIR}; qube ${VM} (HVM, ${MEM} MB, kernelopts '${KOPTS}')"
    has_net_name "${KOPTS}" \
        || echo "no --net-name: ${VM} sends ${TOR} no liteqube.TorSetAP, and Tor keeps its state as it is" \
                "(LQ_MIRAGE_NET_NAME=the name in ${TOR}'s /rw/config/tor/ap sends it)"
    echo "next: $0 switch"
}

# Until VM reports a link and an address (liteqube.NetStatus), at most WAIT
# seconds; 1 at once if it reports a failure or stops running.
wait_healthy() {
    local deadline=$((SECONDS + WAIT)) s=""
    while [ "${SECONDS}" -lt "${deadline}" ]; do
        # --no-autostart: a qube that stopped must not come back up unnoticed
        # < /dev/null: under timeout, a read from the terminal would stop
        # the call (SIGTTIN), and a key pressed now would stall every poll
        s=$(timeout 10 qvm-run --no-autostart --pass-io --no-gui --service "${VM}" liteqube.NetStatus 2>/dev/null < /dev/null \
            | printable || true)
        case "${s}" in
            FAILED:*) echo "${VM}: ${s}" >&2; return 1 ;;
            *link=down*|*"uplink=[none]"*) ;;
            link=*) echo "${VM}: ${s}"; return 0 ;;
        esac
        qvm-check --quiet --running "${VM}" 2>/dev/null || { echo "${VM} is not running" >&2; return 1; }
        sleep 3
    done
    echo "${VM}: no link and address after ${WAIT}s; last status: ${s:-none}" >&2
    return 1
}

# The steps that leave qubes without a network if they stop halfway. Every
# failure returns 1 (set -e does not apply in a function called from "if")
# and the caller rolls back.
switch_over() {
    local clients=$1 c
    for c in ${clients}; do run qvm-prefs --quiet --set "${c}" netvm '' || return 1; done
    run qvm-shutdown --wait "${OLD}" || return 1
    run qvm-start "${VM}" || return 1
    wait_healthy || return 1
    for c in ${clients}; do run qvm-prefs --quiet --set "${c}" netvm "${VM}" || return 1; done
}

cmd_switch() {
    qvm-check --quiet "${VM}" 2>/dev/null || die "${VM} does not exist; run install first"
    if qvm-check --quiet --running "${VM}" 2>/dev/null; then
        die "${VM} is running already (switched before?); $0 rollback goes back to ${OLD}"
    fi
    local dev=${1:-} clients mine ok qid
    mine=$(clients_of "${VM}")
    [ -z "${mine}" ] || die "these qubes use ${VM} already: $(echo ${mine}); $0 rollback first"
    [ ! -e "${STATE}/clients" ] \
        || die "an earlier switch did not finish (${STATE}/clients lists the qubes it moved): $0 rollback first"
    if [ -z "${dev}" ]; then
        dev=$(find_nic) || die "qvm-pci list failed"
        [ "$(echo "${dev}" | wc -w)" = 1 ] || die "found NIC(s) '$(echo ${dev})': name one: $0 switch DEV (as qvm-pci list names it)"
    fi
    check_dev "${dev}" || die "not switching"
    qid=$(qvm_id_of "${dev}")
    [ -n "${qid}" ] || die "${dev}: qvm-pci lists no such device; name it as qvm-pci list does"
    [ "${qid}" = "${dev}" ] || { echo "${dev} is ${qid} for this dom0's qvm-pci"; dev=${qid}; }
    local how=""
    [ "${NO_STRICT_RESET}" = "True" ] && how=", no-strict-reset as liteqube sets for ${OLD} (LQ_NET_NO_STRICT_RESET=False: require a reset)"
    clients=$(clients_of "${OLD}")
    [ -n "${clients}" ] || die "no qube uses ${OLD} as its netvm: nothing to switch"
    cat <<EOT
About to:
  - assign ${dev} to ${VM} as well${how}; ${OLD} keeps its assignment, for rollback
  - disconnect ${OLD}'s clients: $(echo ${clients})
  - shut down ${OLD} (any other device it holds, such as WiFi, goes with it)
  - start ${VM} and wait up to ${WAIT}s for a link and an address
  - connect those clients to it; autostart: ${VM} on, ${OLD} off
  - if anything fails after the first disconnect: back to ${OLD}
EOT
    read -r -p "Proceed? [y/N] " ok
    [ "${ok}" = y ] || [ "${ok}" = Y ] || die "nothing done"
    if assigned_to "${VM}" "${dev}"; then
        echo "${dev} is assigned to ${VM} already"
    else
        pci_assign "${VM}" "${dev}"
    fi
    # for rollback, before the first client is disconnected; removed once
    # the switch is done, or rolled back
    sudo mkdir -p "${STATE}"
    echo "${clients}" | sudo tee "${STATE}/clients" > /dev/null
    # interrupted (Ctrl-C while waiting, a closed terminal, or the pipe to a
    # "| tee" that died with it): back to OLD, as on a failure
    trap 'rollback_after "interrupted"' INT TERM HUP PIPE
    switch_over "${clients}" || rollback_after "switch failed (see: $0 logs)"
    # cleared before set: stopped in between, neither autostarts, never both
    run qvm-prefs --quiet --set "${OLD}" autostart False || rollback_after "autostart of ${OLD} not cleared"
    run qvm-prefs --quiet --set "${VM}" autostart True || rollback_after "autostart of ${VM} not set"
    # switched_rule. Written while an interruption still rolls back, which
    # removes it.
    write_switched || echo "${SWITCHED} not written: ${TOR} would start ${OLD} at its boot" >&2
    # done: no list left (a Ctrl-C until the trap goes still rolls back)
    sudo rm -f "${STATE}/clients"
    trap - INT TERM HUP PIPE
    echo "done: $(echo ${clients}) use ${VM}"
}

# From switch: back to OLD, whatever comes. A second Ctrl-C, or a terminal
# that is gone (writes fail), must not stop the rollback half-way.
rollback_after() {
    trap '' INT TERM HUP PIPE
    set +e
    echo "$1: rolling back to ${OLD}" >&2
    cmd_rollback
    exit 1
}

cmd_status() {
    warn_switched
    if ! qvm-check --quiet --running "${VM}" 2>/dev/null; then echo "${VM} is not running"; return 0; fi
    qvm-run --no-autostart --pass-io --no-gui --service "${VM}" liteqube.NetStatus < /dev/null | printable; echo
}

cmd_logs() {
    echo "== xl dmesg (boot shim and hvmloader write to port 0xe9)"
    sudo xl dmesg | grep -a -E 'hvmboot|d[0-9]+\) (HVM|Loading|Booting|Invoking)' | tail -n 20 | printable || true
    echo "== /var/log/xen/console/guest-${VM}.log (the unikernel)"
    sudo tail -n 60 "/var/log/xen/console/guest-${VM}.log" | printable || true
    echo "== /var/log/xen/console/guest-${VM}-dm.log (stubdomain: QEMU, PCI passthrough)"
    sudo tail -n 40 "/var/log/xen/console/guest-${VM}-dm.log" | printable || true
}

cmd_rollback() {
    local clients c n failed="" auto_failed=""
    # first: from now on TOR's liteqube.WifiRequestAP goes to OLD again
    [ ! -e "${SWITCHED}" ] || run sudo rm -f "${SWITCHED}" || echo "could not remove ${SWITCHED}" >&2
    # any qube using VM now, and those an unfinished switch or rollback
    # moved (it left their list) unless their netvm was set to something
    # else since
    clients=$(clients_of "${VM}" || true)
    for c in $(cat "${STATE}/clients" 2>/dev/null || true); do
        n=$(qvm-prefs -- "${c}" netvm 2>/dev/null) || continue
        case "${n}" in
            ""|"${VM}") clients="${clients} ${c}" ;;
            "${OLD}") ;;
            *) echo "${c}: netvm ${n} now, left as it is" ;;
        esac
    done
    clients=$(printf '%s\n' ${clients} | sort -u)
    # the list again, before any disconnect: a rollback that stops half-way
    # can be run again without forgetting anyone
    if [ -n "${clients}" ]; then
        sudo mkdir -p "${STATE}"
        echo ${clients} | sudo tee "${STATE}/clients" > /dev/null
    fi
    for c in ${clients}; do run qvm-prefs --quiet --set "${c}" netvm '' || true; done
    run qvm-shutdown --wait --force "${VM}" || true
    run qvm-start --skip-if-running "${OLD}" \
        || die "${OLD} did not start; $(echo ${clients}) have no netvm. Fix ${OLD}, then run $0 rollback again"
    for c in ${clients}; do
        run qvm-prefs --quiet --set "${c}" netvm "${OLD}" || { echo "could not reconnect ${c} to ${OLD}" >&2; failed=1; }
    done
    run qvm-prefs --quiet --set "${VM}" autostart False || true
    run qvm-prefs --quiet --set "${OLD}" autostart True || auto_failed=1
    if [ -n "${failed}" ]; then
        echo "some qubes are not back on ${OLD}; fix that, then run $0 rollback again" >&2
        return 1
    fi
    if [ -n "${auto_failed}" ]; then
        echo "${OLD} would not autostart: run $0 rollback again, or qvm-prefs ${OLD} autostart True" >&2
        return 1
    fi
    sudo rm -f "${STATE}/clients"
    echo "back on ${OLD}; ${VM} keeps its NIC assignment (it can only start while ${OLD} is down)"
}

case "${1:-}" in
    check)    cmd_check ;;
    install)  shift; cmd_install "$@" ;;
    switch)   shift; cmd_switch "$@" ;;
    status)   cmd_status ;;
    logs)     cmd_logs ;;
    rollback) cmd_rollback ;;
    *) awk 'NR > 1 && /^set -euo pipefail/ {exit} NR > 1' "$0"; exit 2 ;;
esac
