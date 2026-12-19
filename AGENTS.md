# Agent instructions

EFI Libre: free Linux/macOS tools for owners of EFILive devices (FlashScan, AutoCal). Today it is one read-only CLI that lists and downloads files from an AutoCal V2 over USB. See `README.md`.

## Layout

| Path | What it is | Side |
| --- | --- | --- |
| `cli/` | `efi` Python CLI (uv, pyusb, pytest) | 🟢 implementer |
| `app/` | EFI Libre Flutter app for the web (WebUSB) and Android: Dart port of the CLI core in `lib/src/core/` | 🟢 implementer |
| `install.bash` | End-user installer (install, update, uninstall), published with each release | 🟢 implementer |
| `.github/` | CI and release workflows; `scripts/next-version.bash` works out the next `vX.Y.Z` | 🟢 implementer |
| `docs/autocal-v2-file-transfer-spec.md` | Interface spec: the only bridge between the two sides | 🟢 both |
| `docs/EFILive-FlashScan-V2-Serial-Protocol.pdf` | EFILive's public dyno serial protocol; local copy only, git-ignored (EFILive's copyright) | 🟢 both |
| `device-reports/` | Runs against real devices: public frame logs and manifests; copied files in each run's git-ignored `private/` | 🟢 both |
| `readme/` | Pages for people: `status.md`, `development.md`, `how-it-works.md`, `cli-design.md` (for developers), `efilive-software.md`, `windows-vm.md` | 🟢 both |
| `tools/` | Bash scripts for a Windows 11 VM running EFILive V8, plus USB passthrough | 🟠 analyst |
| `re/` | Extracted EFILive V8 files, Ghidra projects, decompiler output, notes | 🔴 analyst only |

## Clean-room rules

These rules protect the project's licence and its users. Breaking them is worse than not doing the task.

- 🔴 Never read anything under `re/` when working on `cli/`, and never copy anything from `re/` into `cli/`, `docs/` or any other published file.
- 🔴 Never publish, commit or upload `re/` or EFILive binaries (installer, `.exe`, `.dll`, `.efw`). They are EFILive's copyrighted software.
- 🟢 Facts found by analysis (byte layouts, command codes, timings) reach the implementer only by being written into the spec, in your own words. No decompiled code or copied EFILive text.
- 🟠 If the CLI needs a fact the spec does not have, add it to the spec's open questions (**TBD**) instead of looking it up in `re/`.

## Device safety

The CLI is read-only on purpose. A wrong frame can brick a device the owner paid for.

- 🔴 Never add or send firmware, flash, erase, write, delete, format, licensing or settings commands. The allow-list in `build_request()` in `cli/src/efi/protocol.py` is the CLI's single gate, and `buildRequest()` in `app/lib/src/core/protocol.dart` is the app's; keep it that way, keep the two identical, and keep their tests. The app's platform code (`app/lib/src/usb/`, `UsbBridge.kt`) only moves bytes and must never build frames.
- 🔴 Never run commands against real hardware unless the user asks. Use `--dry-run` or the offline tests.

## Commands

```bash
uv sync --directory cli                 # set up
uv run --directory cli pytest -v        # offline tests, no hardware
uv run --directory cli efi --dry-run info
(cd app && flutter test)                # app tests, no hardware
(cd app && flutter run -d chrome)       # web app locally
```

Branches: work lands on `staging` (default). Merging `staging` into `main` publishes a GitHub Release (`v1.0.4` first, then the patch number + 1 each time); see `readme/development.md`.

## Conventions

- Scripts: bash first, then TypeScript, then Python (the CLI is Python already). Scripts log to a timestamped file next to themselves and end with a 🟢 SUCCESS or 🔴 FAILED banner, like the ones in `tools/`.
- Output and docs use the emoji set 🌱 start, 🟢 ok, 🟠 warn, 🔴 error, 🪵 detail.
- Docs give paths relative to the repo root, and commands run from the repo root. Never commit a path from your own machine (`/home/...`).
- New code is AGPL-3.0-or-later (see `LICENSE`). Do not add dependencies whose licence is incompatible with it.
