# EFILive V8 software: what is in the install

Written 2026-12-14 from EFILive V8.4.94, the version the protocol was studied in. EFILive's files are never part of this repository (`.gitignore` blocks `*.exe`, `*.dll`, `*.efw`, `*.iso`).

## Installer

| Item | Value |
| --- | --- |
| File | `EFILiveV8.4.94_Setup.exe`, 159 MB, from the [official downloads page](https://www.efilive.com/download-efilive) |
| SHA-256 | `1616e9162d9182c91dc73e940cda1c90d5cb9b579d87f703f93389dea1bfe211` |
| Packer | Setup Factory 9.5. It installs silently with `/S`, and `sfextract` unpacks it on Linux |
| Signature | Authenticode, signed by "EFILive Limited", Auckland, New Zealand, with a Sectigo EV code-signing certificate |

The owner's copy lives in this folder:

```
~/Downloads/efilive-v8
```

It holds the installer and `efilive-v8.iso`. That ISO is not from EFILive: `tools/efilive-vm-2-create.bash` builds it from the installer plus the answer files that install Windows and EFILive with no clicks (see [windows-vm.md](windows-vm.md)).

## Programs that matter

- 🟢 `EFILive_Hapi.exe` ("EFILive Control Panel"): the only program that opens the USB device. Every other V8 program sends its requests through HAPI.
- 🟢 `EFILive_Explorer.exe`: lists and copies files on the device. Its file commands are the ones the `efi` tool reproduces.
- 🪵 `ftd2xx.dll` / `ftd2xx64.dll`: FTDI's D2XX library, loaded by HAPI at run time for V2 devices.

The spec covers the details:

```
docs/autocal-v2-file-transfer-spec.md
```

It has sections on the drivers, the program layout and the USB settings.

## Firmware shipped with V8.4.94

All of these are in `V8/Firmware/` of the install:

| File | Device | What it is |
| --- | --- | --- |
| `ACProgV2_08_222.efw` | AutoCal V2 | Application firmware 2.08.222. The protocol in the spec matches this version |
| `FSProgV2_08_222.efw` | FlashScan V2 | Application firmware 2.08.222 |
| `Boot Block/ACBootV2_08_009.efw`, `Boot Block/FSBootV2_08_009.efw` | AutoCal V2, FlashScan V2 | Boot blocks 2.08.009 |
| `EFILiveV3_00_166.efw` | V3 devices | Firmware 3.00.166 |
| `EFILiveRecovery/` | FlashScan V2 | Older 2.05.x boot block and firmware, used to recover a device |

- 🔴 The `.efw` files are encrypted (about 7.99 bits of entropy per byte). Nothing about the device protocol can be learned from them, so the PC software was the only source.
- 🟠 If the owner's AutoCal runs other firmware than 2.08.222, the protocol may differ. The first device it was tried on (2026-12-19) runs 2.07.139 and needed nothing different. EFILive V8 shows the version on the device's information page, and `efi info` prints it.

## Drivers

- 🟢 V2 devices (FlashScan V2, AutoCal V2) use FTDI's stock CDM driver 2.12.26 from 2017, with EFILive's product IDs `0403:E4A0` to `E4A3` added to its INF files.
- 🟢 V3 devices use Microsoft's generic WinUSB driver.
- 🟢 Linux needs no driver. The `ftdi_sio` kernel module does not claim `0403:e4a3`, so `libusb` can open the device once the udev rule gives a normal account access.

## Other documents in the install

`docs/EFILive-FlashScan-V2-Serial-Protocol.pdf` (a local copy, not in git because it is EFILive's copyrighted document) is EFILive's public RS-232 protocol for dynamometers (57600 8N1, `X:~|` frames). It is not the USB protocol, and the `efi` tool does not use it.

## Official EFILive links

- [Products](https://www.efilive.com/products): FlashScan [V3](https://www.efilive.com/flashscan), V2 and V1; AutoCal [V3](https://www.efilive.com/autocal) and V2.
- [Downloads](https://www.efilive.com/download-efilive): software for FlashScan V3, AutoCal V3, FlashScan V2/HD, AutoCal V2/HD and FlashScan V1.
- [Documentation](https://www.efilive.com/documentation).
