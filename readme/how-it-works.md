# How the AutoCal V2 talks to a computer

Written 2026-12-14. This is a plain-language overview. The exact byte layouts, codes and timeouts are in the spec, which wins wherever the two differ:

```
docs/autocal-v2-file-transfer-spec.md
```

## The USB side

- The AutoCal V2 is a standard FTDI FT245R USB chip with EFILive's product ID, `0403:e4a3`. There is no EFILive kernel driver: Windows uses FTDI's stock driver, and Linux uses `libusb`.
- The chip is a plain byte pipe (a FIFO). There is no baud rate and no serial settings. The host writes request bytes and reads reply bytes.
- The Windows software sets a 2 ms latency timer and 8 KB transfer buffers, and clears both directions before it starts.

## How the Windows software is built

- Only one program, `EFILive_Hapi.exe` (the "EFILive Control Panel"), opens the device.
- Explorer, Scan and Tune, and the other V8 programs, send their requests to HAPI through shared memory, and HAPI passes them on to the device.
- The `efi` tool replaces only HAPI's device side. It talks to the device directly.

## Messages

- Every exchange is one request, then one reply. The host never sends a second request before the reply arrives.
- A request starts with `01 54` ("T"), and a reply with `01 52` ("R"). Then come a 16-bit command code, a device slot byte, a 32-bit argument (always 0 here), the payload length, the payload, and a CRC-16/ARC checksum.
- Command codes are grouped. `0x82xx` identifies the device, `0x85xx` is the file system, and `0x80xx` is firmware (never sent by this tool).
- When something goes wrong, the device replies with command `0xFF00` and a 16-bit error code. For example, `0x0185` means not found and `0x0189` means end of file.

Example, asking the device for its model (the device answers `ACV2`):

```text
01 54 01 82 07 00 00 00 00 00 00 00 81 77
```

## Listing and copying files

The device has two file systems. Volume 1 holds `\EFILive\Config`, and volume 2 holds `\EFILive\Scan`, `\EFILive\Tune` and `\EFILive\Trace`. Explorer selects the volume before every command that carries a path.

To list a folder:

1. Select volume 2.
2. Send "find first" for `\EFILive\Scan/*.*`. The reply is one 124-byte record holding the size, date, attributes and name.
3. Send "find next" until the device replies with an error. The error marks the end of the list.

To copy a file:

1. Close any open file.
2. Select the volume, open the file read-only (`<path>:r`), and ask for its size.
3. Read 16 KB blocks until a reply has 0 bytes or reports end of file.
4. Close the file.

## Checked on a real device

All of the above comes from reading the Windows software. On 2026-12-19 it was checked on a real AutoCal V2 (firmware 2.07.139) plugged into a Linux laptop, and it worked as described: slot byte `7`, the long header, paths without a `00` byte, a 4-byte size reply, and `0x0185` at the end of a listing. All 46 files on the device were copied. See the [device report](../device-reports/2026-12-19-autocal-v2/README.md).

The spec's "Open questions" table lists what is still open, such as the meaning of the extra number and text columns in a directory entry. (The entry's date and time turned out to be the standard DOS format, and `efi ls` shows it.) Either the `efi` tool's frame log (`--verbose --log <file>`) or a USB capture of the Windows software answers them (see [windows-vm.md](windows-vm.md)).

## How the protocol was found

The tool is written clean-room, under the rules in `AGENTS.md`:

1. An analyst unpacked the EFILive V8.4.94 installer and studied `EFILive_Hapi.exe` and `EFILive_Explorer.exe` with Ghidra, in a private workspace that is never published.
2. The analyst wrote only facts into the spec, in their own words: byte layouts, codes, timeouts and the order of commands.
3. The `efi` tool was written from the spec alone.

The device firmware could not help. The `.efw` files are encrypted (see [efilive-software.md](efilive-software.md)).
