# Windows VM with EFILive V8, and USB capture

Written 2026-12-14. A Windows 11 VM on the Linux laptop runs the official EFILive software. Use it to check the `efi` tool against a real copy, and to record the USB traffic of the official software. The scripts are in `tools/` (run them from the root of the EFI Libre checkout), and each one logs to a timestamped file next to itself.

## Set up the VM (once)

1. Install KVM, libvirt and the TPM emulator, then log out and back in so the `libvirt` group takes effect:

```bash
bash tools/efilive-vm-1-install.bash
```

2. Put a Windows 11 ISO (`Win11*.iso`) in `~/Downloads`. `tools/win11-iso-link.mjs` gets the download link from Microsoft's page. Put `EFILiveV8*_Setup.exe` in `~/Downloads/efilive-v8/`.
3. Create the VM. It is called `efilive-win11` (UEFI, TPM, 4 GB RAM, a 40 GB thin disk). Windows and EFILive V8 install by themselves in about 20 to 30 minutes, and Windows logs in as `efilive` with no password:

```bash
sg libvirt -c "bash tools/efilive-vm-2-create.bash"
```

## Pass the AutoCal through to the VM

1. Plug the AutoCal into the laptop. `lsusb` must show `0403:e4a3`.
2. Attach it to the running VM. The script starts the VM if it needs to and opens its console:

```bash
bash tools/attach-autocal.bash
```

3. In the VM, open EFILive V8 Explorer and go to "F3: Data Files".

While it is attached, the Linux `efi` tool cannot see the device. To use the tool again, detach it from the VM (or shut the VM down) and replug.

## Record the USB traffic

This is step 1 of the spec's validation plan, and it has not been done yet. It answers the spec's open questions straight from the official software.

1. Load the USB monitor and give Wireshark access (`sudo modprobe usbmon`).
2. Find the AutoCal's bus number in `lsusb`, and capture on `usbmon<bus>` in Wireshark.
3. In the VM, use Explorer to list `\EFILive\Scan` and copy one file. Stop the capture.
4. Keep the capture outside this repository. It contains the owner's data files.
5. Write what the capture shows into the spec's open questions table, in your own words.

## Helper scripts

| Script | What it does |
| --- | --- |
| `vmclick.bash X Y` | Clicks at a pixel in the VM (1280×800) through QMP, then saves a screenshot to `/tmp/efilibre/vm-shot.png` (override with `EFILIBRE_SHOTS`) |
| `vmkey.bash KEY...` | Sends key chords such as `ctrl+alt+delete`, then saves a screenshot |
| `vmshot.bash` | Saves a screenshot of the VM to `/tmp/efilibre/vm-shot.png` (override with `EFILIBRE_SHOTS`) and prints its path |
| `autocal-usb.xml` | The libvirt USB passthrough snippet for `0403:e4a3` |
| `autounattend.xml`, `install-efilive.cmd` | Windows answer file, and the first-logon script that installs EFILive with `/S` |

🟠 Not yet tested, as of 2026-12-14: the screenshot step moved from a hard-coded folder to `/tmp/efilibre`, and has not been run against a running VM since. `vmclick.bash` and `vmkey.bash` use it too. The next time the VM is running, run this once. It should print `/tmp/efilibre/vm-shot.png`, and that image should show the VM's screen. Then delete this note.

```bash
bash tools/vmshot.bash
```

## Gotchas

- 🟠 `virsh` without the `libvirt` group fails with a permission error on `qemu:///system`. Run it as `sg libvirt -c "virsh -c qemu:///system …"`, as the scripts do.
- 🟠 The scripts put `/usr/bin` first in `PATH`, because `virt-install` needs the system Python (with `gi`), not a Homebrew one.
- 🪵 On 2026-12-13 the attach script failed because the AutoCal was not plugged in (`tools/attach-autocal-20261213-135625.log`). Nothing else was wrong.
