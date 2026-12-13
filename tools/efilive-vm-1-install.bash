#!/usr/bin/env bash
# Step 1 of 2: install virt-manager + TPM emulator so Kubuntu can run a Windows 11 VM for EFILive V8.
set -euo pipefail

log="$(dirname "$0")/efilive-vm-1-install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$log") 2> >(tee -a "$log" >&2)
echo "🪵 log: $log"

fail() { echo "🔴 $*"; echo "🔴 FAILED - log: $log"; exit 1; }

echo "🌱 checking KVM"
[[ -e /dev/kvm ]] || fail "/dev/kvm missing - turn on virtualisation (VT-x/AMD-V) in the BIOS"
echo "🟢 KVM available"

echo "🌱 installing packages (sudo will ask for your password)"
sudo apt-get update
sudo apt-get install -y virt-manager libvirt-daemon-system swtpm swtpm-tools qemu-system-x86 ovmf
echo "🟢 packages installed"

echo "🌱 adding $USER to libvirt and kvm groups"
sudo usermod -aG libvirt,kvm "$USER"
echo "🟢 groups added (active after you log out and back in)"

echo "🌱 starting libvirt"
sudo systemctl enable --now libvirtd
sudo virsh net-autostart default >/dev/null
sudo virsh net-start default 2>/dev/null || true
net_info="$(sudo virsh net-info default)"
grep -q 'Active: *yes' <<<"$net_info" || fail "libvirt default network not active"
echo "🟢 libvirt running, default network active"

echo
echo "🟢 SUCCESS - step 1 done. log: $log"
echo "Next:"
echo "  1. Log out of KDE and back in (for the libvirt group)"
echo "  2. Download the Windows 11 ISO (English International) into ~/Downloads:"
echo "     brave-browser \"https://www.microsoft.com/en-au/software-download/windows11\""
echo "  3. Run: bash tools/efilive-vm-2-create.bash"
