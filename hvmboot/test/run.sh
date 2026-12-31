#!/bin/bash
# QEMU checks for hvmboot (TCG; QEMU's -kernel/-initrd/-append path is the one
# Qubes' stubdomain uses). 1: probe payload; 2: negative control (IRQ0
# unmasked must kill the guest); 3: a real solo5-xen image, which cannot get
# past hypercall_init without Xen, but must have parsed our multiboot command
# line into solo5's cmdline buffer and be running in long mode.
set -uo pipefail
cd "$(dirname "$(realpath "$0")")/.." || exit 1
XEN=${1:-../unikernel/dist/qubes-net.xen}
. "$(dirname "$(realpath "$0")")/../../scripts/workdir.sh"  # W
fail=0
check() { if eval "$1"; then echo "PASS $2"; else echo "FAIL $2"; fail=1; fi; }
gcc -c -o "$W/probe.o" test/probe.S && ld -m elf_x86_64 -Ttext=0x200000 -o "$W/probe.elf" "$W/probe.o" || exit 1
q() {  # q LOG INITRD APPEND SECONDS
  rm -f "$W/$1"
  timeout "$4" qemu-system-x86_64 -M pc -m 128 -nodefaults -no-reboot -display none \
    -serial "file:$W/$1" -kernel vmlinuz -initrd "$2" -append "$3" \
    -monitor "unix:$W/mon.sock,server,nowait" &
  QPID=$!
}
q probe.log "$W/probe.elf" "hello world --flag=1" 40
wait $QPID
cat "$W/probe.log"
check "grep -q 'probe: multiboot magic ok' $W/probe.log" "multiboot magic in eax"
check "grep -q 'probe: cmdline=hello world --flag=1' $W/probe.log" "command line passed in multiboot_info"
check "grep -q 'probe: PIC masked' $W/probe.log" "both 8259 PICs masked"
check "grep -q 'probe: IOAPIC masked' $W/probe.log" "I/O APIC entries masked"
check "grep -q 'probe: survived sti' $W/probe.log" "no interrupt after sti with an empty IDT"
q control.log "$W/probe.elf" "unmask" 40
wait $QPID; crc=$?
# 124: timeout killed QEMU, which a slow host could do before the probe's
# loop ends; the control counts only if the guest's fault ended QEMU
check "[ $crc -ne 124 ] && grep -q 'IRQ0 unmasked' $W/control.log && ! grep -q survived $W/control.log" "negative control: unmasked IRQ0 does kill the guest (QEMU exited by itself: $crc)"
if [ -f "$XEN" ]; then
  CMD="--logs=*:debug --marker=hvmboot-test"
  q xen.log "$XEN" "$CMD" 30
  sleep 8
  REGS=$(echo "info registers" | socat - "unix:$W/mon.sock" 2>/dev/null | tr -d '\r')
  ADDR=$(nm "$XEN" | awk '$3 == "cmdline" {print $1}')
  rm -f "$W/cmdline.bin"
  (echo "pmemsave 0x$ADDR 64 \"$W/cmdline.bin\""; sleep 1) | socat - "unix:$W/mon.sock" >/dev/null 2>&1
  sleep 0.5
  MEM=$(tr -d '\0' < "$W/cmdline.bin" 2>/dev/null)
  WHERE=$(addr2line -f -e "$XEN" "0x$(echo "$REGS" | grep -o 'RIP=[0-9a-f]*' | cut -d= -f2)" 2>/dev/null | head -1)
  kill $QPID 2>/dev/null; wait $QPID 2>/dev/null
  cat "$W/xen.log"
  RIP=$(echo "$REGS" | grep -o 'RIP=[0-9a-f]*' | cut -d= -f2)
  ETEXT=$(nm "$XEN" | awk '$3 == "_etext" {print $1}')
  echo "RIP=$RIP (solo5 .text 0x100000..0x$ETEXT); $(echo "$REGS" | grep -o 'EFER=[0-9a-f]*')"
  echo "solo5 cmdline buffer @0x$ADDR: \"$MEM\"; CPU in $WHERE()"
  check "grep -q 'hvmboot: entering' $W/xen.log" "shim loaded the solo5-xen ELF and jumped to its PVH/multiboot entry"
  check "[ -n \"$RIP\" ] && [ \$((16#$RIP)) -ge \$((16#100000)) ] && [ \$((16#$RIP)) -lt \$((16#$ETEXT)) ]" "CPU is executing solo5 code"
  check "echo \"$REGS\" | grep -q 'EFER=0*d00\|EFER=0*500'" "long mode active (solo5 switched to 64-bit)"
  check "[ \"\$MEM\" = '$CMD' ]" "solo5 copied our command line (parse_multiboot ran)"
else
  echo "SKIP real image: $XEN not built"
fi
exit $fail
