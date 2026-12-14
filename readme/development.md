# Development

Written 2026-12-14 for contributors. How to run `efi` from a checkout, test it, release it, and where things live. Every command runs from the root of the EFI Libre checkout. Read `AGENTS.md` first: it has the clean-room and device safety rules every change must follow.

## Clean-room

The tool is written clean-room. One side studies the EFILive software and writes facts into the specification (`docs/autocal-v2-file-transfer-spec.md`); the other writes the code from the specification alone. `re/`, the analyst's workspace, is never published.

## Run from a checkout

Needs Python 3.11 or later, [uv](https://docs.astral.sh/uv/) and the `libusb-1.0` runtime library. `pyusb` is pure Python, so no compiler or development headers are needed.

1. Install the dependencies:

   ```bash
   uv sync --directory cli
   ```

2. On Linux, install the udev rule once, then unplug and replug the AutoCal:

   ```bash
   sudo install -m 0644 cli/70-autocal-v2.rules /etc/udev/rules.d/70-autocal-v2.rules && sudo udevadm control --reload-rules && sudo udevadm trigger
   ```

3. Run the tool from the checkout:

   ```bash
   uv run --directory cli efi --dry-run info
   ```

## Tests

The tests run offline against a fake device and mock USB endpoints; no hardware is opened:

```bash
uv run --directory cli pytest -v
```

## Continuous integration and releases

- 🟢 `.github/workflows/ci.yml` runs the tests on Python 3.11 to 3.14, builds the package and installs the wheel, on every push (except to `main`) and every pull request.
- 🟢 `.github/workflows/release.yml` runs on every push to `main`: it runs CI, then publishes a GitHub Release with the wheel, the sdist, `install.bash`, the udev rule and the Android APK, and deploys the web app to GitHub Pages. The app side is described in [app.md](app.md).
- 🟢 Branches: work lands on `staging` (the default branch). Merging `staging` into `main` publishes a release.
- 🟢 Versions: the first release is `v1.0.4` (GitHub keeps tags v1.0.0 to v1.0.3 reserved: the repo uses immutable releases, so a tag name can never be reused), and each release after it raises the last number by one (`v1.0.5`, `v1.0.6`, …). `.github/scripts/next-version.bash` works this out from the git tags. To start a new series, raise `version` in `cli/pyproject.toml` (for example to `1.1.0`); when it is higher than the next patch number, it wins. The release build stamps the version into the package, so `efi --version` shows it.

## macOS

🟠 macOS is not tested or supported. `pyusb` and libusb run there, so it may work with `brew install libusb`, but nobody has tried. Contributions that test and fix it are welcome: open an issue or a pull request.

## Repository layout

| Path | What is in it |
| --- | --- |
| `cli/` | The `efi` tool: Python package in `src/efi/`, offline tests in `tests/`, the udev rule `70-autocal-v2.rules`, and `README.md` with every option |
| `app/` | The EFI Libre Flutter app for the web and Android ([app.md](app.md)) |
| `install.bash` | End-user installer: installs, updates or uninstalls `efi` and the udev rule. Published with each release |
| `.github/` | CI and release workflows, and the script that works out the next version |
| `docs/` | `autocal-v2-file-transfer-spec.md`, the interface specification the tool is written from |
| `readme/` | Background reading: status, how the protocol works, how the tool is built, development, the EFILive software and the Windows VM |
| `tools/` | Bash scripts that build a Windows 11 VM running EFILive V8, pass the AutoCal through to it, and drive it (screenshots, clicks, keys) for USB captures |
| `AGENTS.md` | Clean-room and device safety rules for contributors and coding agents (`CLAUDE.md` points to it) |
| `LICENSE` | AGPL-3.0-or-later, the plain licence text |
| `DISCLAIMER.md` | Educational-use and no-liability terms, added under AGPL section 7 |
| `re/` | 🔴 The analyst's private workspace. Git ignores it, and it is never published |

## Documentation

- `docs/autocal-v2-file-transfer-spec.md`: the interface specification, the only bridge between the analysis and the code.
- `cli/README.md`: every option, troubleshooting and the device error codes.
- [cli-design.md](cli-design.md): how the code is layered, the USB details a maintainer must not break, fallbacks, exit codes, how the offline tests work, and known limits.
- [how-it-works.md](how-it-works.md): plain-language overview of the USB protocol and how the protocol was found.
- [efilive-software.md](efilive-software.md): what is in the EFILive V8.4.94 install.
- [windows-vm.md](windows-vm.md): the Windows 11 VM running EFILive V8, passing the AutoCal through to it, and recording USB traffic to check the tool.
