# AutoCal V2 on Linux, 2026-12-19

The first run of EFI Libre against a real AutoCal V2: a friend of the project plugged his own AutoCal into his Linux laptop and copied every file off it with the `efi` CLI.

- 🟢 **Result:** all 46 files on the device copied, 689,795 bytes, 0 failed. Every downloaded size matches the size in the listing, and two full copies made one after the other are identical.
- **Software:** EFI Libre at commit `dc11a52` (v1.0.6), run from a checkout with Python 3.13.
- **Device:** model `ACV2`, firmware **2.07.139** (not the 2.08.222 the spec was written against).
- **Time:** 10:55 to 10:59 AEST.

## What was on the device

| Volume | Folder | Files |
| --- | --- | --- |
| 1 | `\EFILive\Config` | 45: `.obj`, `.bix` and `.pmm` files, plus `Options.txt` |
| 2 | `\EFILive\Scan` | 1: a DTC report (`DTC_0023.txt`) |
| 2 | `\EFILive\Tune`, `\EFILive\Tune\Read` | none |

There is no `\EFILive\Trace` folder on this device. The full list with sizes and SHA-256 is in [manifest.tsv](manifest.tsv).

## What the frame logs show

| Question from the spec | Answer on firmware 2.07.139 |
| --- | --- |
| Slot byte `7` | 🟢 Works: the first `PING_SELF` answered |
| 12-byte long header | 🟢 Works first time; no fallback to the short header |
| `00` at the end of path strings | 🟢 Not needed: `FINDFIRST` and `OPEN` worked without it, and nothing fell back |
| The two reset commands HAPI sends on connect | 🟢 Not needed: no `0x010C` (busy) reply |
| `SIZE` reply | 🟢 A 4-byte little-endian byte count; it matched every file |
| End of a listing | 🟢 Error reply `0x0185`, as expected |
| End of a file | 🟢 A 0-byte `READ` reply after a short last block, on all 46 files. No `0x0189`, and no error reply during any download |
| `CLOSE` with no file open | 🟢 Answers normally, no `0x0188` |
| `PING_SELF` state byte | `0x00` every time |
| Reply slot byte and 32-bit argument | Slot byte `0x00` in every reply; the argument holds small numbers (0 to 7) whose meaning is still open |
| Directory record date and time | 🟢 FAT/DOS packed at offset `0x04`: every entry decodes to a valid date; the DTC report's matches the time inside it, and EFILive's controller files match their build date. The number at `0x08` is `0` and the text columns are empty on every entry |
| Volumes | Volume 1 holds `\EFILive\Config`; volume 2 holds `\EFILive\Scan` and `\EFILive\Tune` |

## Files

- [logs/info.log](logs/info.log): `efi info` frames (model and firmware).
- [logs/ls.log](logs/ls.log): every listing on both volumes.
- [logs/copy-run.txt](logs/copy-run.txt): one line per file, listed size against downloaded size.
- [manifest.tsv](manifest.tsv), [SHA256SUMS](SHA256SUMS): paths, sizes and hashes of the copied files.
- `private/` (git-ignored, local only): the copied files, the `get` frame log (it carries their bytes) and the original zip. The DTC report holds the car's VIN, and the Config files are EFILive's.
