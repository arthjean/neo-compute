#!/bin/bash
# At each boot of a kde-vm run (US-129): the launcher's settings come
# through fw_cfg, which only the hypervisor writes and only root reads.
# /run/nc/bench marks the bench for the selftests; the repository and the
# agent are mounted read-only through virtiofs.
modprobe qemu_fw_cfg 2>/dev/null || true
d=/sys/firmware/qemu_fw_cfg/by_name/opt/nc
[ -r "$d/bench/raw" ] || exit 0
install -d -m 0755 /run/nc
for k in bench hand repo; do
  if [ -r "$d/$k/raw" ]; then cat "$d/$k/raw" > /run/nc/$k; chmod 0644 /run/nc/$k; fi
done
repo=$(cat /run/nc/repo)
mkdir -p "$repo" /opt/nc-agent
mount -t virtiofs ncrepo "$repo" -o ro
mount -t virtiofs ncagent /opt/nc-agent -o ro
