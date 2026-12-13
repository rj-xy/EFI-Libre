#!/usr/bin/env bash
# vmclick.bash X Y -- left-click at screen pixel X,Y (1280x800) in the efilive-win11 VM via QMP,
# then screenshot to /tmp/claude-scratch/vm-shot.png
set -euo pipefail
export PATH="/usr/bin:/bin:$PATH"
dir="$(cd "$(dirname "$0")" && pwd)"
ax=$(( $1 * 32767 / 1280 ))
ay=$(( $2 * 32767 / 800 ))
qmp() { sg libvirt -c "virsh -c qemu:///system qemu-monitor-command efilive-win11 '$1'" >/dev/null; }
qmp "$(sed -e "s/@X@/$ax/" -e "s/@Y@/$ay/" "$dir/qmp-move.json")"
sleep 0.3
qmp "$(sed 's/@DOWN@/true/' "$dir/qmp-btn.json")"
sleep 0.15
qmp "$(sed 's/@DOWN@/false/' "$dir/qmp-btn.json")"
sleep "${WAIT:-2}"
sg libvirt -c "virsh -c qemu:///system screenshot efilive-win11 /tmp/claude-scratch/vm.ppm" >/dev/null
magick /tmp/claude-scratch/vm.ppm /tmp/claude-scratch/vm-shot.png
