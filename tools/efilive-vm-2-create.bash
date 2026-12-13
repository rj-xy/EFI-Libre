#!/usr/bin/env bash
# Step 2 of 2: create the "efilive-win11" VM (UEFI + TPM, 4 GB RAM, 40 GB thin disk).
# Attaches the Windows 11 ISO plus an EFILIVE CD (EFILive installer, autounattend.xml,
# install-efilive.cmd) so Windows and EFILive V8 install with no clicks.
# Run with: sg libvirt -c "bash tools/efilive-vm-2-create.bash"  (no re-login needed)
set -euo pipefail

dir="$(cd "$(dirname "$0")" && pwd)"
log="$dir/efilive-vm-2-create-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$log") 2> >(tee -a "$log" >&2)
echo "🪵 log: $log"

fail() { echo "🔴 $*"; echo "🔴 FAILED - log: $log"; exit 1; }

vm=efilive-win11
efl_dir="$HOME/Downloads/efilive-v8"
efl_iso="$efl_dir/efilive-v8.iso"
unattend_dir="$dir/efilive-vm"
export LIBVIRT_DEFAULT_URI=qemu:///system
export PATH="/usr/bin:/bin:$PATH"  # virt-install needs the system python3 (with gi), not linuxbrew's
trap 'echo "🔴 FAILED at line $LINENO - log: $log"' ERR

echo "🌱 checks"
command -v virt-install >/dev/null || fail "virt-install missing - run efilive-vm-1-install.bash first"
[[ " $(id -nG) " == *" libvirt "* ]] || fail "not in libvirt group - run via: sg libvirt -c \"bash $0\""
virsh dominfo "$vm" >/dev/null 2>&1 && fail "VM $vm already exists - open it with: virt-manager"

win_iso="$(find "$HOME/Downloads" -maxdepth 1 -name 'Win11*.iso' -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)"
[[ -n "$win_iso" ]] || fail "no Win11*.iso in ~/Downloads - download it from https://www.microsoft.com/en-au/software-download/windows11"
echo "🟢 Windows ISO: $win_iso"

installer="$(find "$efl_dir" -maxdepth 1 -name 'EFILiveV8*_Setup.exe' | head -n 1)"
[[ -n "$installer" ]] || fail "EFILive installer missing in $efl_dir"
[[ -f "$unattend_dir/autounattend.xml" && -f "$unattend_dir/install-efilive.cmd" ]] || fail "answer files missing in $unattend_dir"

free_gb="$(df -BG --output=avail /var/lib/libvirt/images | tail -n 1 | tr -dc 0-9)"
(( free_gb >= 35 )) || fail "only ${free_gb} GB free on disk - need 35 GB (Windows grows to ~25-30 GB)"
echo "🟢 ${free_gb} GB free"

avail_gb="$(free -g | awk '/^Mem:/ {print $7}')"
(( avail_gb >= 8 )) || fail "only ${avail_gb} GB RAM available - close some apps first (VM needs 4 GB)"
echo "🟢 ${avail_gb} GB RAM available"

echo "🌱 building EFILIVE CD (installer + answer files)"
xorriso -as mkisofs -quiet -J -R -V EFILIVE -o "$efl_iso" \
  "$installer" "$unattend_dir/autounattend.xml" "$unattend_dir/install-efilive.cmd"
echo "🟢 $efl_iso"

echo "🌱 letting libvirt read the ISOs (search-only ACL on folders, same as virt-manager does)"
setfacl -m u:libvirt-qemu:x "$HOME" "$HOME/Downloads"
setfacl -m u:libvirt-qemu:rx "$efl_dir"
setfacl -m u:libvirt-qemu:r "$win_iso" "$efl_iso"
echo "🟢 ACLs set"

echo "🌱 creating VM $vm"
virt-install \
  --name "$vm" \
  --os-variant win11 \
  --memory 4096 --vcpus 4 --cpu host-passthrough \
  --boot uefi --tpm default \
  --disk size=40,format=qcow2,bus=sata \
  --cdrom "$win_iso" \
  --disk path="$efl_iso",device=cdrom,bus=sata \
  --network network=default,model=e1000e \
  --graphics spice --video qxl \
  --noautoconsole

echo "🌱 pressing Enter for 'Press any key to boot from CD'"
for _ in $(seq 20); do
  virsh send-key "$vm" KEY_ENTER >/dev/null 2>&1 || true
  sleep 0.5
done

dom_info="$(virsh dominfo "$vm")"
grep -q 'State: *running' <<<"$dom_info" || fail "VM created but not running"
echo "🟢 VM $vm running - Windows setup is unattended from here (~20-30 min, a few reboots)"

nohup virt-manager --connect qemu:///system --show-domain-console "$vm" >/dev/null 2>&1 &

echo
echo "🟢 SUCCESS - VM created and installing. log: $log"
echo "Windows logs in as 'efilive' (no password) and installs EFILive V8 by itself (log in the VM: C:\\efilive-install.log)"
