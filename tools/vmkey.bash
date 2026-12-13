#!/usr/bin/env bash
# vmkey.bash KEY [KEY...] -- send one key chord per arg (chord keys joined with +), then screenshot to vm-shot.png
V=(virsh -c qemu:///system); export PATH="/usr/bin:/bin:$PATH"
for chord in "$@"; do sg libvirt -c "virsh -c qemu:///system send-key efilive-win11 ${chord//+/ }" >/dev/null; sleep 1.5; done
sleep "${WAIT:-2}"; sg libvirt -c "virsh -c qemu:///system screenshot efilive-win11 /tmp/claude-scratch/vm.ppm" >/dev/null
magick /tmp/claude-scratch/vm.ppm /tmp/claude-scratch/vm-shot.png
