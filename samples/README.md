# Sample `.ctz` tune files

Written 2026-12-14. Five EFILive tune files (`.ctz`), downloaded from public forum posts to look at real files of the kind an AutoCal stores in `\EFILive\Tune`. They are third-party files. `.gitignore` keeps `*.ctz` out of git everywhere except this folder.

They are **data only**: never flash them to a vehicle (see [DISCLAIMER.md](../DISCLAIMER.md)). EFILibre copies `.ctz` files byte for byte and never decodes them; the notes below come from looking at these files, not from EFILive's software.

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

- They start with the same 16-bit words `08 00 03 00`, then a word that is `1` (or `4` in the Ram file), then a small number that differs per file.
- From offset `0x3f8` there's plain text in INI style: `[SOURCE]`, `[VEHICLE]`, `[SEGMENTS]`, `[SECURITY]`, `[INFO]`, each with a count after the name (`[SOURCE],14`). It holds the VIN, ECU OS and segment numbers, lock flags and the created and modified dates.
- After that comes the body: close to 8 bits per byte, not readable. It looks compressed rather than encrypted (see below).
- Tunes edited in V7.5 end with a plain-text edit log, one "`<table>`, modified." line per change, next to the software version.

## Compressed or encrypted?

Checked 2026-12-14 on the five files above, from the outside only: byte statistics and standard decompressors, no EFILive software.

The test is a chi-square over 1 MB from the middle of each file: how evenly the 256 byte values are spread. Encrypted data with a strong cipher is even and scores near 255. Compressed data isn't, and scores higher. Known samples first, then the tunes:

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

- 🟢 **Not strongly encrypted:** every tune body scores well above 255, in the range of compressed data.
- 🔴 **Not a standard compression format:** no zlib, gzip, bzip2, xz, LZMA or zip stream decodes from the body. The gzip magic bytes (`1f 8b`) appear about as often as in random data of the same size (35 to 54 times in the GMC and Ram files, 42 to 54 expected), and the few raw-deflate hits in the first 8 KB give under 420 bytes each: chance matches, as random data gives too.
- 🟠 **Unknown:** whether a light scrambling layer sits on top of the compression. A simple XOR or byte substitution keeps the uneven spread, so this test can't see it. Locked tunes (the `Read` and `Modify` flags in `[SECURITY]`) may be protected that way. What the flags mean isn't known.

Going further means reverse-engineering EFILive's tune format. That is out of scope: EFILibre copies `.ctz` files byte for byte and never decodes them ([the spec's Scope](../docs/autocal-v2-file-transfer-spec.md#scope)), and for locked tunes it would mean getting round the tuner's protection.

## Use in EFILibre

- 🟢 Realistic test files: real sizes (0.5 to 3.6 MB) and real headers, for checking that a `get` writes the whole file and for any future file-type check.
- 🔴 Not a substitute for the real test: comparing `efi get` with EFILive Explorer's copy of the same file from your own AutoCal ([readme/status.md](../readme/status.md)).
