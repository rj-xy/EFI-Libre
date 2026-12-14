# Status

Written 2026-12-14. What is known to work, what is still unconfirmed on a real device, and what to do next.

The tool is complete, passes 286 offline tests, and has never been run against a real AutoCal.

- 🟢 The protocol comes from static analysis of EFILive V8.4.94. The frames the tool sends match the ones the Windows software builds.
- 🟠 Not yet confirmed on a device: the device slot byte, the header length the firmware expects, whether path strings end in a `00` byte, and the reply of the size query. The tool tries the likely form first and falls back where it can. Its frame log shows which form the device accepted.
- 🟠 No download has yet been compared byte for byte with a copy made by the Windows software.
- 🟠 The AutoCal's firmware is assumed to be 2.08.222, the version EFILive V8.4.94 ships. It has not been read off the device yet; `efi info` prints it.

The full list of open points is under "Not yet confirmed" in [cli/README.md](../cli/README.md#not-yet-confirmed) and "Open questions" in `docs/autocal-v2-file-transfer-spec.md`.

## Next steps

1. Install `efi` and its udev rule (see [Install](../README.md#install)).
2. Plug the AutoCal into the computer, not into the Windows VM.
3. Run `info`, then `ls '\EFILive\Scan'`, then `get`, each with `--verbose --log <file>`. Copy what the logs show into the "Open questions" table of `docs/autocal-v2-file-transfer-spec.md`. The exact commands are in its "Validation plan".
4. Copy the same file with EFILive Explorer in the Windows VM ([windows-vm.md](windows-vm.md)) and check that both copies have the same `sha256sum`.
