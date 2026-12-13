#!/usr/bin/env bash
# vmshot.bash -- screenshot the efilive-win11 VM to $EFILIBRE_SHOTS/vm-shot.png (default /tmp/efilibre)
# and print the PNG path. Also called by vmclick.bash and vmkey.bash after they send input.
set -euo pipefail
export PATH="/usr/bin:/bin:$PATH"
shots="${EFILIBRE_SHOTS:-/tmp/efilibre}"
mkdir -p "$shots"
sg libvirt -c "virsh -c qemu:///system screenshot efilive-win11 '$shots/vm.ppm'" >/dev/null
magick "$shots/vm.ppm" "$shots/vm-shot.png"
echo "$shots/vm-shot.png"
