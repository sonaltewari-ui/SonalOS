#!/usr/bin/env bash
set -euo pipefail

WORKDIR="$(pwd)/work"
ROOTFS="$WORKDIR/rootfs"
ISO_DIR="$WORKDIR/iso"
OUT_ISO="$(pwd)/chrome-os-arm64.iso"

cleanup() {
  for m in dev/pts dev proc sys; do
    if mountpoint -q "$ROOTFS/$m" 2>/dev/null; then
      sudo umount -lf "$ROOTFS/$m" || true
    fi
  done
}
trap cleanup EXIT

sudo rm -rf "$WORKDIR" "$OUT_ISO"
mkdir -p "$ROOTFS" "$ISO_DIR/live" "$ISO_DIR/boot/grub"

# 1. Compile custom C init (natively on ARM64 runners, cross-compiled on x86_64)
if [ "$(uname -m)" = "aarch64" ]; then
  gcc -O2 -Wall -o "$WORKDIR/chrome-init" chrome_init.c
else
  aarch64-linux-gnu-gcc -O2 -Wall -o "$WORKDIR/chrome-init" chrome_init.c
fi

# 2. Bootstrap minimal Debian ARM64 root filesystem
sudo debootstrap --arch=arm64 --variant=minbase bookworm "$ROOTFS" http://deb.debian.org/debian/

# 3. Bind virtual filesystems so initramfs and apt post-install hooks work in chroot
sudo mount --bind /dev "$ROOTFS/dev"
sudo mount --bind /dev/pts "$ROOTFS/dev/pts"
sudo mount -t proc proc "$ROOTFS/proc"
sudo mount -t sysfs sys "$ROOTFS/sys"

# 4. Install kernel, Wayland compositor, GPU stack, and official Chrome ARM64
sudo chroot "$ROOTFS" /bin/bash -e << 'EOF'
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  linux-image-arm64 live-boot udev dbus dhcpcd-base \
  cage seatd libgl1-mesa-dri mesa-vulkan-drivers \
  ca-certificates wget fonts-liberation

useradd -m -u 1000 -G video,render,input,audio chrome

wget -qO /tmp/chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_arm64.deb
apt-get install -y --no-install-recommends /tmp/chrome.deb || apt-get install -f -y
rm -f /tmp/chrome.deb

# Strip caches, docs, and locales to keep ISO well under 600 MB
apt-get clean
rm -rf /var/lib/apt/lists/* /usr/share/doc/* /usr/share/man/* /usr/share/locale/*
EOF

# Unmount chroot virtual filesystems before packing SquashFS
cleanup

# 5. Install your custom C init binary
sudo cp "$WORKDIR/chrome-init" "$ROOTFS/sbin/chrome-init"
sudo chmod 755 "$ROOTFS/sbin/chrome-init"

# 6. Copy kernel and initrd to ISO staging directory
sudo cp "$ROOTFS"/boot/vmlinuz-* "$ISO_DIR/live/vmlinuz"
sudo cp "$ROOTFS"/boot/initrd.img-* "$ISO_DIR/live/initrd"

# 7. Compress RootFS with XZ
sudo mksquashfs "$ROOTFS" "$ISO_DIR/live/filesystem.squashfs" \
  -comp xz -b 1M -Xdict-size 100% -e boot

# 8. Create GRUB UEFI config
cat << 'EOF' > "$ISO_DIR/boot/grub/grub.cfg"
set timeout=2
set default=0

menuentry "Chrome ARM64 OS (Custom C Init)" {
    linux /live/vmlinuz boot=live quiet init=/sbin/chrome-init
    initrd /live/initrd
}
EOF

# 9. Assemble bootable ARM64 UEFI ISO
grub-mkrescue -d /usr/lib/grub/arm64-efi -o "$OUT_ISO" "$ISO_DIR"
ls -lh "$OUT_ISO"
