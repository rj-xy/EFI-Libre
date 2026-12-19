# EFI Libre

> [!CAUTION]
> **Use EFI Libre at your own risk.** It is for educational purposes only. The authors and contributors take no responsibility for any damage to your device or vehicle, or for anything that follows from using the vehicle. Have all work on a car or other vehicle done by a licensed mechanic. See [DISCLAIMER.md](DISCLAIMER.md).

EFI Libre is free, open-source software for people who own an EFILive device. It lists and downloads the files stored on an **AutoCal V2** over USB, without Windows. It comes in three forms:

- 🟢 **Web app:** open [rj-xy.github.io/efi-libre](https://rj-xy.github.io/efi-libre/) in Chrome, Edge or Brave, plug the AutoCal in and press Connect. Nothing to install.
- 🟢 **Android app:** an APK on the [Releases page](https://github.com/rj-xy/efi-libre/releases), for phones and tablets with a USB-OTG cable.
- 🟢 **Command line:** `efi`, for Linux. Tested on a real AutoCal V2 (2026-12-19).

It is read-only: it cannot tune, flash, log, delete or change anything on the device. It is not a replacement for the official EFILive software, and it is an independent project, not made or endorsed by EFILive Limited.

🟢 **Works on Linux.** On 2026-12-19 a friend of the project plugged his AutoCal V2 into his Linux laptop, and `efi` listed and downloaded every file on it: 46 of 46, sizes matching. 🟠 The web app and the Android app have not been run against a real AutoCal yet. See [readme/status.md](readme/status.md) and the [device report](device-reports/2026-12-19-autocal-v2/README.md).

## Web app

1. Open [rj-xy.github.io/efi-libre](https://rj-xy.github.io/efi-libre/) in Chrome, Edge, Brave or Opera. Firefox and Safari cannot reach USB devices.
2. Plug the AutoCal in by USB and press **Connect AutoCal**. The browser asks which device to allow.
3. Pick a folder (Scan, Tune, Trace, Config) and tap a file to download it.

| | Where | Works? |
| --- | --- | --- |
| 🟢 | Linux | Yes, after installing the udev rule once (step 2 of [Install](#install), or the `sudo install` command in [readme/development.md](readme/development.md#run-from-a-checkout)) |
| 🟢 | Android, ChromeOS | Yes, with Chrome and a USB-OTG cable on Android |
| 🟠 | macOS | Not tested or supported |
| 🔴 | Windows | No: the EFILive driver owns the AutoCal, so the browser cannot open it |

## Android app

1. On your phone, download `efilibre-<version>-arm64.apk` from the latest [release](https://github.com/rj-xy/efi-libre/releases/latest). It runs on 64-bit ARM phones and tablets, which is almost all of them.
2. Open it and allow installing from your browser when Android asks.
3. Plug the AutoCal in with a USB-OTG cable or adapter, open EFI Libre and press **Connect AutoCal**. Downloaded files go to `Downloads/EFILibre`.

To update, install the newer APK over the old one. To uninstall, long-press the EFI Libre icon and choose Uninstall.

## Install

These steps install the `efi` command line tool.


Linux only. 🟠 macOS is not tested or supported, but contributions are welcome (see [readme/development.md](readme/development.md)).

1. Install [uv](https://docs.astral.sh/uv/), which installs `efi` and the Python it needs:

   ```bash
   curl -LsSf https://astral.sh/uv/install.sh | sh
   ```

2. Install `efi`. The installer also adds a udev rule so your account can open the AutoCal without `sudo`, so it may ask for your password:

   ```bash
   curl -fsSL https://github.com/rj-xy/efi-libre/releases/latest/download/install.bash | bash
   ```

3. Unplug and replug the AutoCal, then check that it answers:

   ```bash
   efi info
   ```

`efi` also needs the `libusb-1.0` library, which most Linux systems already have. The installer warns you if it is missing.

## Update

Run the installer again. It replaces `efi` with the latest release:

```bash
curl -fsSL https://github.com/rj-xy/efi-libre/releases/latest/download/install.bash | bash
```

To install a particular release instead, for example to go back to an earlier one, pick it from the [Releases page](https://github.com/rj-xy/efi-libre/releases):

```bash
curl -fsSL https://github.com/rj-xy/efi-libre/releases/latest/download/install.bash | bash -s -- --version 1.0.4
```

## Uninstall

This removes the `efi` command and the udev rule. Files you copied off the device stay where you saved them.

```bash
curl -fsSL https://github.com/rj-xy/efi-libre/releases/latest/download/install.bash | bash -s -- uninstall
```

## Usage

Plug the AutoCal into the computer by USB. Put device paths in single quotes so the shell keeps the backslashes.

Check the device and print its model and firmware version:

```bash
efi info
```

List a folder:

```bash
efi ls '\EFILive\Scan'
```

Download a file into the current folder:

```bash
efi get '\EFILive\Scan\LOG001.efi' LOG001.efi
```

Overwrite a file you downloaded before:

```bash
efi get --force '\EFILive\Scan\LOG001.efi' LOG001.efi
```

See what a command would send, without touching the device:

```bash
efi --dry-run ls '\EFILive\Scan'
```

Record every message sent and received, to help with a bug report:

```bash
efi --verbose --log efi-frames.log info
```

Show the version and every option:

```bash
efi --version
efi --help
```

The folders on an AutoCal V2 are `\EFILive\Scan` (data logs), `\EFILive\Tune`, `\EFILive\Trace` and `\EFILive\Config`. Every option is described in [cli/README.md](cli/README.md).

## Troubleshooting

- 🔴 **No USB device found:** check that `lsusb` shows `0403:e4a3` and try another cable.
- 🔴 **Permission denied:** run the installer again so it adds the udev rule, then unplug and replug the AutoCal.
- 🔴 **The device is busy:** close any other program or virtual machine that is using the AutoCal. It can only be used by one at a time.

More in [cli/README.md](cli/README.md#troubleshooting). To report a problem, open an [issue](https://github.com/rj-xy/efi-libre/issues) and attach the log from `--verbose --log`.

## More documentation

- [readme/status.md](readme/status.md): what is tested and what is not yet confirmed on a device.
- [device-reports/](device-reports/README.md): runs against real devices, with their frame logs.
- [readme/app.md](readme/app.md): how the web and Android app are built, tested and released.
- [readme/how-it-works.md](readme/how-it-works.md): plain-language overview of how the AutoCal talks to a computer.
- [readme/development.md](readme/development.md): running from source, tests, releases, repository layout and how to contribute.
- [readme/cli-design.md](readme/cli-design.md): how the code is built, for developers.
- [readme/efilive-software.md](readme/efilive-software.md): the official EFILive products, software and documentation.
- [readme/windows-vm.md](readme/windows-vm.md): running the official EFILive software in a Windows virtual machine.

## Licence

EFI Libre is licensed under the [GNU Affero General Public License v3.0 or later](LICENSE) (`AGPL-3.0-or-later`), with the additional terms in [DISCLAIMER.md](DISCLAIMER.md). If you share a modified version, or run one as a network service, you must make its source code available under the same licence.

EFILive software, firmware and documentation are copyrighted by EFILive Limited and are not part of EFI Libre or covered by this licence.
