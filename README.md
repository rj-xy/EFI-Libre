# EFILibre

EFILibre is a free, open-source complement to a very small part of the EFILive software suite, for Linux and macOS users who own an EFILive device. Today it is one read-only command line tool, `efi`, that lists and downloads the files stored on an AutoCal V2 over USB. It is a stop-gap, not a replacement for the official Windows software: it cannot tune, flash, log or change any device setting. EFILibre is an independent project, not made or endorsed by EFILive Limited.

## The tool

`efi` is a read-only command line tool. Over USB it identifies an AutoCal V2, lists the folders in its memory and copies files off it byte for byte.

- `info`: says whether the device answers, and prints its model and firmware version.
- `ls '<folder>'`: lists one folder with type, attributes, size and name.
- `get '<path>' <file>`: downloads one file.

It cannot change the device. Only ten read-only commands can be sent, that check sits in one function with its own tests, and a file is only ever opened in read mode.

## Requirements and setup

Tested on Linux only. It should also run on macOS with libusb installed, but that has not been tried.

It needs Python 3.11 or later, [uv](https://docs.astral.sh/uv/), and the `libusb-1.0` runtime library. `pyusb` is pure Python, so no compiler or development headers are needed.

Run every command below from the root of your EFILibre checkout.

1. Install the dependencies:

```bash
uv sync --directory cli
```

2. On Linux, install the udev rule once, so that a normal account can open the device without `sudo`. Unplug and replug the AutoCal afterwards:

```bash
sudo install -m 0644 cli/70-autocal-v2.rules /etc/udev/rules.d/70-autocal-v2.rules && sudo udevadm control --reload-rules && sudo udevadm trigger
```

The AutoCal must be plugged into the computer that runs the tool, not passed through to a virtual machine.

## Use

Check the device and print its model and firmware version:

```bash
uv run --directory cli efi info
```

List a folder:

```bash
uv run --directory cli efi ls '\EFILive\Scan'
```

Download a file:

```bash
uv run --directory cli efi get '\EFILive\Scan\LOG001.efi' /tmp/LOG001.efi
```

Quote the backslashes in device paths. `--dry-run` prints the exact frames a command would send without opening USB, and `--verbose --log <file>` records every frame sent and received. Every option is described in `cli/README.md`.

## Status

As of 2026-12-14 the tool is complete, passes 283 offline tests, and has never been run against a real AutoCal.

- 🟢 The protocol comes from static analysis of EFILive V8.4.94. The frames the tool sends match the ones the Windows software builds.
- 🟠 Not yet confirmed on a device: the device slot byte, the header length the firmware expects, whether path strings end in a `00` byte, and the reply of the size query. The tool tries the likely form first and falls back where it can. Its frame log shows which form the device accepted.
- 🟠 No download has yet been compared byte for byte with a copy made by the Windows software.
- 🟠 The AutoCal's firmware is assumed to be 2.08.222, the version EFILive V8.4.94 ships. It has not been read off the device yet; `efi info` prints it.

### Next steps

1. Install the udev rule (see [Requirements and setup](#requirements-and-setup)).
2. Plug the AutoCal into the computer, not into the Windows VM.
3. Run `info`, then `ls '\EFILive\Scan'`, then `get`, each with `--verbose --log <file>`. Copy what the logs show into the "Open questions" table of `docs/autocal-v2-file-transfer-spec.md`. The exact commands are in its "Validation plan".
4. Copy the same file with EFILive Explorer in the Windows VM ([readme/windows-vm.md](readme/windows-vm.md)) and check that both copies have the same `sha256sum`.

## Documentation

- `docs/autocal-v2-file-transfer-spec.md`: the interface specification, the only bridge between the analysis and the code.
- `cli/README.md`: setup, every option, troubleshooting and the device error codes.
- [readme/cli-design.md](readme/cli-design.md): for developers. How the code is layered, the USB details a maintainer must not break, fallbacks, exit codes, how the offline tests work, and known limits.
- `AGENTS.md`: layout, clean-room rules and device safety rules for contributors and coding agents.
- [readme/how-it-works.md](readme/how-it-works.md): plain-language overview of the USB protocol, how listing and copying work, what is still unconfirmed, and how the protocol was found.
- [readme/efilive-software.md](readme/efilive-software.md): what is in the EFILive V8.4.94 install: the installer's identity and hash, the programs that matter, the firmware versions shipped and the drivers.
- [readme/windows-vm.md](readme/windows-vm.md): the Windows 11 VM running EFILive V8, passing the AutoCal through to it, and recording USB traffic to check the tool.

## Development

The tool is written clean-room. One side studies the EFILive software and writes facts into the specification; the other writes the code from the specification alone. `re/`, the analyst's workspace, is never published.

```bash
uv run --directory cli pytest -v
```

### Repository layout

| Path | What is in it |
| --- | --- |
| `cli/` | The `efi` tool: Python package in `src/efi/`, offline tests in `tests/`, the udev rule `70-autocal-v2.rules`, and `README.md` with every option |
| `docs/` | `autocal-v2-file-transfer-spec.md`, the interface specification the tool is written from |
| `readme/` | Background reading: how the protocol works, how the tool is built, what is in the EFILive install, and the Windows VM |
| `tools/` | Bash scripts that build a Windows 11 VM running EFILive V8, pass the AutoCal through to it, and drive it (screenshots, clicks, keys) for USB captures |
| `AGENTS.md` | Clean-room and device safety rules for contributors and coding agents (`CLAUDE.md` points to it) |
| `LICENSE` | AGPL-3.0-or-later |
| `re/` | 🔴 The analyst's private workspace. Git ignores it, and it is never published |

### TODO

- [ ] GitHub Actions workflow that builds the CLI and runs the offline tests (`uv sync`, `pytest`) on every push and pull request.
- [ ] GitHub Actions workflow that creates a release (tag, built package, release notes).
- [ ] An "Install" section in this README with a one-line bash command that installs, updates or uninstalls `efi`.

## EFILive Products

[Official Products page](https://www.efilive.com/products)

- FlashScan [V3](https://www.efilive.com/flashscan), V2, V1
- AutoCal [V3](https://www.efilive.com/autocal), V2

## EFILive software versions

[Official downloads page](https://www.efilive.com/download-efilive)

- FlashScan V3
- AutoCal V3
- FlashScan V2/HD
- AutoCal V2/HD
- FlashScan V1

## EFILive Documentation

[Official Documentation page](https://www.efilive.com/documentation)

## Licence

EFILibre is licensed under the [GNU Affero General Public License v3.0 or later](LICENSE) (`AGPL-3.0-or-later`). If you share a modified version, or run one as a network service, you must make its source code available under the same licence.

EFILive software, firmware and documentation are copyrighted by EFILive Limited and are not part of EFILibre or covered by this licence.
