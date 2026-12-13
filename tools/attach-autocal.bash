#!/usr/bin/env bash
# Pass the EFILive AutoCal V2 (USB 0403:e4a3) through to the running efilive-win11 VM.
# Plug the AutoCal into the laptop first, then run: bash tools/attach-autocal.bash
set -euo pipefail

dir="$(cd "$(dirname "$0")" && pwd)"
log="$dir/attach-autocal-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$log") 2> >(tee -a "$log" >&2)
echo "🪵 log: $log"

fail() { echo "🔴 $*"; echo "🔴 FAILED - log: $log"; exit 1; }

export PATH="/usr/bin:/bin:$PATH"   # system python/virsh, not linuxbrew
vm=efilive-win11
virsh() { sg libvirt -c "virsh -c qemu:///system $*"; }

usb="$(lsusb)"
grep -q '0403:e4a3' <<<"$usb" || fail "AutoCal (0403:e4a3) not plugged in - lsusb doesn't show it"
echo "🟢 AutoCal found: $(grep '0403:e4a3' <<<"$usb")"

state="$(virsh domstate "$vm")"
if [[ "$state" != running* ]]; then
  echo "🌱 starting $vm"
  virsh start "$vm" >/dev/null
fi
echo "🟢 $vm running"

xml="$(virsh dumpxml "$vm")"
if grep -q "product id='0xe4a3'" <<<"$xml"; then
  echo "🟢 AutoCal already attached"
else
  virsh attach-device "$vm" "$dir/autocal-usb.xml" --live >/dev/null
  echo "🟢 AutoCal attached to $vm"
fi

nohup virt-manager --connect qemu:///system --show-domain-console "$vm" >/dev/null 2>&1 &

echo
echo "🟢 SUCCESS - in the VM open 'EFILive V8 Explorer' > 'F3: Data Files'. log: $log"
