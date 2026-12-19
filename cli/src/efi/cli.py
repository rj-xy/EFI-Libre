"""Command-line interface: argument parsing, console output and exit codes."""

from __future__ import annotations

import argparse
import sys
import time
from collections.abc import Sequence
from dataclasses import dataclass
from typing import Any

from efi import __version__
from efi.client import MAX_LIST_ENTRIES, AutoCalClient, SizeInfo
from efi.dryrun import DryRunTransport, RecordedFrame
from efi.errors import (
    ERR_NOT_FOUND,
    AutoCalError,
    DeviceReplyError,
    DownloadIncompleteError,
    describe_device_error,
)
from efi.framelog import FrameLogger, format_hex
from efi.protocol import (
    AUTOCAL_MODEL,
    DEFAULT_READ_BLOCK_SIZE,
    DEFAULT_SLOT,
    MAX_PAYLOAD_LEN,
    MAX_TIMEOUT_MS,
    MIN_TIMEOUT_MS,
    Command,
    command_name,
    normalize_remote_path,
)
from efi.session import FrameSession
from efi.transport import DEFAULT_PID, DEFAULT_VID, FtdiUsbTransport, Transport

EXIT_OK = 0
EXIT_FAILURE = 1
EXIT_USAGE = 2


def parse_number(value: str) -> int:
    """Accept 0x0403, 0403, e4a3 or a decimal number."""
    text = value.strip().lower()
    try:
        if text.startswith("0x"):
            return int(text, 16)
        if text.isdigit() and not (len(text) > 1 and text.startswith("0")):
            return int(text, 10)
        return int(text, 16)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"not a hex or decimal number: {value!r}") from exc


def _common_options(parser: argparse.ArgumentParser, *, suppress: bool) -> None:
    """Options accepted before or after the sub-command.

    Sub-parsers get SUPPRESS defaults so they never overwrite a value the main
    parser has already stored.
    """

    def add(*flags: str, default: Any, **kwargs: Any) -> None:
        kwargs["default"] = argparse.SUPPRESS if suppress else default
        parser.add_argument(*flags, **kwargs)

    add("--dry-run", action="store_true", default=False,
        help="open no USB device; print the exact request frames in hex")
    add("--log", metavar="FILE", default=None,
        help="append every request and reply frame (time, direction, command, hex) to FILE")
    add("-v", "--verbose", action="store_true", default=False,
        help="print the frame log and protocol events to stderr")
    add("--slot", type=parse_number, metavar="N", default=DEFAULT_SLOT,
        help=f"device slot byte, 0-255 (default: {DEFAULT_SLOT}; AutoCal 7-11, FlashScan 2-6)")
    add("--vid", type=parse_number, metavar="ID", default=DEFAULT_VID,
        help="USB vendor ID (default: 0x0403)")
    add("--pid", type=parse_number, metavar="ID", default=DEFAULT_PID,
        help="USB product ID (default: 0xE4A3 AutoCal V2; 0xE4A1 is FlashScan V2)")
    add("--serial", metavar="SERIAL", default=None,
        help="pick the device with this USB serial number when several match")
    add("--header", choices=("auto", "long", "short"), default="auto",
        help="12-byte long header, 8-byte short header, or auto (long, then short if PING_SELF "
             "gets no usable reply) (default: auto)")
    add("--string-mode", choices=("auto", "none", "nul"), default="auto",
        help="path strings: none (no trailing 00), nul (trailing 00), or auto (none first, retry "
             "once with 00 on error 0x0183, 0x0184 or 0x0185) (default: auto)")
    add("--block-size", type=parse_number, metavar="BYTES", default=DEFAULT_READ_BLOCK_SIZE,
        help=f"bytes requested per READ, 1-{MAX_PAYLOAD_LEN} (default: {DEFAULT_READ_BLOCK_SIZE})")
    add("--timeout", type=parse_number, metavar="MS", default=None,
        help=f"reply timeout for every command in ms, {MIN_TIMEOUT_MS}-{MAX_TIMEOUT_MS} "
             "(default: the spec's per-command value, at least 5000)")
    add("--volume", type=int, choices=(1, 2), default=None,
        help="volume byte for all paths: 1 = CONFIG, 2 = DATA (default: from the path prefix)")
    add("--detach-kernel-driver", action="store_true", default=False,
        help="detach a kernel driver bound to the device (for example ftdi_sio) for this run")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="efi",
        description="Read-only: identify an EFILive AutoCal V2, list its folders, download its files.",
    )
    parser.add_argument("--version", action="version", version="%(prog)s " + __version__)
    _common_options(parser, suppress=False)

    commands = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")

    info = commands.add_parser(
        "info", help="say whether the device answers; print model and firmware version"
    )
    _common_options(info, suppress=True)

    ls = commands.add_parser("ls", help="list one folder")
    ls.add_argument("folder", help=r"device folder, e.g. '\EFILive\Scan' (quote the backslashes)")
    _common_options(ls, suppress=True)

    get = commands.add_parser("get", help="download one file, byte for byte")
    get.add_argument("remote_path", help=r"device file, e.g. '\EFILive\Scan\LOG001.efi'")
    get.add_argument("local_file", help="where to save it on this computer")
    get.add_argument("--force", action="store_true", default=False,
                     help="replace local_file if it already exists")
    _common_options(get, suppress=True)

    return parser


def _validate(args: argparse.Namespace) -> list[str]:
    problems = []
    if not 0 <= args.slot <= 0xFF:
        problems.append(f"--slot must be 0-255, got {args.slot}")
    if not 0 <= args.vid <= 0xFFFF or not 0 <= args.pid <= 0xFFFF:
        problems.append(f"--vid and --pid must be 0-65535, got {args.vid:#x} and {args.pid:#x}")
    if not 1 <= args.block_size <= MAX_PAYLOAD_LEN:
        problems.append(f"--block-size must be 1-{MAX_PAYLOAD_LEN}, got {args.block_size}")
    return problems


def _describe_error(error: Exception) -> str:
    if isinstance(error, DeviceReplyError):
        text = f"Device error 0x{error.error_code:04X} ({error.description})"
        if error.request_command is not None:
            text += f" in reply to {command_name(error.request_command)}"
            if error.request_command == Command.FINDFIRST and error.error_code == ERR_NOT_FOUND:
                text += ". The folder is missing or empty; the device may answer both the same way"
        return text
    return str(error)


def _format_recorded(recorded: RecordedFrame) -> str:
    text = ""
    try:
        decoded = recorded.payload.decode("ascii")
    except UnicodeDecodeError:
        decoded = ""
    if decoded and all(0x20 <= ord(ch) <= 0x7E for ch in decoded):
        text = f'  "{decoded}"'
    return (
        f"{command_name(recorded.command):<10} 0x{recorded.command:04X} "
        f"{len(recorded.frame):>3} B  {format_hex(recorded.frame)}{text}"
    )


class Console:
    """stdout for results, stderr for status lines, warnings and progress."""

    def __init__(self, out=None, err=None) -> None:
        self.out = out if out is not None else sys.stdout
        self.err = err if err is not None else sys.stderr

    def line(self, text: str = "") -> None:
        print(text, file=self.out)

    def ok(self, text: str) -> None:
        self.line(f"🟢 {text}")

    def warn(self, text: str) -> None:
        print(f"🟠 {text}", file=self.err)

    def fail(self, text: str) -> None:
        print(f"🔴 {text}", file=self.err)


class ProgressPrinter:
    """Download progress on stderr: an updating line on a terminal, a line every 5 s otherwise."""

    def __init__(self, console: Console) -> None:
        self.console = console
        self.is_tty = bool(getattr(console.err, "isatty", lambda: False)())
        self.interval = 0.5 if self.is_tty else 5.0
        self.started = time.monotonic()
        self.last = self.started - self.interval
        self.width = 0

    def __call__(self, received: int, expected: int | None) -> None:
        now = time.monotonic()
        if now - self.last < self.interval:
            return
        self.last = now
        rate = received / max(now - self.started, 1e-6)
        if expected is not None:
            text = f"{received:,} / {expected:,} bytes ({rate:,.0f} bytes/s)"
        else:
            text = f"{received:,} bytes ({rate:,.0f} bytes/s)"
        if self.is_tty:
            self.width = max(self.width, len(text))
            self.console.err.write("\r🟢 " + text.ljust(self.width))
        else:
            self.console.err.write(f"🟢 {text}\n")
        self.console.err.flush()

    def finish(self) -> None:
        if self.is_tty and self.width:
            self.console.err.write("\r" + " " * (self.width + 4) + "\r")
            self.console.err.flush()
            self.width = 0


@dataclass
class Run:
    """Everything a command handler needs."""

    args: argparse.Namespace
    client: AutoCalClient
    session: FrameSession
    transport: Transport
    console: Console
    dry_run: bool

    def print_dry_run(self) -> int:
        assert isinstance(self.transport, DryRunTransport)
        self.console.line(
            "🟠 Dry run: no USB device opened and no file written. Each line below is a real "
            "request frame in hex. Replies are simulated, so how often FINDNEXT and READ repeat "
            "is only illustrative."
        )
        strings = (
            self.args.string_mode
            if self.args.string_mode != "auto"
            else "none, then 00 on error 0x0183/0x0184/0x0185"
        )
        header = "long" if self.transport.long_header else "short"
        self.console.line(
            f"slot={self.args.slot} header={header} "
            f"string-terminator={strings} block-size={self.args.block_size}"
        )
        for number, recorded in enumerate(self.transport.recorded_frames, start=1):
            self.console.line(f"{number:>2}  {_format_recorded(recorded)}")
        return EXIT_OK

    def print_session_notes(self) -> None:
        """Anything learned about the device that the user should know."""
        if self.session.header_mode == "auto" and not self.session.long_header:
            self.console.warn(
                "The device answered with the 8-byte short header after the 12-byte long header "
                "got no usable reply. The spec expects a current AutoCal V2 to take the long one."
            )
        if self.session.string_mode == "auto" and self.session.nul_terminated:
            self.console.warn("Path strings are sent with a trailing 00: the device rejected them without.")
        connect = self.client.last_connect
        if connect is not None and not connect.is_autocal_v2:
            self.console.warn(
                f"GETMODEL answered {connect.model_code}, not {AUTOCAL_MODEL}. "
                "Every command sent is read-only, but the spec only covers the AutoCal V2."
            )
        if self.transport.describe().get("kernel_driver_detached"):
            self.console.warn(
                "A kernel driver was detached from the device for this run and is reattached on exit."
            )


def cmd_info(run: Run) -> int:
    if run.dry_run:
        run.client.info()
        return run.print_dry_run()

    info = run.client.info()
    state = "no payload" if info.ping_state is None else f"state 0x{info.ping_state:02X}"
    run.console.ok(f"Device answers: PING_SELF {state}, {'long' if info.long_header else 'short'} header")
    marker = "" if info.model_code == AUTOCAL_MODEL else "  (not an AutoCal V2)"
    run.console.line(f"Model      {info.model_code} ({info.model_name}){marker}")
    run.console.line(f"Firmware   {info.firmware_version}")
    details = run.transport.describe()
    parts = [str(details.get("usb_id", ""))]
    if details.get("bus") is not None:
        parts.append(f"bus {details['bus']} address {details['address']}")
    parts.extend(str(details[key]) for key in ("manufacturer", "product", "serial") if details.get(key))
    run.console.line("USB        " + ", ".join(part for part in parts if part))
    run.console.line(f"Slot       {run.args.slot}")
    run.print_session_notes()
    return EXIT_OK


def cmd_ls(run: Run) -> int:
    if run.dry_run:
        run.client.list_dir(run.args.folder)
        return run.print_dry_run()

    result = run.client.list_dir(run.args.folder)
    folder = normalize_remote_path(run.args.folder)
    run.console.ok(f"{folder}: {len(result.entries)} entries (volume {run.client.volume_for(folder)})")
    run.console.line(f"{'TYPE':<5} {'ATTR':<9} {'SIZE':>12}  {'MODIFIED':<19}  NAME")
    for entry in result.entries:
        kind = "DIR" if entry.is_dir else "FILE"
        attr = f"{entry.attributes:#04x} [{entry.attr_flags}]"
        size = "-" if entry.is_dir else f"{entry.size:,}"
        modified = f"{entry.modified:%Y-%m-%d %H:%M:%S}" if entry.modified else "-"
        name = entry.name + ("\\" if entry.is_dir else "")
        run.console.line(f"{kind:<5} {attr:<9} {size:>12}  {modified:<19}  {name}")

    if result.ended_normally:
        run.console.line(
            f"🟢 Listing ended with 0x{result.end_error_code:04X} ({result.end_error_description})"
        )
    elif result.end_error_code is not None:
        run.console.line(
            f"🟠 Listing ended with 0x{result.end_error_code:04X} ({result.end_error_description}) "
            f"— expected 0x{ERR_NOT_FOUND:04X}; listing may be incomplete"
        )
    else:
        run.console.line(
            f"🟠 Listing stopped at {MAX_LIST_ENTRIES} entries before the device ended it"
        )

    run.print_session_notes()
    return EXIT_OK


def _size_warning(size: SizeInfo, received: int) -> str | None:
    """A warning when SIZE could not be read or disagrees with the copy; None when it matches."""
    if size.reported is None:
        return f"Size could not be checked: {size.problem}."
    if size.reported != received:
        return (
            f"SIZE reported {size.reported:,} bytes but {received:,} were received. "
            "The copy ended normally and is kept; the SIZE reply layout is not yet confirmed."
        )
    return None


def cmd_get(run: Run) -> int:
    progress = None if run.dry_run else ProgressPrinter(run.console)
    try:
        result = run.client.download_file(
            run.args.remote_path,
            run.args.local_file,
            overwrite=run.args.force,
            write_file=not run.dry_run,
            progress=progress,
        )
    except DownloadIncompleteError as error:
        run.console.fail(str(error))
        run.print_session_notes()
        return 130 if error.interrupted else EXIT_FAILURE
    finally:
        if progress is not None:
            progress.finish()

    if run.dry_run:
        return run.print_dry_run()

    dest = result.local_path.resolve()
    facts = [f"{result.bytes_written:,} bytes in {result.blocks_read} block(s)"]
    if result.eof_error_code is not None:
        facts.append(
            f"ended on error 0x{result.eof_error_code:04X} "
            f"({describe_device_error(result.eof_error_code)}), not on a zero-length reply"
        )
    if result.size.reported is None:
        facts.append("size not checked")
    elif result.size.reported != result.bytes_written:
        facts.append(f"SIZE reported {result.size.reported:,} bytes, which differs")
    else:
        facts.append("size matches SIZE")
    run.console.ok(f"Downloaded {result.remote_path} to {dest} ({'; '.join(facts)})")

    warning = _size_warning(result.size, result.bytes_written)
    if warning is not None:
        run.console.warn(warning)
    if not result.close_ok:
        run.console.warn(
            "The final CLOSE got no reply. The file is complete; "
            "the next get starts by closing any file left open."
        )
    run.print_session_notes()
    return EXIT_OK


HANDLERS = {"info": cmd_info, "ls": cmd_ls, "get": cmd_get}


def run_cli(
    argv: Sequence[str] | None = None,
    *,
    transport_override: Transport | None = None,
    out=None,
    err=None,
) -> int:
    args = build_parser().parse_args(argv)
    console = Console(out, err)

    problems = _validate(args)
    if problems:
        for problem in problems:
            console.fail(problem)
        return EXIT_USAGE

    dry_run = args.dry_run and transport_override is None
    if transport_override is not None:
        transport = transport_override
    elif dry_run:
        transport = DryRunTransport(long_header=args.header != "short")
    else:
        transport = FtdiUsbTransport(
            vid=args.vid,
            pid=args.pid,
            serial=args.serial,
            detach_kernel_driver=args.detach_kernel_driver,
        )

    try:
        with FrameLogger(args.log, verbose=args.verbose, stderr=console.err) as logger:
            with transport:
                session = FrameSession(
                    transport,
                    slot=args.slot,
                    header_mode=args.header,
                    string_mode=args.string_mode,
                    timeout_override_ms=args.timeout,
                    logger=logger,
                )
                client = AutoCalClient(
                    session, read_block_size=args.block_size, volume_override=args.volume
                )
                run = Run(args, client, session, transport, console, dry_run)
                return HANDLERS[args.command](run)
    except KeyboardInterrupt:
        console.fail("Interrupted")
        return 130
    except (AutoCalError, ValueError, OSError) as error:
        console.fail(_describe_error(error))
        return EXIT_FAILURE


def main() -> None:
    sys.exit(run_cli())


if __name__ == "__main__":
    main()
