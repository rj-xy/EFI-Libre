#!/usr/bin/env bash
# vmkey.bash KEY [KEY...] -- send one key chord per arg (chord keys joined with +), then screenshot with vmshot.bash (prints the PNG path)
V=(virsh -c qemu:///system); export PATH="/usr/bin:/bin:$PATH"
for chord in "$@"; do sg libvirt -c "virsh -c qemu:///system send-key efilive-win11 ${chord//+/ }" >/dev/null; sleep 1.5; done
sleep "${WAIT:-2}"
bash "$(dirname "$0")/vmshot.bash"
