# Status

Updated 2026-12-19. What is known to work, what is still unconfirmed on a real device, and what to do next.

🟢 **`efi` works on Linux with a real AutoCal V2.** On 2026-12-19 a friend of the project plugged his AutoCal V2 (firmware 2.07.139) into his Linux laptop and ran `efi` from a checkout at `dc11a52` (v1.0.6). It connected first time, listed both volumes and downloaded all 46 files on the device (689,795 bytes) with no errors. Every size matched the listing, and two full copies were identical. Details and frame logs: [device-reports/2026-12-19-autocal-v2](../device-reports/2026-12-19-autocal-v2/README.md).

- 🟢 The protocol comes from static analysis of EFILive V8.4.94, and the device accepted it as built: slot byte `7`, the 12-byte long header, path strings without a `00` byte, no reset commands on connect. No fallback was needed.
- 🟢 `SIZE` replies with a 4-byte little-endian count, listings end on error `0x0185`, and a file ends with a 0-byte `READ` reply.
- 🟢 The tool passes 294 offline tests.
- 🟠 The web app and the Android app share the CLI's protocol code (ported to Dart) but have not been run against a real AutoCal yet.
- 🟠 No download has yet been compared byte for byte with a copy made by the Windows software.
- 🟠 Only firmware 2.07.139 has been seen. The spec was written against 2.08.222, the version EFILive V8.4.94 ships; nothing in the run needed it.
- 🟠 macOS and the FlashScan V2 are untested.

The points still open are under "Not yet confirmed" in [cli/README.md](../cli/README.md#not-yet-confirmed) and "Open questions" in `docs/autocal-v2-file-transfer-spec.md`.

## Next steps

1. Run the web app on Linux in Chrome against an AutoCal, then the Android app, and add a device report for each.
2. Copy the same file with EFILive Explorer in the Windows VM ([windows-vm.md](windows-vm.md)) and check that both copies have the same `sha256sum`.
3. Settle the remaining open questions: the directory record's extra number and text columns, against what the Windows software shows for the same files.
