# EFILibre

> [!CAUTION]
> **Use EFILibre at your own risk.** It is for educational purposes only. The authors and contributors take no responsibility for any damage to your device or vehicle, or for anything that follows from using the vehicle. Have all work on a car or other vehicle done by a licensed mechanic. See [LICENSE](LICENSE).

EFILibre is free, open-source software for Linux users who own an EFILive device. Today it is one command, `efi`, that lists and downloads the files stored on an **AutoCal V2** over USB, without Windows.

It is read-only: it cannot tune, flash, log, delete or change anything on the device. It is not a replacement for the official EFILive software, and it is an independent project, not made or endorsed by EFILive Limited.

> [!WARNING]
> 🟠 `efi` has not yet been tested against a real AutoCal. See [readme/status.md](readme/status.md).

## Install

Linux only. 🟠 macOS is not tested or supported, but contributions are welcome (see [readme/development.md](readme/development.md)).

1. Install [uv](https://docs.astral.sh/uv/), which installs `efi` and the Python it needs:

   ```bash
   curl -LsSf https://astral.sh/uv/install.sh | sh
   ```

2. Install `efi`. The installer also adds a udev rule so your account can open the AutoCal without `sudo`, so it may ask for your password:

   ```bash
   curl -fsSL https://github.com/rj-xy/EFILibre/releases/latest/download/install.bash | bash
   ```

3. Unplug and replug the AutoCal, then check that it answers:

   ```bash
   efi info
   ```

`efi` also needs the `libusb-1.0` library, which most Linux systems already have. The installer warns you if it is missing.

## Update

Run the installer again. It replaces `efi` with the latest release:

```bash
curl -fsSL https://github.com/rj-xy/EFILibre/releases/latest/download/install.bash | bash
```

To install a particular release instead, for example to go back to an earlier one, pick it from the [Releases page](https://github.com/rj-xy/EFILibre/releases):

```bash
curl -fsSL https://github.com/rj-xy/EFILibre/releases/latest/download/install.bash | bash -s -- --version 1.0.0
```

## Uninstall

This removes the `efi` command and the udev rule. Files you copied off the device stay where you saved them.

```bash
curl -fsSL https://github.com/rj-xy/EFILibre/releases/latest/download/install.bash | bash -s -- uninstall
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

More in [cli/README.md](cli/README.md#troubleshooting). To report a problem, open an [issue](https://github.com/rj-xy/EFILibre/issues) and attach the log from `--verbose --log`.

## More documentation

- [readme/status.md](readme/status.md): what is tested and what is not yet confirmed on a device.
- [readme/how-it-works.md](readme/how-it-works.md): plain-language overview of how the AutoCal talks to a computer.
- [readme/development.md](readme/development.md): running from source, tests, releases, repository layout and how to contribute.
- [readme/cli-design.md](readme/cli-design.md): how the code is built, for developers.
- [readme/efilive-software.md](readme/efilive-software.md): the official EFILive products, software and documentation.
- [readme/windows-vm.md](readme/windows-vm.md): running the official EFILive software in a Windows virtual machine.

## Licence

EFILibre is licensed under the [GNU Affero General Public License v3.0 or later](LICENSE) (`AGPL-3.0-or-later`), with the additional disclaimer at the top of the [LICENSE](LICENSE) file. If you share a modified version, or run one as a network service, you must make its source code available under the same licence.

EFILive software, firmware and documentation are copyrighted by EFILive Limited and are not part of EFILibre or covered by this licence.
