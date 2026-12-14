# Sample `.ctz` tune files

Written 2026-12-14. Five EFILive tune files (`.ctz`), downloaded from public forum posts to look at real files of the kind an AutoCal stores in `\EFILive\Tune`. They are third-party files. `.gitignore` keeps `*.ctz` out of git everywhere except this folder.

They are **data only**: never flash them to a vehicle (see [DISCLAIMER.md](../DISCLAIMER.md)). EFI Libre copies `.ctz` files byte for byte and never decodes them; the notes below come from looking at these files, not from EFILive's software.

VINs and FlashScan serials are cut short in this README (`…`). The files themselves hold them in full, as their owners posted them.

## Files

| | File (original name) | Vehicle, from the file's VIN | ECU (`Stream`, `OS`) | Size | Source |
| --- | --- | --- | --- | --- | --- |
| 🟢 | `1998-pontiac-firebird-ls1-sd-autove.ctz` (`20151126aSDAutoVE.ctz`) | 1998 Pontiac Firebird (`2G2FV22G8W…`) | `LS1B`, `02020005` | 482,208 | [EFILive forum: Read HPTuners Tune with EFILive. 2 Bar](https://forum.efilive.com/archive/index.php/t-26055.html), [attachment 19043](https://forum.efilive.com/attachment.php?attachmentid=19043&d=1448554009) |
| 🟠 | `2016-ram-3500-cummins-as69rc-fturbo-csp4.ctz` (`1318 RAM AS69RC FTurbo CSP4.ctz`) | 2016 Ram 3500, Cummins 6.7 L (`3C63RRHL1G…`) | `CME`, `52180100` | 3,559,527 | Not recorded |
| 🟢 | `2014-gmc-hd-e78-stock.ctz` (`HD Stock.ctz`) | 2014 GMC (`1GT120CGXE…`) | `E78`, `12657063` | 2,786,528 | [EFILive forum: Corrupted files?](https://forum.efilive.com/showthread.php?27850-Corrupted-files) |
| 🟢 | `2014-gmc-hd-e78-m5.ctz` (`m5.ctz`) | same truck | `E78`, `12657063` | 2,792,593 | same thread |
| 🟠 | `2014-gmc-hd-e78-m10.ctz` (`m10.ctz`) | same truck | `E78`, `12657063` | 2,793,732 | same thread |

SHA-256:

```text
a5877b3c43caf9730ff76edbc3893d2743866a2860126695026953d08d8377e3  1998-pontiac-firebird-ls1-sd-autove.ctz
48141c4aa83ec192001ab0af2446a09831c1051195b39911175ca50c83ee560f  2016-ram-3500-cummins-as69rc-fturbo-csp4.ctz
b9f7c00eacb5b0b568b923c96fa211737a69a9c7528b056b362bc4dd93fa594d  2014-gmc-hd-e78-stock.ctz
2576dadcd00be2a4fe3f7377194159a855f8df511026f85099af9d9c09c24ac9  2014-gmc-hd-e78-m5.ctz
39cb06fc1cbea694e0996d2b44f16e3abca267184d811a306fb8ce21bd8d63a6  2014-gmc-hd-e78-m10.ctz
```

Check them with `sha256sum -c` after pasting the block into a file.

## Each file

### 1998 Pontiac Firebird, LS1, speed density

- 🟢 A tuned LS1 file, posted in 2015 in a thread about reading an HP Tuners tune with EFILive on a 2-bar (speed density) setup. "SDAutoVE" in the name is the tuner's: speed density, auto VE.
- `Binary=Legacy`: made from an older file, not read from a car with V8. `Read=1`, `Modify=1` (not locked).
- Created 2015-11-10, modified 2015-11-26.
- Ends with a readable edit log: 115 "`<table>`, modified." lines, written by EFILive V7.5.7.296 and V7.5.7.297.
- Smallest file, and the only one whose data isn't close to 8 bits per byte everywhere (lowest 64 KB block 5.8 bits per byte).

### 2016 Ram 3500, Cummins, AS69RC

- 🟠 Where it was downloaded from isn't recorded. "1318" in the name is the 2013 to 2018 Ram range; the VIN says 2016. AS69RC is the Aisin 6-speed automatic. "FTurbo" and "CSP4" are the tuner's words and aren't explained anywhere I found.
- `Binary=BIN`, `FullFlashOnly=1`, `Read=0`, `Modify=0`. The `Remote` and `Master` fields hold a 12-digit ID (`0050010…`), while the other files have `0` there.
- Created 2023-07-10, modified 2024-04-15. The newest file here, and the only one with header word 2 = `4` (the others have `1`).
- No edit log at the end.

### 2014 GMC HD, E78: stock, m5 and m10

All three come from one owner's 2017 thread on the EFILive forum, read with the same FlashScan V2 (`Device=FSV2`, serial `0036…`, software V8.02.05.316, firmware V2.07.113). Same truck (VIN `1GT120CGXE…`) and same ECU: `E78`, OS `12657063`, boot block `12647136`, 11 segments. "HD" is only the file name; the thread doesn't name the model.

What the thread says happened: after a PC restart, the owner's newest tunes wouldn't open ("unknown bin file format"). EFILive's developer found that `m10` showed "Invalid Floating Point Value", caused by EFILive's E78 calibration definitions, and posted fixed definitions. A fresh read from the truck then also gave "bad file format".

- 🟢 **stock** (`HD Stock.ctz`): the stock read, created and modified 2017-04-02. No edit log.
- 🟢 **m5** (`m5.ctz`): a modified tune that still opened. Modified 2017-08-06. Edit log: 11 lines, V7.5.10.323 (cam position, torque limit tables and others).
- 🟠 **m10** (`m10.ctz`): the tune that wouldn't open. Modified 2017-08-09. Edit log: 28 lines, V7.5.10.323. The thread puts the fault in EFILive's definitions, not the file, so it probably opens in current software. Not checked.
- 🔴 **Left out:** `BadFileFormat.ctz` (3,157,015 bytes, SHA-256 `8d19de49…6103e4`), from the same thread. It's the copy EFILive saved by itself when a read from the truck failed. Three signs it's broken, compared with the stock file from the same truck:
  - its `VIN` field is 17 bytes of garbage instead of a VIN;
  - `Checksum=2` where the others have `1`;
  - the 32-bit value at offset `0x18` is exactly `0x300000` (3 MiB), where every good file has a number a little under its file size (0.6 to 6.5 % under).

  Its segment list and OS match the stock file, so the header was written, and the bad part is the data.

## What these files have in common

Seen in these files only:

- They start with a 1,024-byte (`0x000..0x3ff`) header, mostly zeros: `08 00 03 00`, a format word (`1`, or `4` in the Ram file), a small integer, `03 00 01 01`, then three little-endian 32-bit values:
  - `0x10`: INI metadata length in bytes (`679` Firebird, `1,027` GMC, `944` Ram).
  - `0x14`: count of 4 KB ECU blocks (`128` = 512 KB for LS1B, `768` = 3 MB for E78, `1,026` = 4 MB + 8 KB for Ram CME).
  - `0x18`: tune payload length in bytes (`450,936`, `2,775,241` / `2,775,375` / `2,772,593`, `3,545,227`).
- At `0x3f8` is `.CXZ` followed by 4 bytes that differ on every save (even between the three GMC files).
- From `0x400` there's plain text in INI style: `[SOURCE]`, `[VEHICLE]`, `[SEGMENTS]`, `[SECURITY]`, `[INFO]`, each with a line count after the name (`[SOURCE],14`). It holds the VIN, ECU OS and segment numbers, lock flags and the created and modified dates.
- Straight after the INI are `12 × block count` scrambled bytes (`1,536` Firebird, `9,216` GMC, `12,312` Ram) — likely a per-block index table (not decoded), followed by the `0x18`-length tune payload, then a 20-byte footer.
- Tunes edited in V7.5 end with a plain-text edit log after the footer, one "`<table>`, modified." line per change, next to the software version.

## Compressed or encrypted?

Checked 2026-12-14 against EFILive's public documentation and the five files above, from the outside only (byte statistics, standard decompressors and comparing the three GMC files against each other; no EFILive software).

**Short answer: both** — per-block custom compression wrapped in a lightweight XOR cipher (for standard `.ctz` files).

### What EFILive's public docs say

- `.ctz` stands for **calibration tune zipped** ([EFILive KB: Tune File Formats](https://service.efilive.com/kb/articles/tune-file-formats)); `.coz` is calibration only zipped.
- Standard `.ctz` files are described as encrypted with EFILive proprietary routines ([Bin Mapping](https://service.efilive.com/news/posts/bin-mapping), [FlashScan](https://www.efilive.com/flashscan)); [EFILive Error Codes](https://content.efilive.com/documents/EFILive%20Error%20Codes.pdf) lists both `$039A Data Decompress Failed` and `$039B Data Decryption Failed`.
- Since April 2021 (V8.3.5), EFILive offers an **optional stronger encryption** carried out on board a FlashScan V3 ([Tune File Encryption](https://service.efilive.com/news/posts/tune-file-encryption-2)); those files cannot be re-opened in V7/V8 and begin with `$76336372` (`v3cr`, error `$0B01`). **None of the five sample files use V3 hardware encryption** — even the 2024 locked Ram file uses the standard `.ctz` container.

### What the bytes show

First, a chi-square test over 1 MB from the middle of each file checks how evenly the 256 byte values are spread. Strong modern ciphers are flat and score near 255; compressed data (and compressed data under a simple XOR) is uneven and scores higher:

| | Data | Chi-square |
| --- | --- | --- |
| 🪵 | Random bytes (`/dev/urandom`) | 243 |
| 🪵 | The gzip file below, encrypted with AES-256-CTR | 256 |
| 🪵 | gzip -9 of 12 MB of text and documentation | 979 |
| 🟠 | `2016-ram-3500-cummins-as69rc-fturbo-csp4.ctz` | 619 |
| 🟠 | `2014-gmc-hd-e78-m10.ctz` | 697 |
| 🟠 | `2014-gmc-hd-e78-m5.ctz` | 894 |
| 🟠 | `2014-gmc-hd-e78-stock.ctz` | 1,448 |
| 🪵 | `1998-pontiac-firebird-ls1-sd-autove.ctz` | 21,439 (the file is only 482 KB, so this is its second half, plain-text edit log included: it doesn't count) |

- 🟢 **Not strongly encrypted:** every tune body scores well above 255, matching the absence of `v3cr` hardware encryption.
- 🔴 **Not a standard compression format:** no zlib, gzip, bzip2, xz, LZMA or zip stream decodes from the body. The gzip magic bytes (`1f 8b`) appear about as often as in random data of the same size (35 to 54 times in the GMC and Ram files, 42 to 54 expected).
- 🟢 **Light XOR layer confirmed across all five files:** XORing the three GMC files (`stock`, `m5`, `m10`) against each other cancels identical ECU regions and exposes a per-block XOR cipher made of two parts:
  1. a **shared 1,024-byte repeating pad** (present in all five files, from the 2015 Firebird to the 2024 locked Ram);
  2. a **per-block linear byte ramp** that resets at each block boundary and changes on every save.

  Even in the raw ciphertext without any key, exact byte matches at lag 1,024 jump far above random (39 per 10,000):

  | | File | Matches per 10,000 at lag 1,024 |
  | --- | --- | --- |
  | 🪵 | Random bytes | 39 |
  | 🟢 | `1998-pontiac-firebird-ls1-sd-autove.ctz` | 289 |
  | 🟢 | `2014-gmc-hd-e78-stock.ctz` | 668 |
  | 🟢 | `2016-ram-3500-cummins-as69rc-fturbo-csp4.ctz` | 677 |

- 🟢 **Real ECU bytes underneath:** removing those two XOR layers on blocks of `2014-gmc-hd-e78-stock.ctz` yields raw PowerPC (MPC5566) machine code in full 4,096-byte blocks and intact ASCII strings (the truck's VIN and segment part number `12658424`, matching `S02`) alongside short run markers in shorter blocks.
- 🟠 **Per-block custom compression (inferred):** block lengths vary up to 4,096 bytes, and the edited GMC files shift payload length by `+134` bytes (`m5`) and `−2,648` bytes (`m10`) while still aligning across over 90 % of the payload. Exact decompression rules weren't worked out.

### Stopping here

What isn't decoded, and won't be: the `12 × block count` block table (assumed), how the 1,024-byte pad and per-block slopes are derived, and the exact decompression rules. Going further would mean building a `.ctz` decoder that strips tuner protection from locked files (`Read=0`, `Modify=0`). That is out of scope: EFI Libre copies `.ctz` files byte for byte and never decodes them ([the spec's Scope](../docs/autocal-v2-file-transfer-spec.md#scope)).

## Use in EFI Libre

- 🟢 Realistic test files: real sizes (0.5 to 3.6 MB) and real headers, for checking that a `get` writes the whole file and for any future file-type check.
- 🔴 Not a substitute for the real test: comparing `efi get` with EFILive Explorer's copy of the same file from your own AutoCal ([readme/status.md](../readme/status.md)).
