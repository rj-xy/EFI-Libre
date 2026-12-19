# Device reports

Runs of EFI Libre against a real device, one folder per run: what was used, what worked, and the frame logs. They are the evidence behind the "Open questions" answers in `docs/autocal-v2-file-transfer-spec.md`.

| Run | Device and firmware | Result |
| --- | --- | --- |
| [2026-12-19-autocal-v2](2026-12-19-autocal-v2/README.md) | AutoCal V2, firmware 2.07.139, on a Linux laptop | 🟢 46 of 46 files copied, sizes and hashes match |

## What goes in a report

- 🟢 Public: a `README.md`, the `info` and `ls` frame logs, the copy summary, `manifest.tsv` (paths, sizes, SHA-256) and `SHA256SUMS`.
- 🔴 Never committed, kept under the run's `private/` folder (git-ignored): the files copied off the device, and any log that carries their bytes (the `get` frame log). They are the owner's data, can hold a VIN, and the files under `\EFILive\Config` are EFILive's.
- 🔴 No names, device serial numbers or VINs anywhere in the public part.
