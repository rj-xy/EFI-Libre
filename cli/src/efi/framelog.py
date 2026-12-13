"""Frame and event logging for --log and --verbose."""

from __future__ import annotations

import sys
from datetime import datetime
from pathlib import Path
from typing import TextIO

from efi.protocol import command_name


def format_hex(data: bytes | bytearray) -> str:
    """Bytes as lowercase hex separated by single spaces."""
    return data.hex(" ")


def local_timestamp() -> str:
    """Local time with millisecond precision and UTC offset, for example 2026-12-13T15:13:01.123+10:00."""
    return datetime.now().astimezone().isoformat(timespec="milliseconds")


class FrameLogger:
    """Appends every TX/RX frame and protocol event to a file and/or stderr.

    With no log path and verbose off, logging is a no-op.
    """

    def __init__(
        self,
        log_path: str | Path | None = None,
        *,
        verbose: bool = False,
        stderr: TextIO | None = None,
    ) -> None:
        self.verbose = verbose
        self._stderr = stderr if stderr is not None else sys.stderr
        self._file: TextIO | None = None
        if log_path is not None:
            self._file = Path(log_path).open("a", encoding="utf-8")

    def close(self) -> None:
        if self._file is not None:
            self._file.close()
            self._file = None

    def __enter__(self) -> FrameLogger:
        return self

    def __exit__(self, exc_type: object, exc: object, tb: object) -> None:
        self.close()

    @property
    def enabled(self) -> bool:
        return self.verbose or self._file is not None

    def log_frame(self, direction: str, cmd: int, frame: bytes) -> None:
        """Record one frame. direction is TX (request) or RX (reply)."""
        if not self.enabled:
            return
        stamp = local_timestamp()
        name = command_name(cmd)
        if self._file is not None:
            self._file.write(
                f"{stamp}  {direction}  {name:<12} {len(frame):>6}  {format_hex(frame)}\n"
            )
            self._file.flush()
        if self.verbose:
            self._stderr.write(
                f"🪵 {direction} {name} ({len(frame)} bytes): {format_hex(frame)}\n"
            )
            self._stderr.flush()

    def log_note(self, message: str) -> None:
        """Record a protocol event: resync, purge, fallback, ignored error."""
        if not self.enabled:
            return
        if self._file is not None:
            self._file.write(f"# {local_timestamp()}  NOTE  {message}\n")
            self._file.flush()
        if self.verbose:
            self._stderr.write(f"🪵 {message}\n")
            self._stderr.flush()
