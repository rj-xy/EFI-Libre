# AutoCal V2 file transfer CLI

Built on 2026-12-13 from `docs/autocal-v2-file-transfer-spec.md` (draft, 2026-12-13) and public FTDI, libusb and Linux `ftdi_sio` documentation.

A read-only Linux command-line tool that talks to an EFILive AutoCal V2 over USB to identify the device, list stored folders and copy files off it byte for byte. It replaces the device-facing half of Windows HAPI (`EFILive_Hapi.exe`) for file retrieval only. Writing, deleting, formatting, firmware flashing, licensing and vehicle/ECU operations are out of scope and rejected by the frame builder.

Status on 2026-12-19: 🟢 complete, 294 offline tests pass, and 🟢 tested on a real AutoCal V2 on Linux: on 2026-12-19 it listed and downloaded all 46 files on a friend's device (firmware 2.07.139) with no errors ([device report](../device-reports/2026-12-19-autocal-v2/README.md)). The points still open are under [Not yet confirmed](#not-yet-confirmed).

## One-time setup

🟢 Installed with `install.bash` (see the main README)? Skip this section, and type `efi ...` wherever this page says `uv run --directory cli efi ...`. The steps below are for running from a checkout.

Requires Python 3.11+, `uv` and the system `libusb-1.0` runtime library. `pyusb` is pure Python, so no compiler or development headers are needed.

Paths in this file are relative to the root of the EFI Libre checkout, and commands run from there.

1. Create the virtual environment and install dependencies inside `cli`:

```bash
uv sync --directory cli
```

2. Install `cli/70-autocal-v2.rules` so your normal account can open the device (`0403:e4a3`) without `sudo` (`70-` runs before systemd's `73-seat-late.rules`, so `TAG+="uaccess"` applies alongside `GROUP="plugdev"`):

```bash
sudo install -m 0644 cli/70-autocal-v2.rules /etc/udev/rules.d/70-autocal-v2.rules && sudo udevadm control --reload-rules && sudo udevadm trigger
```

Unplug and replug the AutoCal V2 afterwards.

🟠 **Virtual machine warning:** Do not attach the AutoCal V2 to a Windows virtual machine (QEMU/KVM, VirtualBox, VMware) while using this tool. Only one operating system can own the USB interface at a time; while a VM holds it, Linux cannot open it.

## Usage

Run commands with `uv run --directory cli efi ...` (or `cd cli && uv run efi ...`). Single-quote Windows-style paths so the shell keeps the backslashes.

### Safe first check on hardware

```bash
uv run --directory cli efi info
```

Checks whether the device answers `PING_SELF` and prints its model (`GETMODEL`), firmware version (`GETAPPVER`) and USB details.

### Dry run without hardware

Prints, in hex, the exact request frames the tool would send, built by the real frame-building code without opening USB or creating any local file:

```bash
uv run --directory cli efi --dry-run info
uv run --directory cli efi --dry-run ls '\EFILive\Scan'
uv run --directory cli efi --dry-run get '\EFILive\Scan\LOG001.efi' /tmp/LOG001.efi
```

### List a folder

```bash
uv run --directory cli efi ls '\EFILive\Scan'
uv run --directory cli efi ls '\EFILive\Tune'
uv run --directory cli efi ls '\EFILive\Trace'
uv run --directory cli efi ls '\EFILive\Config'
```

Prints every directory record returned by `FINDFIRST`/`FINDNEXT` with type (`DIR` or `FILE`), attribute byte and flags (`D` folder, `H` hidden, `S` system), size, the date and time it was last written by the device's clock (MODIFIED, `-` when the device gives no valid date) and name (folders end with `\`). At the end of the table it prints the device error code that ended `FINDNEXT`: `🟢` for `0x0185` (file or folder not found), or `🟠` for any other code (which may mean the listing was cut short).

### Download a file

```bash
uv run --directory cli efi get '\EFILive\Scan\LOG001.efi' /tmp/LOG001.efi
```

Downloads into a hidden `.part` temporary file in the destination directory and sends `CLOSE` at the end even if an earlier step failed. Existing local files are kept unless `--force` is passed.

- **Complete copy (exit 0):** `READ` returns a 0-byte reply or error `0x0189` (end of file). The temporary file is atomically renamed to `local_file`. The success line states plainly when the copy ended on `0x0189` instead of a 0-byte reply, and when the byte count could not be checked against `SIZE`. Because `SIZE`'s reply format is not yet confirmed, a disagreement or unexpected `SIZE` reply prints an `🟠` warning but never discards or aborts the copy.
- **Incomplete copy (exit 1):** `READ` returns any error code other than `0x0189` (or a transport/protocol failure occurs). Any bytes already received are kept in the `.part` file (its full path is printed with `🔴` alongside the error code) without overwriting `local_file`, and the tool exits with status `1`.

### Frame logging and options

Append every TX and RX frame (local timestamp with UTC offset, direction, command name, byte count and hex) to a log file, and optionally mirror the same lines and protocol notes to stderr:

```bash
uv run --directory cli efi --verbose --log /tmp/efi-frames.log info
```

All options may appear before or after the sub-command:

| Option | Default | Meaning |
| --- | --- | --- |
| `--dry-run` | off | Open no USB device; print the real TX frames in hex |
| `--log FILE` | none | Append every TX/RX frame and protocol note to `FILE` |
| `-v`, `--verbose` | off | Print TX/RX frames and protocol notes to stderr |
| `--slot N` | `7` | Device slot byte (`0`–`255`; AutoCal `7`–`11`, FlashScan `2`–`6`) |
| `--vid ID` | `0x0403` | USB vendor ID (FTDI) |
| `--pid ID` | `0xE4A3` | USB product ID (`0xE4A3` AutoCal V2, `0xE4A1` FlashScan V2) |
| `--serial SERIAL` | none | Select one device by USB serial number when several match |
| `--header MODE` | `auto` | `auto` (12-byte long, fallback to 8-byte short on `PING_SELF`), `long` or `short` |
| `--string-mode MODE` | `auto` | `auto` (no trailing `00`, retry once with `00` on `0x0183`/`0x0184`/`0x0185`), `none` or `nul` |
| `--block-size BYTES` | `16384` | Bytes requested per `READ` (`1`–`49152`) |
| `--timeout MS` | per-command | Override every reply timeout in ms, clamped to `250`–`65535` (defaults use spec values with a `5000` ms floor) |
| `--volume {1,2}` | from path | Force volume byte (`1` = CONFIG, `2` = DATA) instead of inferring from the path prefix |
| `--detach-kernel-driver` | off | Detach a kernel driver bound to interface 0 (such as `ftdi_sio`) for the run and reattach it on exit |
| `--force` (`get` only) | off | Replace `local_file` if it already exists |

## Safety list

The strict allow-list lives inside `build_request()` in `cli/src/efi/protocol.py`, so forbidden commands cannot be framed from any call site.

### Commands that may be sent

| Code | Name | Frame-builder restriction |
| --- | --- | --- |
| `0x8100` | `PING_SELF` | Empty payload only |
| `0x8201` | `GETMODEL` | Empty payload only |
| `0x8205` | `GETAPPVER` | Empty payload only |
| `0x850F` | `VOLUME` | 1-byte payload, strictly `0x01` (CONFIG) or `0x02` (DATA) |
| `0x850B` | `FINDFIRST` | Printable ASCII path string (optional single trailing `00`) |
| `0x850C` | `FINDNEXT` | Empty payload only |
| `0x8506` | `OPEN` | Printable ASCII `<path>:r` (optional trailing `00`); any write or read-write mode (`w`, `w+`, `r+`, `a`) is rejected |
| `0x850D` | `SIZE` | Printable ASCII path string (optional single trailing `00`) |
| `0x8508` | `READ` | 2-byte u16 LE byte count (`1`–`49152`) |
| `0x8507` | `CLOSE` | Empty payload only |

### Commands impossible to send

🔴 Rejected unconditionally in `build_request()` (tested across all 65,536 16-bit codes):

- Group `0x80` (`0x8001`–`0x8084`: firmware erase, flash, reboot, boot block).
- Mutating commands in group `0x85`: `MKDIR` (`0x8502`), `RMDIR` (`0x8503`), `RM` (`0x8504`), `MV` (`0x8505`), `WRITE` (`0x8509`), `FLUSH` (`0x850E`), `FORMAT` (`0x8510`), `SETDATETIME` (`0x8512`), `SETSETTINGS` (`0x8514`), `SETSTATICTIME` (`0x8519`), `CLRSTATICTIME` (`0x851A`), `MAKEFOLDERS` (`0x851B`), `WRITE_OFF` (`0x8589`).
- Licensing, security, crypto and settings commands (groups `0x83`, `0x84`).
- HAPI's state-changing connect probes `SETBCMODE` (`0x8604`) and `PTM_PROTOCOL` (`0x8800`), which the spec says not to send unless a USB capture shows they are required.
- FTDI port reset (`FTDI_SIO_RESET_SIO = 0`) is never defined or sent in `cli/src/efi/transport.py`.

## Troubleshooting

### USB and permissions

- 🔴 **No USB device with ID `0403:e4a3` is connected:** Check `lsusb` for `0403:e4a3`, verify the USB cable, and make sure no VM has grabbed the device.
- 🔴 **Permission denied:** Install `cli/70-autocal-v2.rules`, reload udev rules, then unplug and replug the device.
- 🔴 **The device is busy:** Another process, serial terminal or virtual machine owns interface 0. Close it and retry.
- 🔴 **A kernel driver is bound:** On Linux `ftdi_sio` does not bind `0403:e4a3` by default; if you added it via `new_id`, either unbind it or pass `--detach-kernel-driver`.
- 🟠 **No reply to `PING_SELF`:** Re-run with `--verbose --log /tmp/efi-frames.log`. In `--header auto` mode the tool tries the 12-byte long header first, purges both FIFOs on timeout, and falls back to the 8-byte short header.

### Device error codes

From `docs/autocal-v2-file-transfer-spec.md`:

| Code | Range | Meaning |
| --- | --- | --- |
| `0x0103` / `0x0104` | Link/command | No CRC / bad CRC |
| `0x0105` / `0x0106` | Link/command | Wrong parameter count / parameter out of range |
| `0x0107` / `0x0108` | Link/command | Message too short / message too long |
| `0x0109` / `0x010A` | Link/command | Unknown command group / unknown command action |
| `0x010B` | Link/command | Device locked by user PIN |
| `0x010C` | Link/command | Device busy (logging or flashing) |
| `0x010D` | Link/command | AutoCal not linked to a FlashScan |
| `0x00C2` | Firmware internal | Sequence error |
| `0x00D2` / `0x00D3` | Firmware internal | Resource busy / internal timeout |
| `0x00D6` | Firmware internal | Resource not open |
| `0x0182` | File system | File system not formatted |
| `0x0183` / `0x0184` | File system | Invalid folder / invalid name |
| `0x0185` | File system | File or folder not found (also expected at end of `FINDNEXT`) |
| `0x0188` | File system | File not open (ignored on `CLOSE`) |
| `0x0189` | File system | End of file (treated as end of file on `READ`) |
| `0x018C` / `0x018D` | File system | File locked / access denied |
| `0x018F` | File system | File system not initialised |
| `0x0190` | File system | SD card removed |
| `0x0193` / `0x0196` | File system | Read failure / file system busy |
| `0x0402` | SD card hardware | No SD card |
| `0x0407` / `0x0408` | SD card hardware | SD card read error / SD card timeout |

## Not yet confirmed

Open TBDs in `docs/autocal-v2-file-transfer-spec.md`. The first run on a real AutoCal V2 (firmware 2.07.139, 2026-12-19, [device report](../device-reports/2026-12-19-autocal-v2/README.md)) settled most of them; the fallbacks stay in place for other firmware.

- 🟢 Path string payloads need no `00` byte: `FINDFIRST` and `OPEN` worked without it, and `--string-mode auto` never retried.
- 🟢 Slot byte `7` works (override with `--slot`).
- 🟢 The 12-byte long header works first time, with the 32-bit argument in bytes 6–9 left at `0`.
- 🟢 File access works without `SETBCMODE` (`0x8604`) and `PTM_PROTOCOL` (`0x8800`): no `0x010C` (busy) reply.
- 🟢 `FINDNEXT` ends a listing with `0x0185`.
- 🟢 `SIZE` replies with a 4-byte little-endian count, which matched all 46 files. `get` still treats it as advisory.
- 🟢 End of file on `READ` is a 0-byte reply after a short final block. No `0x0189` and no error reply in 46 downloads.
- 🟢 The initial `CLOSE` answers normally when nothing is open (no `0x0188`).
- 🟠 Meaning of the `PING_SELF` reply state byte: it was `0x00` every time, so `0x01`, `0x02` and `0xFF` are still unexplained.
- 🟢 The directory record's date and time (offset `0x04`) is FAT/DOS packed; `ls` shows it as MODIFIED.
- 🟠 Meaning of directory-record fields at offsets `0x08` (extra u32) and `0x4E`/`0x60`/`0x6C` (three NUL-terminated text columns).
- 🟠 Firmware other than 2.07.139, the web app and the Android app are untested on a device.

## Design notes

Decisions made while building and reviewing the tool (2026-12-13), for whoever changes it next.

- 🪵 **Why Python and `pyusb`.** The project prefers bash, then TypeScript. Neither fits: bash cannot drive a USB bulk pipe, and a Node USB module is native, so it needs the libusb development headers and a compiler. `libftdi1` was not installed on the development machine either. `pyusb` runs on the `libusb-1.0` runtime that almost every Linux system already has, with no root needed to install it.
- 🪵 **USB reads come in 250 ms slices** (`USB_READ_SLICE_MS` in `src/efi/transport.py`). A bulk IN transfer only ends early on a short packet. A reply whose length on the wire (FTDI status bytes included) is an exact multiple of 64 bytes never sends one, so a single long read would wait out the whole timeout, and the reply would then be thrown away as late. Without the slices, roughly one download in 64 would fail on its last block.
- 🪵 **Every USB read starts on a 64-byte packet boundary.** The FT245R puts 2 status bytes at the start of each packet, and `strip_ftdi_status()` relies on the boundary to remove them.
- 🪵 **Reply timeouts count from the last byte received**, capped at 4 times the command timeout (`DEFAULT_REPLY_TIMEOUT_FACTOR` in `src/efi/session.py`). A slow device still finishes, and a device that trickles bytes forever cannot hang the tool.
- 🪵 **`SIZE` is only a cross-check.** The Windows software sends it but never reads the reply, so its layout is unknown. A wrong guess must not block every download.
- 🪵 **An unfinished download stays a `.part` file** and is never renamed to the destination, so a partial copy cannot be mistaken for a complete one.

## Running the tests

Tests run offline against an in-process fake device and mock USB endpoints; no hardware is opened:

```bash
uv run --directory cli pytest -v
```

## Licence

Part of EFI Libre, licensed AGPL-3.0-or-later. See `LICENSE`.

For developers, `readme/cli-design.md` explains how the code is layered, the USB details a maintainer must not break, and how the offline tests work.
