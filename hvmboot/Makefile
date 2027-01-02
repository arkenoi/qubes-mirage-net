# hvmboot: Linux-boot-protocol image that starts a solo5-xen unikernel (given
# as the initrd) in an HVM qube, plus the Qubes kernel directory around it.
#   make                     -> vmlinuz
#   make kernel-dir IMG=x.xen -> kernel/{vmlinuz,initramfs,modules.img}
CC ?= gcc
CFLAGS = -m32 -march=i686 -O2 -ffreestanding -fno-pic -fno-stack-protector \
         -fno-asynchronous-unwind-tables -mno-sse -mno-mmx -mno-80387 -Wall -Wextra -Werror

.DELETE_ON_ERROR:

all: vmlinuz

setup.o: setup.S
	$(CC) -m32 -c -o $@ $<
setup.bin: setup.o
	ld -m elf_i386 -Ttext=0 -e 0 -o setup.elf $<
	objcopy -O binary -j .text setup.elf $@
	test $$(stat -c %s $@) -eq 1024

entry.o: entry.S
	$(CC) -m32 -c -o $@ $<
shim.o: shim.c
	$(CC) $(CFLAGS) -c -o $@ $<
shim.elf: entry.o shim.o shim.ld
	ld -m elf_i386 -T shim.ld -nostdlib -o $@ entry.o shim.o
shim.bin: shim.elf
	objcopy -O binary $< $@

vmlinuz: setup.bin shim.bin
	cat setup.bin shim.bin > $@

# Qubes kernel directory. The stubdomain of an HVM qube only sees the kernel
# directory's modules.img (as xvdd), and boots /vmlinuz with /initramfs from
# that ext4 image; dom0 itself checks vmlinuz in the directory.
IMG ?= ../unikernel/dist/qubes-net.xen
MKFS_EXT4 ?= /usr/sbin/mkfs.ext4
kernel-dir: vmlinuz
	../scripts/loader-clears-bss.sh $(IMG)
	../scripts/solo5-fninit.sh $(IMG)
	rm -rf kernel kernel.stage && mkdir -p kernel kernel.stage
	cp vmlinuz kernel.stage/vmlinuz
	cp $(IMG) kernel.stage/initramfs
	cp vmlinuz kernel/vmlinuz
	cp $(IMG) kernel/initramfs
	truncate -s 32M kernel/modules.img
	$(MKFS_EXT4) -q -F -L hvmboot -d kernel.stage kernel/modules.img
	rm -rf kernel.stage
	cd kernel && sha256sum vmlinuz initramfs modules.img > SHA256SUMS
	./check-kernel-dir.sh kernel $(IMG)

clean:
	rm -rf *.o *.bin *.elf vmlinuz kernel kernel.stage

.PHONY: all kernel-dir clean
