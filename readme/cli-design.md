# How the `efi` tool is built

Written 2026-12-14 for developers. It describes the code in `cli/`, why it is the way it is, and what a maintainer must not break. Protocol facts live in the spec, which wins wherever the two differ. Every command below runs from the root of the EFI Libre checkout.

## Layers

Each layer only calls the ones below it. `protocol.py` knows no USB and does no I/O, so it can be tested on its own.

| Module | Responsibility |
| --- | --- |
| `cli/src/efi/protocol.py` | Request and reply frames, CRC-16/ARC, the read-only allow-list, error-reply and directory-record parsing, the timeouts per command |
| `cli/src/efi/errors.py` | Exception classes, and the device error codes with their text |
| `cli/src/efi/transport.py` | The `Transport` interface (write, read, purge), and `FtdiUsbTransport` over `pyusb` |
| `cli/src/efi/dryrun.py` | `DryRunTransport`: records the frames and answers with simulated replies, for `--dry-run` |
| `cli/src/efi/session.py` | `FrameSession`: one request and its reply, resynchronisation, timeouts, purges, the two fallbacks |
| `cli/src/efi/client.py` | `AutoCalClient`: `info`, `list_dir`, `download_file` |
| `cli/src/efi/framelog.py` | `FrameLogger`: every frame and protocol event, to `--log <file>` and `--verbose` |
| `cli/src/efi/cli.py` | Argument parsing, console output, exit codes |

## Safety gate

- `Command` is an enum of the ten commands the tool may send. `build_request()` is the only way to make a frame, and it calls `_validate_request_safety()` first. A command that is not in the enum raises before any byte exists.
- The gate also checks each payload: no payload where none is allowed, `VOLUME` only `01` or `02`, `READ` only a 2-byte count, `OPEN` only `<path>:r`, and path strings only printable ASCII.
- The tests feed all 65,536 command codes through it. Keep that test.
- To add a command: be sure it is read-only, add it to the enum, add its payload check, add tests, and document it in `cli/README.md`. Firmware, write, delete, format, licence and settings commands are never added (`AGENTS.md`).

## Transport

This is the part that is easy to get wrong, because it depends on how USB and the FTDI chip behave rather than on the device protocol.

- The AutoCal V2 is an FTDI FT245R: one bulk OUT endpoint and one bulk IN endpoint, found from the descriptors. The tool claims interface 0 without resetting the chip. It sets the configuration only when none is active, because that request resets the chip.
- On open it waits 75 ms, sets the latency timer to 2 ms (vendor request `0x09`), then purges the receive FIFO and the send FIFO (vendor request `0x00` with value `01` and `02`). The port reset, the same request with value `00`, is deliberately not defined in the code. The numbers come from the public Linux `ftdi_sio` driver header and `libftdi1`, cited next to each constant.
- A kernel driver bound to the interface is left alone unless `--detach-kernel-driver` is given.
- Every USB packet the chip sends starts with two status bytes that carry no data. With 64-byte packets that leaves 62 data bytes per packet. `strip_ftdi_status()` removes them, and it assumes each result of a USB read starts on a packet boundary. That holds because every read is one transfer, and a transfer always starts on a boundary.
- A bulk read ends only when its buffer is full or a short packet arrives. The chip sends nothing more once its FIFO is empty. So a reply whose length on the wire is a multiple of 64 never produces a short packet, and a read asking for the whole reply would wait until its timeout. For the same reason a slow reply would arrive after its timeout had run out.
- Therefore `FtdiUsbTransport.read()` reads in slices of 250 ms and returns as soon as any data bytes arrived. It relies on `pyusb` handing over the bytes it received when a transfer times out. Bytes beyond what the caller asked for are kept for the next call.

## Session

- One request is in flight at a time. A second `exchange()` while one is pending raises.
- Reading a reply follows the spec: discard bytes until `01 52` (at most 50), read the header, check the length is at most `0xC000`, read the payload and the 3 trailer bytes, then check the CRC. A reply for another command is logged, discarded, and reading starts again (at most 50 times).
- Timeouts: each command has its own timeout from the spec, raised to a floor of 5,000 ms. `--timeout` overrides all of them. The wait is measured from the last received byte, so a slow reply completes as long as its gaps stay shorter than the timeout. One whole reply is capped at 4 times the timeout, so a device that trickles bytes cannot hang the tool. Bytes already buffered are always delivered, whatever the clock says.
- After a timeout or a broken frame, both FIFOs are purged before the next request.
- Header fallback (`--header auto`): the 12-byte header first. If `PING_SELF` gets no usable reply, or an error reply that says the frame could not be parsed (`0x0103`, `0x0104`, `0x0105`, `0x0107`, `0x0108`), the tool switches to the 8-byte header for the rest of the run. It does this once, and only at `PING_SELF`. Other error replies are real answers and are passed on.
- String fallback (`--string-mode auto`): paths are sent without a trailing `00`. If the device answers `0x0183`, `0x0184` or `0x0185`, the same command is sent once more with a `00` appended, and that form is kept for the rest of the run.
- Both fallbacks, every purge and every discarded byte appear in the frame log as `NOTE` lines, so a log shows which form the device accepted.

## Client

- `connect()` sends `PING_SELF` (where the header fallback happens) and then `GETMODEL`.
- `list_dir()` picks the volume from the path prefix (or `--volume`), sends `FINDFIRST`, then `FINDNEXT` until an error reply. It returns the entries together with the error code that ended the listing, and stops at 100,000 entries.
- `download_file()` sends `CLOSE` and ignores its error, then `VOLUME` and `OPEN` with mode `r`, then `VOLUME` and `SIZE`. `SIZE` is advisory: its reply layout is not confirmed, so it only produces a warning. The read loop asks for 16,384 bytes at a time (`--block-size`) and stops on a 0-byte reply or error `0x0189`. It refuses more than 2 GiB.
- The data goes to a hidden `.part` file in the destination folder. The file is renamed to its final name only when the copy completed. If `READ` fails with any other error, the `.part` file is kept, its path is printed, and the command exits with a failure. `CLOSE` is sent in every case.

## Exit codes and output

| Code | Meaning |
| --- | --- |
| `0` | Success, including a copy that ended on `0x0189` or with a `SIZE` warning |
| `1` | Failure: no device, a device error other than the expected ones, an incomplete copy, a bad reply |
| `2` | Wrong arguments |
| `130` | Interrupted with `Ctrl+C` |

Lines on the console start with 🟢, 🟠 or 🔴. Protocol detail goes to the frame log, in lines like `<time>  TX  GETMODEL        14  01 54 …` and `# <time>  NOTE  <event>`, and to stderr with `--verbose`.

## Tests

- The tests never open USB. `cli/tests/fake_device.py` is an in-process device that implements the spec with a small in-memory file system, and can be told to end a listing with a chosen error code, to misreport a size, or to fail a read. `cli/tests/usb_mock.py` mocks the USB endpoints at packet level: status bytes, delays, slices, errors. A fake clock makes the timing tests instant.
- To change the protocol: change the spec first, then `protocol.py`, the fake device and the tests. Then run the tests and a `--dry-run`, and compare the frames with the spec's worked example.
- The tests cover the CRC against the spec's check value and worked example, framing, every error path of the gate, resynchronisation, all the timing cases above, both fallbacks, and end to end runs of `info`, `ls` and `get`.

```bash
uv run --directory cli pytest -v
```

## Known limits and possible next steps

As of 2026-12-14.

- 🟢 The tool works on a real AutoCal V2 on Linux (firmware 2.07.139, 2026-12-19: [device report](../device-reports/2026-12-19-autocal-v2/README.md)). The spec's "Open questions" table lists what is still open.
- 🟠 macOS is untested. It needs `libusb` installed and has no udev step.
- A FlashScan V2 should work with `--pid 0xE4A1` and a slot from 2 to 6, because it speaks the same protocol. That is untested.
- V3 devices are not supported. They are not FTDI devices and need a different transport.
- A stopped download starts again from the beginning. `SEEK` is in the spec but not implemented.
- One file per run. There is no recursive copy and no wildcard in `get`.
- The two reset commands the Windows software sends when it connects are never sent, as the spec recommends until a capture shows they are needed.
