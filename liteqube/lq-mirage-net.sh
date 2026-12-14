#!/bin/bash
# lq-mirage-net -- run in dom0. Swap liteqube's core-net (the netvm holding
# the physical NIC) for the qubes-mirage-net unikernel, for a wired Intel
# I225/I226 NIC, without touching core-net itself.
#
#   lq-mirage-net.sh check                      # read-only: Qubes, NIC, IOMMU, who uses core-net
#   lq-mirage-net.sh install BUILD_QUBE [DIR]   # kernel dir -> /var/lib/qubes/vm-kernels; create core-net-u
#   lq-mirage-net.sh switch [PCI_DEV]           # NIC + core-net's clients -> core-net-u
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
# LQ_MIRAGE_NET_KERNELOPTS sets kernelopts (default --logs=*:info).
#
# switch connects the clients only once core-net-u reports a link and an
# address (liteqube.NetStatus, up to LQ_MIRAGE_NET_WAIT seconds, default
# 90). If that does not happen, or any step after the first client is
# disconnected fails, it rolls back to core-net.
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
SUPPORTED_IDS="8086:15f2 8086:15f3 8086:3100 8086:15f8 8086:15f7 8086:3101 8086:5502 8086:3102 8086:5503 8086:0d9f 8086:125b 8086:125c 8086:125d 8086:125e 8086:125f 8086:15fd"

die() { echo "lq-mirage-net: $*" >&2; exit 1; }
run() { echo "+ $*"; "$@"; }
# Text that came from a qube, without terminal control sequences.
printable() { tr -cd '[:print:]\n'; }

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

# dom0:57_00.0 (R4.3 may append a device id) -> 57_00.0, and -> 57:00.0
bdf_token() { echo "$1" | grep -oE '[0-9a-fA-F]{2}_[0-9a-fA-F]{2}\.[0-7]' | head -n 1; }
bdf_of() { bdf_token "$1" | tr _ :; }

find_nic() {
    qvm-pci list 2>/dev/null | awk '/Ethernet controller/ && /Intel/ && /I22[0-9]/ {print $1}' | sort -u
}

pci_id_of() {
    local b; b=$(bdf_of "$1")
    [ -n "${b}" ] && lspci -n -s "${b}" | awk '{print $3}'
}

# Is DEV an I225/I226 the driver knows? Says why not and returns 1.
check_dev() {
    local dev=$1 id
    id=$(pci_id_of "${dev}" || true)
    if [ -z "${id}" ]; then
        echo "${dev}: lspci knows no such device" >&2
        return 1
    fi
    case " ${SUPPORTED_IDS} " in
        *" ${id} "*) echo "${dev}: ${id}, supported by the igc driver" ;;
        *) echo "${dev} is ${id}, not an I225/I226 the igc driver knows" >&2; return 1 ;;
    esac
}

# Is DEV assigned (or attached) to VM already? A wrong "no" makes the
# assignment fail before anything changed; a wrong "yes" makes VM start
# without the NIC, which wait_healthy catches.
assigned_to() {
    local tok; tok=$(bdf_token "$2")
    [ -n "${tok}" ] || return 1
    qvm-pci list "$1" 2>/dev/null | grep -qF "${tok}" && return 0
    qvm-pci list 2>/dev/null | grep -F "${tok}" | grep -qw -- "$1"
}

cmd_check() {
    echo "== Qubes"; cat /etc/qubes-release 2>/dev/null || true
    echo "== IOMMU (xl info virt_caps)"; xl info 2>/dev/null | grep -E 'virt_caps|xen_version' || true
    echo "== Ethernet controllers"; lspci -nn | grep -i ethernet || true
    echo "== qvm-pci"; qvm-pci list 2>/dev/null || qvm-pci
    local nics d; nics=$(find_nic)
    echo "== candidate NIC(s): ${nics:-none}"
    for d in ${nics}; do check_dev "${d}" || true; done
    echo "== qubes using ${OLD} as netvm: $(clients_of "${OLD}" | tr '\n' ' ')"
    echo "== ${OLD}: $(qvm-prefs "${OLD}" virt_mode 2>/dev/null) memory=$(qvm-prefs "${OLD}" memory 2>/dev/null)"
    echo "== clockvm=$(qubes-prefs clockvm) updatevm=$(qubes-prefs updatevm) default_netvm=$(qubes-prefs default_netvm)"
    if qvm-check --quiet "${VM}" 2>/dev/null; then
        echo "== ${VM}: $(qvm-prefs "${VM}" virt_mode) kernel=$(qvm-prefs "${VM}" kernel) kernelopts=$(qvm-prefs "${VM}" kernelopts)"
        echo "== qubes using ${VM} as netvm: $(clients_of "${VM}" | tr '\n' ' ')"
    fi
}

cmd_install() {
    local src_vm=${1:?build qube} src_dir=${2:-/home/user/devel/qubes-mirage-net/hvmboot/kernel}
    local tmp f want got; tmp=$(mktemp -d)
    # /tmp is dom0 memory: the copies go however install ends, and a qube
    # cannot send more than MAXFILE bytes a file.
    trap "rm -rf '${tmp}'" EXIT
    for f in vmlinuz initramfs modules.img SHA256SUMS; do
        qvm-run --pass-io --no-gui "${src_vm}" "cat '${src_dir}/${f}'" | head -c "${MAXFILE}" > "${tmp}/${f}" \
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
        [ -n "${LQ_MIRAGE_NET_KERNELOPTS+set}" ] || [ -z "${cur}" ] || KOPTS=${cur}
        run qvm-prefs --quiet --set "${VM}" kernel "${KERNEL}"
        run qvm-prefs --quiet --set "${VM}" kernelopts "${KOPTS}"
        run qvm-prefs --quiet --set "${VM}" memory "${MEM}"
        run qvm-prefs --quiet --set "${VM}" maxmem 0
        run qvm-prefs --quiet --set "${VM}" vcpus 1
    fi
    run qvm-features "${VM}" no-default-kernelopts 1
    run qvm-features "${VM}" video-model none
    run qvm-features "${VM}" qubes-firewall 1
    run qvm-features "${VM}" servicevm 1
    run qvm-features "${VM}" skip-update 1
    echo "installed ${KDIR}; qube ${VM} (HVM, ${MEM} MB, kernelopts '${KOPTS}')"
    echo "next: $0 switch"
}

# Until VM reports a link and an address (liteqube.NetStatus), at most WAIT
# seconds; 1 at once if it reports a failure or stops running.
wait_healthy() {
    local deadline=$((SECONDS + WAIT)) s=""
    while [ "${SECONDS}" -lt "${deadline}" ]; do
        # --no-autostart: a qube that stopped must not come back up unnoticed
        s=$(timeout 10 qvm-run --no-autostart --pass-io --no-gui --service "${VM}" liteqube.NetStatus 2>/dev/null \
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
    local dev=${1:-} clients mine ok
    mine=$(clients_of "${VM}")
    [ -z "${mine}" ] || die "these qubes use ${VM} already: $(echo ${mine}); $0 rollback first"
    if [ -z "${dev}" ]; then
        dev=$(find_nic)
        [ "$(echo "${dev}" | wc -w)" = 1 ] || die "found NIC(s) '${dev}': name one: $0 switch dom0:BB_DD.F"
    fi
    check_dev "${dev}" || die "not switching"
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
    # for rollback, before the first client is disconnected
    sudo mkdir -p "${STATE}"
    echo "${clients}" | sudo tee "${STATE}/clients" > /dev/null
    echo "${dev}" | sudo tee "${STATE}/device" > /dev/null
    # interrupted (Ctrl-C while waiting, say): back to OLD, as on a failure
    trap 'trap - INT TERM HUP; echo "interrupted: rolling back to ${OLD}" >&2; cmd_rollback; exit 1' INT TERM HUP
    if ! switch_over "${clients}"; then
        trap - INT TERM HUP
        echo "switch failed (see: $0 logs); rolling back to ${OLD}" >&2
        cmd_rollback
        exit 1
    fi
    trap - INT TERM HUP
    run qvm-prefs --quiet --set "${VM}" autostart True
    run qvm-prefs --quiet --set "${OLD}" autostart False
    echo "done: $(echo ${clients}) use ${VM}"
}

cmd_status() {
    if ! qvm-check --quiet --running "${VM}" 2>/dev/null; then echo "${VM} is not running"; return 0; fi
    qvm-run --no-autostart --pass-io --no-gui --service "${VM}" liteqube.NetStatus | printable; echo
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
    local clients c
    # those switch moved, and any qube using VM now
    clients=$({ cat "${STATE}/clients" 2>/dev/null || true; clients_of "${VM}" || true; } | sort -u)
    for c in ${clients}; do run qvm-prefs --quiet --set "${c}" netvm '' || true; done
    run qvm-shutdown --wait --force "${VM}" || true
    run qvm-start --skip-if-running "${OLD}" \
        || die "${OLD} did not start; $(echo ${clients}) have no netvm. Fix ${OLD}, then run $0 rollback again"
    for c in ${clients}; do
        run qvm-prefs --quiet --set "${c}" netvm "${OLD}" || echo "could not reconnect ${c} to ${OLD}" >&2
    done
    run qvm-prefs --quiet --set "${OLD}" autostart True
    run qvm-prefs --quiet --set "${VM}" autostart False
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
