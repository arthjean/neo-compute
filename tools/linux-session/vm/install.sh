#!/bin/bash
# The installation of the kde-vm bench's base image (US-129), run once by
# cloud-init in a builder VM of the pinned Fedora Cloud image, with no
# network, by `zig build vm-image -- kde`. The pinned Fedora KDE Plasma
# Live image comes as a disk: its system is copied onto the target disk,
# configured for the bench, and its kernel and a new initramfs written as
# a tar to the export disk, from which the runs boot it. Its last lines
# tell the launcher the outcome on the console.
set -euxo pipefail
iso=/dev/disk/by-id/virtio-nciso
target=/dev/disk/by-id/virtio-nctarget
export=/dev/disk/by-id/virtio-ncexport
files=/root/nc
mkdir -p /mnt/iso /mnt/live /mnt/rootfs /mnt/root /root/out
mount -o ro "$iso" /mnt/iso
mount -o ro,loop /mnt/iso/LiveOS/squashfs.img /mnt/live
src=/mnt/live
# The Live system is an EROFS image (Fedora 45) or a squashfs; older
# composes nest an ext4 image in the squashfs.
if [ -f /mnt/live/LiveOS/rootfs.img ]; then
  mount -o ro,loop /mnt/live/LiveOS/rootfs.img /mnt/rootfs
  src=/mnt/rootfs
fi
# What the bench runs in the session, which the Live image must carry:
# no package comes from the network.
missing=$(rpm --root "$src" -q kwin plasma-workspace plasma-login-manager kscreenlocker polkit-kde kglobalacceld xdg-desktop-portal-kde pipewire wireplumber at-spi2-core python3-gobject gtk4 mesa-dri-drivers libxkbcommon dracut policycoreutils | grep 'is not installed' || true)
if [ -n "$missing" ]; then
  echo "NC-MISSING $(echo "$missing" | awk '{print $2}' | tr '\n' ' ')" > /dev/console
  exit 1
fi
mkfs.btrfs -q -f -L ncroot "$target"
mount -o compress=zstd:1 "$target" /mnt/root
cp -a "$src"/. /mnt/root/
# Slaves, so that unmounting them leaves the builder's own mounts alone.
for d in proc sys dev; do mount --rbind /$d /mnt/root/$d; mount --make-rslave /mnt/root/$d; done
mount -t tmpfs tmpfs /mnt/root/run
mount -t tmpfs tmpfs /mnt/root/tmp
in_root() { chroot /mnt/root /usr/bin/env -i PATH=/usr/sbin:/usr/bin HOME=/root "$@"; }

# A machine, not a live session.
printf 'LABEL=ncroot / btrfs defaults,compress=zstd:1 0 0\n' > /mnt/root/etc/fstab
echo nc-kde-vm > /mnt/root/etc/hostname
: > /mnt/root/etc/machine-id
for u in livesys.service livesys-late.service; do in_root systemctl disable "$u" 2>/dev/null || true; done
# No window of its own at login: the welcome center and the update
# notifier would take the foreground from the controls.
for p in plasma-welcome plasma-discover-notifier; do
  if in_root rpm -q "$p" >/dev/null; then in_root rpm -e --nodeps "$p"; fi
done
rm -f /mnt/root/etc/xdg/autostart/liveinst-setup.desktop
in_root useradd -m -u 1000 -s /bin/bash nc
in_root passwd -l nc

# The bench's boot service, agent unit and udev rule.
install -m 0755 "$files/nc-boot.sh" /mnt/root/usr/local/sbin/nc-boot
install -m 0644 "$files/nc-boot.service" /mnt/root/etc/systemd/system/nc-boot.service
install -m 0644 "$files/nc-agent.service" /mnt/root/etc/systemd/user/nc-agent.service
install -m 0644 "$files/70-neo-compute-pointers.rules" /mnt/root/etc/udev/rules.d/70-neo-compute-pointers.rules
in_root systemctl set-default graphical.target
in_root systemctl enable plasmalogin.service nc-boot.service
in_root systemctl --global enable nc-agent.service
# No network in the runs: nothing waits for it.
in_root systemctl disable NetworkManager-wait-online.service 2>/dev/null || true

# Plasma logs nc in at once and never locks or dims by itself.
# Plasma Login Manager (Fedora 45's display manager) reads /etc/plasmalogin.conf.
printf '[Autologin]\nUser=nc\nSession=plasma\nRelogin=false\n' > /mnt/root/etc/plasmalogin.conf
install -d -m 0755 /mnt/root/home/nc/.config
printf '[Daemon]\nAutolock=false\nLockOnResume=false\nTimeout=0\n' > /mnt/root/home/nc/.config/kscreenlockerrc
printf '[Wallet]\nEnabled=false\nFirst Use=false\n' > /mnt/root/home/nc/.config/kwalletrc
printf '[AC][Display]\nDimDisplayWhenIdle=false\nTurnOffDisplayWhenIdle=false\n[AC][SuspendAndShutdown]\nAutoSuspendAction=0\n' > /mnt/root/home/nc/.config/powerdevilrc
in_root chown -R nc:nc /home/nc/.config

# The kernel of the image and an initramfs for a disk, not a live image.
kver=$(ls /mnt/root/usr/lib/modules | sort -V | tail -1)
in_root dracut --no-hostonly --force --add-drivers "virtio_blk virtio_pci btrfs" "/tmp/initramfs.img" "$kver"
cp "/mnt/root/usr/lib/modules/$kver/vmlinuz" /root/out/vmlinuz
cp /mnt/root/tmp/initramfs.img /root/out/initramfs.img
version=$(in_root rpm -q --qf '%{VERSION}' kwin)

# SELinux labels, offline, checked against the image's own policy: the
# builder's kernel policy lacks some of its types, so the throwaway
# builder goes permissive to write them (root keeps mac_admin).
setenforce 0 || true
policy=$(ls /mnt/root/etc/selinux/targeted/policy/policy.* | sort -V | tail -1)
in_root setfiles -F -c "${policy#/mnt/root}" -e /proc -e /sys -e /dev -e /run -e /tmp /etc/selinux/targeted/contexts/files/file_contexts /
sync
umount -R /mnt/root
umount -R /mnt/live /mnt/iso 2>/dev/null || true
tar -C /root/out -cf "$export" vmlinuz initramfs.img
sync
echo "NC-KWIN-VERSION $version" > /dev/console
echo "NC-KERNEL $kver" > /dev/console
echo "NC-PROVISION-DONE" > /dev/console
