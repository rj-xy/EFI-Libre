# AutoCal V2 file transfer: interface specification

Status: 🟠 draft, 2026-12-13. Complete from static analysis of EFILive V8.4.94 (HAPI and Explorer), matching AutoCal firmware 2.08.222. Not yet checked against a USB capture. Sections marked **TBD** are not yet known. The file commands were analysed twice independently on 2026-12-13 with the same result. The one disagreement, whether string payloads end with a `00` byte, is open (see [Strings](#strings)). A read-only tool was written from this document on 2026-12-13 and 2026-12-14 (`cli/`, 286 offline tests). 🟢 On 2026-12-19 it ran against a real AutoCal V2 with firmware **2.07.139** on Linux and copied all 46 files with no errors; the answers are in [Open questions](#open-questions) and the [device report](../device-reports/2026-12-19-autocal-v2/README.md).

This document describes how a host computer lists and downloads files stored in an EFILive AutoCal V2's internal memory. It is the only input for the clean-room Linux tool (see [Clean-room rules](#clean-room-rules)).

## Scope

- Device: EFILive AutoCal V2, owned by the person running the tool.
- Operations: identify the device, list stored files, download a file byte for byte.
- Out of scope: writing, deleting or formatting files, firmware or boot block updates, licensing, anything involving the vehicle or ECU, and decrypting `.ctz` tune files (they are copied as-is; the tuner opens them).

## Clean-room rules

- **Analyst** (writes this document): may study the EFILive V8 software installed on Windows and observe its USB traffic with the owner's device. Writes down facts only: settings, byte layouts, numeric command values, ordering, timing. No EFILive source, decompiled code or copied text goes in here.
- **Implementer** (writes the Linux tool): reads only this document and public material (libftdi/libusb docs, Linux kernel docs). Never sees the EFILive binaries, extracted files, decompiler output or analyst notes under `re/`.
- Questions from the implementer go back to the analyst, whose answers are added here as facts.

## Device identification

| Item | Value | Source |
| --- | --- | --- |
| USB vendor ID | `0x0403` (FTDI) | driver INF files, forum `lsusb` reports |
| USB product ID | `0xE4A3` (AutoCal V2); FlashScan V2 is `0xE4A1` | driver INF files |
| USB manufacturer string | `EFILive` | FTDI EEPROM template shipped with V8 |
| USB product string | `EFILive AutoCal V2` | FTDI EEPROM template |
| USB chip | FTDI FT245R (USB to parallel FIFO) | FTDI EEPROM template |
| Max bus power | 300 mA | FTDI EEPROM template |

Other EFILive product IDs on the same FTDI vendor ID (from the same INF files): `0xE4A0` FlashScan FSP, `0xE4A1` FlashScan V2, `0xE4A2` CAN Analyzer. V3 devices (FlashScan V3, AutoCal V3) are not FTDI devices: they use WinUSB (see [Windows driver](#windows-driver)).

## Windows driver

EFILive V8.4.94 ships these driver packages (folder `Drivers\EFILive\` of the install):

| Package | Binds to | What it is |
| --- | --- | --- |
| `Win-7-8-10\ftdibus.inf` | `USB\VID_0403&PID_E4A0` … `E4A3` | FTDI CDM driver 2.12.26 (2017-02-24), `ftdibus.sys`, plain FTDI build with EFILive's PIDs added. Gives D2XX access (`ftd2xx.dll` / `ftd2xx64.dll`) |
| `Win-7-8-10\ftdiport.inf` | `FTDIBUS\COMPORT&VID_0403&PID_E4A0` … `E4A3` | FTDI virtual COM port layered on top (`ftser2k.sys`), default latency timer 16 ms. Installed but **not used** by the EFILive software |
| `WINUSB-Win-7\winusbcompat.inf` | `USB\MS_COMP_WINUSB` | Generic Microsoft WinUSB binding for devices that report the WinUSB compatible ID in their Microsoft OS descriptor. Used by V3 devices only |
| `Win-2K`, `Win-XP-Vista-7*`, `Win-98-Me` | as above | Older builds of the same FTDI driver for old Windows versions |

Facts that matter for Linux:

- Nothing EFILive-specific runs in the kernel. The AutoCal V2 is a stock FT245R with a custom product ID, so the Linux side only needs generic FTDI access (libftdi1/libusb, or `ftdi_sio` with `new_id`).
- On Linux, `ftdi_sio` does not bind `0403:e4a3` by itself (the PID is not in its table), so libftdi1 can claim the interface without unbinding anything.

## Windows software architecture

- `EFILive_Hapi.exe` ("EFILive Control Panel", HAPI) is the only program that opens the USB device. It loads `ftd2xx.dll` at run time for V2 devices, and uses `winusb.dll` + SetupAPI for V3 devices.
- `EFILive_Explorer.exe`, `EFILive_ScanAndTune.exe` and the other V8 programs never touch USB. They send requests to HAPI through a named shared-memory block plus a named semaphore; HAPI forwards them to the device and returns the reply. HAPI starts automatically when a V8 program needs it.
- Consequence for the Linux tool: it replaces HAPI's device side only. There is no need to reproduce the shared-memory interface.

## Transport

- The Windows software talks to the device through FTDI's standard D2XX driver (`ftd2xx.dll`), not a COM port.
- The FT245R is a FIFO chip: the host reads and writes a plain byte stream. The Windows software sets no baud rate or data format.
- Open sequence the Windows software uses (static analysis of HAPI, 2026-12-13):

| Step | D2XX call | Value | libftdi1 equivalent |
| --- | --- | --- | --- |
| 1 | `FT_OpenEx` by description | `EFILive AutoCal V2` (`EFILive FlashScan V2` for FlashScan) | `ftdi_usb_open_desc(ctx, 0x0403, 0xE4A3, "EFILive AutoCal V2", NULL)` |
| 2 | wait | 75 ms | `usleep(75000)` |
| 3 | `FT_SetUSBParameters` | IN 8192, OUT 8192 bytes | `ftdi_read_data_set_chunksize(ctx, 8192)`, `ftdi_write_data_set_chunksize(ctx, 8192)` |
| 4 | `FT_SetLatencyTimer` | 2 ms | `ftdi_set_latency_timer(ctx, 2)` |
| 5 | `FT_SetChars` | event char `0x19`, not enabled. No effect on a FIFO chip; can be skipped | `ftdi_set_event_char(ctx, 0x19, 0)` |
| 6 | `FT_SetTimeouts` | read timeout per command (see [Errors and timeouts](#errors-and-timeouts)) | `ctx->usb_read_timeout` |
| 7 | `FT_Purge` | RX and TX (`3`) | `ftdi_tcioflush(ctx)` (older libftdi: `ftdi_usb_purge_buffers`) |

- Flow control: the software never calls `FT_SetFlowControl` on open, so the chip default applies (none).
- The FTDI chip is never reset (`FT_ResetPort`) during normal use.
- Linux equivalents: `libftdi1`, or the kernel `ftdi_sio` driver after `echo 0403 e4a3 > /sys/bus/usb-serial/drivers/ftdi_sio/new_id`. libftdi1 is preferred: it exposes the latency timer and purge directly.

## Message framing

Every exchange is one request frame from the host followed by one reply frame from the device. All multi-byte numbers are **little-endian**.

### Request (host to device)

12-byte header ("long header", the default):

| Offset | Size | Value |
| --- | --- | --- |
| 0 | 1 | `0x01` |
| 1 | 1 | `0x54` (ASCII `T`) |
| 2 | 2 | command code, e.g. `0x8501` is sent as `01 85` |
| 4 | 1 | device slot number (see below) |
| 5 | 1 | `0x00` |
| 6 | 4 | 32-bit argument. `0` for every command HAPI builds itself and for every file command the V8 programs send (Explorer's file commands, 2026-12-13). The Linux tool sends `0` |
| 10 | 2 | payload length *N* (may be 0) |
| 12 | *N* | payload |
| 12+*N* | 2 | CRC-16 over bytes `0 … 11+N` |

8-byte header ("short header"): bytes 0–5 as above, then the 2-byte payload length at offset 6, payload at offset 8, CRC last. There is no 32-bit argument.

- HAPI always starts with the long header. If the first `PING_SELF` gets no valid reply over FTDI, it retries with the short header and keeps it for the session if that works. The short header is for old firmware. A current AutoCal V2 should use the long header; the capture will confirm this.
- Device slot number: HAPI numbers FlashScan devices 2–6 and AutoCal devices 7–11, and sends that number in byte 4. The V8 programs ask for device `1` ("any"); the library in each program then probes slot `7` (AutoCal) and slot `2` (FlashScan) and keeps the one that answers. **TBD**: whether the firmware checks the slot byte. Use the value seen in the capture; until then, `7` for the first AutoCal.

### Reply (device to host)

Same layout, with `0x52` (ASCII `R`) instead of `0x54` in byte 1, then **3** bytes after the payload: the 2-byte CRC (over header and payload) and 1 trailing byte that HAPI reads and ignores.

How HAPI reads a reply:

1. Read 1 byte. If it is not `0x01`, discard it and try again (50 attempts at most, each one a read with the command's timeout).
2. Read 1 byte; it must be `0x52`.
3. Read the rest of the header (10 bytes for the long header, 6 for the short one).
4. Bytes 2–3 hold the reply's command code:
   - the same code as the request: a normal reply;
   - `0xFF00`: an **error reply** (see [Errors and timeouts](#errors-and-timeouts));
   - anything else: an unsolicited or stale frame. Read and discard its payload, CRC and trailing byte, then go back to step 1.
5. Payload length = the last 2 header bytes. A length above `0xC000` (49,152) is a protocol error.
6. Read the payload, then 3 more bytes. Check the CRC.

### CRC

CRC-16/ARC: polynomial `0x8005` (reflected form `0xA001`), initial value `0x0000`, input and output reflected, no final XOR. Check value: `0xBB3D` for the ASCII bytes `123456789`. Most CRC libraries call it `CRC-16/ARC`, `CRC-16/LHA` or plain `CRC-16`. It is the same CRC for requests and replies.

Byte-wise form (table-driven, low byte first):

```text
crc = 0
for each byte b: crc = (crc >> 8) ^ TABLE[(crc ^ b) & 0xFF]
TABLE[i] = reflected CRC of i with polynomial 0xA001   (TABLE[1] = 0xC0C1, TABLE[128] = 0xA001)
```

Worked example: `GETMODEL` for slot 7 is `01 54 01 82 07 00 00 00 00 00 00 00 81 77`. The CRC over the first 12 bytes is `0x7781` and goes on the wire low byte first.

## Commands

Command code = `0x8000 | group << 8 | action`. Codes the Linux tool needs:

| Code | Name | Purpose | Payload layout |
| --- | --- | --- | --- |
| `0x8100` | `PING_SELF` | Is the device there? Reply payload byte 0: `0x01`, `0x02` or `0xFF` (device states; meaning **TBD**) | request: none |
| `0x8201` | `GETMODEL` | Device model: tells FlashScan from AutoCal | request: none; reply: ASCII text, no terminator needed. HAPI trims surrounding whitespace and compares: `ACV2` = AutoCal V2, `FSV2` = FlashScan V2 |
| `0x8205` | `GETAPPVER` | Firmware version | request: none; reply: 4 bytes, byte 0 unused, byte 1 major, byte 2 minor, byte 3 build, shown as `major.minor.build` with 2 and 3 digits (2.08.222 is `xx 02 08 DE`). Timeout 100 ms. The other version queries in group `0x82` reply 3 bytes: major, minor, build |
| `0x850F` | `VOLUME` | Select the file system. Timeout 10,000 ms | request: 1 byte, `01` = CONFIG file system (`\EFILive\Config`), `02` = DATA file system (`\EFILive\Scan`, `\EFILive\Tune`); reply: ignored |
| `0x850B` | `FINDFIRST` | Start a folder listing. Timeout 2,500 ms | request: path string (see [Strings](#strings)) `<folder>/*.*`, e.g. `\EFILive\Scan/*.*`; reply: one [directory record](#directory-record) |
| `0x850C` | `FINDNEXT` | Next entry of the same listing. Timeout 2,500 ms | request: none; reply: one directory record. The end of the listing is an [error reply](#error-reply) (code **TBD**, probably `0x0185`) |
| `0x8506` | `OPEN` | Open a file (one at a time). Timeout 10,000 ms | request: string `<path>:<mode>`, mode `r` = read (`w+` = create/write, never use it). Example: `\EFILive\Scan\LOG001.efi:r`; reply: ignored |
| `0x850D` | `SIZE` | File size. Timeout 12,500 ms | request: path string (no mode); reply: **TBD**. Explorer sends `SIZE` but never reads its reply, and HAPI does not call it, so no V8 code shows the layout. A 4-byte little-endian count is the best guess. The size in the [directory record](#directory-record) is what Explorer displays |
| `0x8508` | `READ` | Read the next block of the open file (FTDI devices) | request: 2 bytes, u16 LE byte count (Explorer asks for `16384`); reply: up to that many file bytes. **0 bytes = end of file**. Explorer also stops on any [error reply](#error-reply), for example `0x0189`, so treat that as end of file too. Timeout 2,500 ms |
| `0x8588` | `READ_OFF` | Read at an offset. Explorer uses it only for V3 (WinUSB) devices | request: 6 bytes, u16 LE count (`49152`) then u32 LE file offset; reply: file bytes. Timeout 2,500 ms |
| `0x850A` | `SEEK` | Set the file position of the open file | request: 5 bytes, u32 **big-endian** offset then 1 byte origin: `00` start, `01` current, `02` end. Timeout 2,500 ms. Only needed to resume a copy; Explorer's download path does not call it |
| `0x8511` / `0x8515` | `SPACE` / `GETSETTINGS` | Free space and device settings | `SPACE`: no request, timeout 20,000 ms, reply 16 bytes = four u32 LE (meaning **TBD**). `GETSETTINGS`: no request, timeout 100 ms, reply **TBD**. Not needed for a download |
| `0x8507` | `CLOSE` | Close the open file. Timeout 10,000 ms | request: none; reply: ignored |
| `0x8516` | `DATAMEDIA` | Select internal memory or SD card. Timeout 1,000 ms | request: 1 byte, values **TBD**. Not part of Explorer's download path; probably not needed for an AutoCal |
| `0x8500` / `0x8501` | `PWD` / `CHDIR` | Current / change folder | `PWD`: no request, reply is the path text, timeout 500 ms. `CHDIR`: path string, timeout 10,000 ms. Not used by Explorer's download path: every command carries a full path |

### Strings

- Paths are full paths from the file system root with `\` separators, e.g. `\EFILive\Scan`. Explorer's `FINDFIRST` sends `<folder>/*.*`, with a forward slash before the wildcard. HAPI's own listing sends `\EFILive\Trace\*.xalm`, with a backslash and a file-type wildcard. The device accepts both separators and any wildcard pattern.
- Folders named in the V8 software: `\EFILive\Config` (volume `01`), and `\EFILive\Scan`, `\EFILive\Tune`, `\EFILive\Trace` (volume `02`).
- Explorer and HAPI convert a string with the Windows ANSI code page and send the resulting bytes. All observed EFILive names are ASCII; the Linux tool should send ASCII only.
- 🟠 **TBD** (capture): whether a string payload ends with one `00` byte. Two readings of the same code disagree. One finds the request length equal to the string length, so no `00`; the other finds a length that includes a `00`. Send the string without `00` first. If `FINDFIRST` or `OPEN` then answers with an error (`0x0183`, `0x0184` or `0x0185`), retry once with a `00` appended and keep that form for the session. A trailing `00` is harmless for a path the device terminates itself, so both forms are safe to try.
- The path for `OPEN` and `SIZE` is the folder plus the file name as returned in the directory record. Explorer joins its folder string and the file name with nothing in between, so its folder string ends with a separator. Use `\EFILive\Scan\<name>`.

### Directory record

`FINDFIRST`/`FINDNEXT` reply payload, 124 bytes (Explorer zero-fills and copies at most 124 bytes):

| Offset | Size | Field |
| --- | --- | --- |
| `0x00` | 4 | file size, u32 LE |
| `0x04` | 4 | date and time the entry was last written, u32 LE, FAT/DOS packed format: high 16 bits date (bits 15–9 year − 1980, 8–5 month, 4–0 day), low 16 bits time (15–11 hour, 10–5 minute, 4–0 seconds ÷ 2). The device's clock, no time zone. 🟢 Confirmed 2026-12-19 on firmware 2.07.139: every entry decodes to a valid date, a DTC report decodes to the minute written inside it, and EFILive's controller files to the build date in their text |
| `0x08` | 4 | a number Explorer shows as an extra column; meaning **TBD** |
| `0x0C` | 1 | attributes, FAT style: `0x02` hidden, `0x04` system, `0x10` folder. Explorer skips hidden and system entries, and `.` / `..` |
| `0x0D` | 1 | unused here |
| `0x0E` | 64 | file name, NUL-terminated, 8-bit characters |
| `0x4E` | 18 | text column, NUL-terminated (17 characters fit a VIN); meaning **TBD** |
| `0x60` | 12 | text column, NUL-terminated; meaning **TBD** |
| `0x6C` | 13 | text column, NUL-terminated; meaning **TBD** |

Only size, attributes and name are needed to download files.

🔴 The Linux tool must **never** send these (they change or erase the device):

- every code in group `0x80` (`0x8001`–`0x8084`: firmware erase, flash, reboot, boot block);
- in group `0x85`: `MKDIR 0x8502`, `RMDIR 0x8503`, `RM 0x8504`, `MV 0x8505`, `WRITE 0x8509`, `FLUSH 0x850E`, `FORMAT 0x8510`, `SETDATETIME 0x8512`, `SETSETTINGS 0x8514`, `SETSTATICTIME 0x8519`, `CLRSTATICTIME 0x851A`, `MAKEFOLDERS 0x851B`, `WRITE_OFF 0x8589`;
- any `SET…`, `RESET…`, `CLEAR…`, `LOCK`/`UNLOCK`, `UPG…`, `UPDATEBB…`, licence or crypto command (groups `0x83`, `0x84`).

Other groups, for reference only: `0x81` device/vehicle link, `0x82` identification, `0x83` licensing and security, `0x84` crypto and device settings (time, keypad, LCD), `0x86` black-box logging setup, `0x88`–`0x8C` vehicle pass-through.

## Download sequence

### Connect (what HAPI does every time it opens a device)

1. Open and configure the FTDI device (see [Transport](#transport)), then purge RX and TX.
2. Timeout 1,500 ms: send `SETBCMODE 0x8604` with a 1-byte payload `00` (black-box logging mode off), then purge again. If it fails, HAPI retries once with the short header.
3. Timeout 500 ms: send `PTM_PROTOCOL 0x8800` with a 2-byte payload `00 00` (vehicle pass-through off).
4. Timeout 5,000 ms: send `GETMODEL 0x8201` and expect `ACV2`.
5. `PING_SELF 0x8100` (timeout 5,000 ms) is HAPI's "is it alive" check; it is also where the short-header fallback happens. When HAPI sends it, relative to steps 2–4, is **TBD**.

Steps 2 and 3 change device state, but only back to idle. **TBD** (capture): whether file access works without them. The Linux tool should send them only if the capture shows they are needed.

### Copy one file

What EFILive Explorer does (static analysis, 2026-12-13). `VOLUME` is sent before every path command; the byte is `01` for paths starting `\EFILive\Config` and `02` for `\EFILive\Scan` and `\EFILive\Tune`.

**List a folder**, e.g. `\EFILive\Scan`:

1. `VOLUME 02`
2. `FINDFIRST "\EFILive\Scan/*.*"` → record
3. `FINDNEXT` → record, repeated until an error reply. `0x0185` (file or folder not found) is the expected way for a listing to end. Print the code that ended it: any other code may mean the listing was cut short.
4. Skip records with attribute `0x10` (sub-folder), `0x02` or `0x04`, and the names `.` and `..`

**Copy one file**, e.g. `\EFILive\Scan\LOG001.efi`:

1. `CLOSE` (Explorer always closes first, in case a file is still open. **TBD**: whether this returns "file not open" `0x0188` when nothing is open; the tool should ignore that error here)
2. `VOLUME 02`
3. `OPEN "\EFILive\Scan\LOG001.efi:r"`
4. `VOLUME 02`
5. `SIZE "\EFILive\Scan\LOG001.efi"` → byte count, if its reply has the guessed layout
6. `READ 16384` repeatedly, appending each reply to the PC file, until a reply has **0 bytes** or is an error reply `0x0189`
7. `CLOSE`, sent even when a step above failed

Checks for the Linux tool:

- The copy is complete when `READ` returns 0 bytes or error `0x0189`. Write to a temporary file and rename it when the copy is complete.
- Any other error reply during `READ` means the copy may be incomplete: keep the file, report the error code and exit with a failure.
- Compare the total with `SIZE` and warn on a difference. Until the `SIZE` reply is confirmed by a capture, a difference on its own must not discard a completed copy.

## Errors and timeouts

### Error reply

An error reply has command code `0xFF00` in header bytes 2–3. Its payload:

- long header: bytes 0–1 = the command code that failed, bytes 2–3 = error code;
- short header: bytes 0–1 = error code.

Device error codes the file tool can meet (meanings summarised):

| Range | Meaning |
| --- | --- |
| `0x0100`–`0x010F` | Link and command errors: `0x0103` no CRC, `0x0104` bad CRC, `0x0105` wrong parameter count, `0x0106` parameter out of range, `0x0107`/`0x0108` message too short/long, `0x0109` unknown command group, `0x010A` unknown command action, `0x010B` device locked by user PIN, `0x010C` device busy (logging or flashing), `0x010D` AutoCal not linked to a FlashScan |
| `0x00C1`–`0x00D6` | Firmware internal errors: `0x00C2` sequence error, `0x00D2` resource busy, `0x00D3` internal timeout, `0x00D6` resource not open |
| `0x0180`–`0x019C` | File system: `0x0182` not formatted, `0x0183` invalid folder, `0x0184` invalid name, `0x0185` file or folder not found, `0x0188` file not open, `0x0189` end of file, `0x018C` file locked, `0x018D` access denied, `0x018F` not initialised, `0x0190` SD card removed, `0x0193` read failure, `0x0196` busy |
| `0x0401`–`0x0418` | SD card hardware errors (`0x0402` no card, `0x0407` read error, `0x0408` card timeout) |

`0x0189` (end of file) is probably how a read past the end is reported. **TBD**: confirm whether a short final block or `0x0189` marks the end.

### Timeouts

- HAPI sets the FTDI read timeout per command, clamped to 250–65,535 ms. Values it uses: 5,000 ms for `PING_SELF` and identification, 1,500 ms and 500 ms for setup probes, 250 ms as the floor.
- Its internal read loop polls in 250 ms steps; writes time out after 1,000 ms.
- Recommended for the Linux tool: 5,000 ms per reply, and on a timeout purge both FIFOs (`ftdi_tcioflush`) before sending the next request.
- One request is in flight at a time. HAPI never pipelines requests.

## Open questions

These are the questions the Linux tool's implementer asked, with what the tool does about each. Each answer shows in the tool's frame log, which prints every request and reply frame in hex. The first run on a real device answered most of them: an AutoCal V2 with firmware 2.07.139, on Linux, on 2026-12-19 ([device report](../device-reports/2026-12-19-autocal-v2/README.md)). The tool keeps its fallbacks, because other firmware may answer differently.

| Question | What the tool does | Answer (2026-12-19, firmware 2.07.139) |
| --- | --- | --- |
| Does the firmware check the slot byte, and is `7` right for the first AutoCal? | Sends `7` | 🟢 `7` works. Whether other values are refused is not tested |
| Does the firmware take the 12-byte long header? | Sends the long header; on no usable reply, or a reply that says the frame could not be parsed, retries with the short header | 🟢 Yes, first time, with the 32-bit argument `0`. No fallback |
| Does a path string end with a `00` byte? | Sends no `00`; on error `0x0183`, `0x0184` or `0x0185` retries once with `00` | 🟢 No `00` needed: `FINDFIRST` and `OPEN` worked without it |
| Are the two reset commands HAPI sends on connect needed before file access? | Does not send them | 🟢 Not needed: no `0x010C` (busy) reply |
| What does `SIZE` reply? | Treats a 4-byte little-endian count as a guess and only warns on a difference | 🟢 A 4-byte little-endian byte count. It matched all 46 files |
| Which error code ends a listing? `0x0185` is expected | Treats any error reply as the end and prints the code | 🟢 `0x0185` |
| How is the end of a file signalled: a 0-byte reply, error `0x0189`, or a short final block? | Stops on a 0-byte reply or `0x0189`; any other error is a failure | 🟢 A short final block, then a 0-byte reply. No `0x0189` |
| Does `CLOSE` answer `0x0188` when no file is open? | Ignores any `CLOSE` error | 🟢 No: it answers normally |
| What do the `PING_SELF` state bytes `0x01`, `0x02` and `0xFF` mean? | Prints the byte | 🟠 Open: the byte was `0x00` every time |
| What are the date and time at `0x04`, the number at `0x08`, and the three text columns of the directory record? | Prints the date and time (`efi ls`, MODIFIED); the rest is parsed but not shown | 🟢 `0x04` is a FAT/DOS date and time (see [Directory record](#directory-record)). 🟠 Open: `0x08` was `0` and the text columns empty on every entry |
| Are there folders outside the four known ones, and which volume holds `\EFILive` and `\`? | Requires `--volume` for unknown paths | 🟢 Both volumes have `\` and `\EFILive`. Volume 1 holds `Config`; volume 2 holds `Scan` and `Tune` (with an empty `Tune\Read`). No other folders, and no `Trace` on this device |
| Must an AutoCal be linked to a FlashScan before it will copy files? | Reports the error | 🟢 No `0x010D` on this device. Whether it is linked was not checked |
| What does the device put in the reply's slot byte and 32-bit argument? | Ignores both | 🟠 Slot byte `0x00` in every reply. The argument holds small numbers (0 to 7); their meaning is open |

## Validation plan

1. Analyst records USB traffic (Linux `usbmon` + Wireshark) while EFILive V8 Explorer in the Windows VM copies one file off the owner's AutoCal. The recording confirms or corrects every value above.
2. Implementer's tool lists the same files and downloads the same file; the two copies must match byte for byte (`sha256sum`).
3. A frame log from the Linux tool answers the same questions without the VM: it prints every request and reply frame in hex, so its `PING_SELF`, `GETMODEL`, `GETAPPVER`, `FINDFIRST` and `OPEN` exchanges show which header, slot byte and string form the device accepts. Those are read-only commands.
4. Procedure for the first run (written 2026-12-14; 🟢 done on 2026-12-19, see the [device report](../device-reports/2026-12-19-autocal-v2/README.md)). Install the udev rule from `cli/70-autocal-v2.rules` (needs `sudo`). Plug the AutoCal into the laptop without passing it through to the Windows VM. Then run, in this order from the root of the EFI Libre checkout, each with `--verbose --log <file>`:

```bash
uv run --directory cli efi --verbose --log /tmp/efi-info.log info
```

```bash
uv run --directory cli efi --verbose --log /tmp/efi-ls.log ls '\EFILive\Scan'
```

```bash
uv run --directory cli efi --verbose --log /tmp/efi-get.log get '\EFILive\Scan\<name from ls>' /tmp/<name from ls>
```

Copy each answer from the logs into this document, and close the matching row of [Open questions](#open-questions).
