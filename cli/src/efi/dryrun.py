"""No-USB dry-run transport that records real frames built by the protocol layer."""

from __future__ import annotations

import struct
from dataclasses import dataclass
from typing import Any

from efi.errors import ERR_NOT_FOUND, TransportError
from efi.protocol import (
    DIR_RECORD_LEN,
    LONG_HEADER_LEN,
    SHORT_HEADER_LEN,
    Command,
    build_error_reply_frame,
    build_reply_frame,
)
from efi.transport import Transport


@dataclass(frozen=True)
class RecordedFrame:
    """One request frame captured during a dry run."""

    command: int
    frame: bytes
    payload: bytes


class DryRunTransport(Transport):
    """Records every request frame sent and returns minimal valid replies.

    Never imports pyusb or touches USB hardware.
    """

    def __init__(self, *, long_header: bool = True) -> None:
        self.long_header = long_header
        self.recorded_frames: list[RecordedFrame] = []
        self._rx_buf = bytearray()

    def open(self) -> None:
        self._rx_buf.clear()

    def close(self) -> None:
        self._rx_buf.clear()

    def purge(self) -> None:
        self._rx_buf.clear()

    def describe(self) -> dict[str, Any]:
        return {"mode": "dry-run", "long_header": self.long_header}

    def write(self, data: bytes, timeout_ms: int) -> None:
        del timeout_ms
        hdr_len = LONG_HEADER_LEN if self.long_header else SHORT_HEADER_LEN
        if len(data) < hdr_len + 2:
            raise TransportError("DryRunTransport received a truncated request frame")
        cmd, slot = struct.unpack("<HB", data[2:5])
        self.recorded_frames.append(
            RecordedFrame(command=cmd, frame=bytes(data), payload=data[hdr_len:-2])
        )
        self._queue_reply(cmd, slot)

    def _queue_reply(self, cmd: int, slot: int) -> None:
        if cmd == Command.PING_SELF:
            reply = build_reply_frame(cmd, b"\x01", slot=slot, long_header=self.long_header)
        elif cmd == Command.GETMODEL:
            reply = build_reply_frame(cmd, b"ACV2", slot=slot, long_header=self.long_header)
        elif cmd == Command.GETAPPVER:
            reply = build_reply_frame(
                cmd, b"\x00\x02\x08\xde", slot=slot, long_header=self.long_header
            )
        elif cmd == Command.FINDFIRST:
            # Return one synthetic record so the client also builds and logs FINDNEXT.
            record = bytearray(DIR_RECORD_LEN)
            name = b"DRYRUN.efi"
            record[0x0E : 0x0E + len(name)] = name
            reply = build_reply_frame(
                cmd, bytes(record), slot=slot, long_header=self.long_header
            )
        elif cmd == Command.FINDNEXT:
            reply = build_error_reply_frame(
                cmd, ERR_NOT_FOUND, slot=slot, long_header=self.long_header
            )
        elif cmd == Command.SIZE:
            reply = build_reply_frame(
                cmd, struct.pack("<I", 0), slot=slot, long_header=self.long_header
            )
        else:
            reply = build_reply_frame(cmd, b"", slot=slot, long_header=self.long_header)
        self._rx_buf.extend(reply)

    def read(self, count: int, timeout_ms: int) -> bytes:
        del timeout_ms
        if not self._rx_buf:
            return b""
        out = bytes(self._rx_buf[:count])
        del self._rx_buf[:count]
        return out
