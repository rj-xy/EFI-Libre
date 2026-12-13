"""In-process fake AutoCal V2 that implements the wire protocol as the spec describes.

It is the device side of a byte stream: it parses request frames written by the
host, keeps a small in-memory file system on two volumes, and queues reply
frames. Faults can be injected to exercise resynchronisation, timeouts, CRC
errors and the header fallback.
"""

from __future__ import annotations

import fnmatch
import struct
from dataclasses import dataclass, field

from efi.errors import (
    ERR_ACCESS_DENIED,
    ERR_BAD_CRC,
    ERR_END_OF_FILE,
    ERR_FILE_NOT_OPEN,
    ERR_INVALID_FOLDER,
    ERR_INVALID_NAME,
    ERR_NOT_FOUND,
)
from efi.protocol import (
    ATTR_DIRECTORY,
    DIR_RECORD_LEN,
    LONG_HEADER_LEN,
    SHORT_HEADER_LEN,
    VOLUME_CONFIG,
    VOLUME_DATA,
    Command,
    build_error_reply_frame,
    build_reply_frame,
    crc16_arc,
)
from efi.transport import Transport

ERR_PARAMETER_RANGE = 0x0106
ERR_UNKNOWN_ACTION = 0x010A


@dataclass
class FakeEntry:
    name: str
    data: bytes = b""
    attributes: int = 0x00
    raw_datetime: int = 0
    extra_u32: int = 0
    col1: str = ""
    col2: str = ""
    col3: str = ""


def _key(folder: str) -> str:
    """Folder key: upper-case, backslashes, no trailing separator."""
    return folder.replace("/", "\\").rstrip("\\").upper()


@dataclass
class FakeVolume:
    folders: dict[str, list[FakeEntry]] = field(default_factory=dict)

    def add_folder(self, folder: str) -> None:
        self.folders.setdefault(_key(folder), [])

    def add_file(self, folder: str, name: str, data: bytes, **fields: object) -> FakeEntry:
        entry = FakeEntry(name=name, data=data, **fields)  # type: ignore[arg-type]
        self.folders.setdefault(_key(folder), []).append(entry)
        return entry

    def add_subdir(self, folder: str, name: str) -> None:
        self.add_file(folder, name, b"", attributes=ATTR_DIRECTORY)
        self.add_folder(f"{folder}\\{name}")

    def lookup(self, path: str) -> str:
        """Classify a path: "file", "dir", "no-file" or "no-folder"."""
        folder, _, name = path.replace("/", "\\").rpartition("\\")
        entries = self.folders.get(_key(folder))
        if entries is None:
            return "no-folder"
        for entry in entries:
            if entry.name.lower() == name.lower():
                return "dir" if entry.attributes & ATTR_DIRECTORY else "file"
        return "no-file"


def encode_dir_record(entry: FakeEntry) -> bytes:
    """A 124-byte directory record in the spec's layout."""
    record = bytearray(DIR_RECORD_LEN)
    struct.pack_into(
        "<IIIBB", record, 0, len(entry.data), entry.raw_datetime, entry.extra_u32,
        entry.attributes, 0,
    )
    for offset, width, text in (
        (0x0E, 64, entry.name),
        (0x4E, 18, entry.col1),
        (0x60, 12, entry.col2),
        (0x6C, 13, entry.col3),
    ):
        raw = text.encode("latin-1")[: width - 1]
        record[offset : offset + len(raw)] = raw
    return bytes(record)


class FakeAutoCalDevice(Transport):
    """Device side of the byte stream. Use it as the transport of a FrameSession."""

    def __init__(
        self,
        *,
        long_header: bool = True,
        mismatch: str = "silence",  # answer to a frame in the other header form: "silence" or "error"
        require_nul: bool = False,  # reject path strings without a trailing 00
        eof_mode: str = "zero",  # READ at end of file: "zero" (0-byte reply) or "error" (0x0189)
        model: bytes = b"ACV2",
        firmware: tuple[int, int, int, int] = (0x00, 2, 8, 222),
        ping_state: int = 0x01,
        reported_size: int | None = None,  # make SIZE report something other than the real length
        size_reply: bytes | None = None,  # answer SIZE with this payload instead of a 4-byte count
        listing_end_error: int = ERR_NOT_FOUND,  # what FINDNEXT answers at the end of a listing
        read_error_after: int | None = None,  # after this many file bytes, READ answers read_error_code
        read_error_code: int = 0x0193,
        dribble: int = 0,  # if set, read() returns at most this many bytes per call
    ) -> None:
        self.long_header = long_header
        self.mismatch = mismatch
        self.require_nul = require_nul
        self.eof_mode = eof_mode
        self.model = model
        self.firmware = firmware
        self.ping_state = ping_state
        self.reported_size = reported_size
        self.size_reply = size_reply
        self.listing_end_error = listing_end_error
        self.read_error_after = read_error_after
        self.read_error_code = read_error_code
        self.dribble = dribble

        self.volumes = {VOLUME_CONFIG: FakeVolume(), VOLUME_DATA: FakeVolume()}
        self.active_volume: FakeVolume | None = None
        self.matches: list[bytes] = []
        self.open_data: bytes | None = None
        self.read_pos = 0

        self._to_host = bytearray()
        self._from_host = bytearray()
        self.is_open = False
        self.purges = 0
        self.received: list[tuple[int, bytes]] = []  # (command, payload) of every valid request
        self.consumed: list[bytes] = []  # every frame consumed, in either header form
        self.frames: list[bytes] = []  # raw bytes of every valid request frame

        # Fault injection
        self.mute: set[int] = set()  # commands that get no reply at all
        self.error_override: dict[int, int] = {}  # command -> error code to answer with
        self.garbage_before_next_reply = b""
        self.stale_before_next_reply: int | None = None  # command code of an unsolicited frame
        self.corrupt_crc_of_next_reply = False

    @property
    def config(self) -> FakeVolume:
        return self.volumes[VOLUME_CONFIG]

    @property
    def data(self) -> FakeVolume:
        return self.volumes[VOLUME_DATA]

    def commands_received(self) -> list[int]:
        return [command for command, _ in self.received]

    # ----- transport side -------------------------------------------------

    def open(self) -> None:
        self.is_open = True

    def close(self) -> None:
        self.is_open = False

    def purge(self) -> None:
        self.purges += 1
        self._to_host.clear()
        self._from_host.clear()

    def describe(self) -> dict[str, object]:
        return {"usb_id": "fake:fake", "mode": "fake device"}

    def read(self, count: int, timeout_ms: int) -> bytes:
        limit = min(count, self.dribble) if self.dribble else count
        out = bytes(self._to_host[:limit])
        del self._to_host[:limit]
        return out

    def write(self, data: bytes, timeout_ms: int) -> None:
        self._from_host.extend(data)
        while self._consume_one_frame():
            pass

    # ----- device side ------------------------------------------------------

    @staticmethod
    def _frame_len(buf: bytearray, long: bool) -> int | None:
        header_len = LONG_HEADER_LEN if long else SHORT_HEADER_LEN
        if len(buf) < header_len + 2:
            return None
        payload_len = struct.unpack_from("<H", buf, header_len - 2)[0]
        return header_len + payload_len + 2

    @staticmethod
    def _crc_ok(buf: bytearray, frame_len: int) -> bool:
        return struct.unpack_from("<H", buf, frame_len - 2)[0] == crc16_arc(buf[: frame_len - 2])

    def _consume_one_frame(self) -> bool:
        buf = self._from_host
        if len(buf) < 2:
            return False
        if buf[:2] != b"\x01\x54":
            del buf[:]  # garbage: the device drops it
            return False

        (command,) = struct.unpack_from("<H", buf, 2)  # same offset in both header forms
        own_len = self._frame_len(buf, self.long_header)
        other_len = self._frame_len(buf, not self.long_header)

        if own_len is not None and len(buf) >= own_len and self._crc_ok(buf, own_len):
            frame = bytes(buf[:own_len])
            del buf[:own_len]
            self.consumed.append(frame)
            self._handle(frame)
            return True
        if other_len is not None and len(buf) >= other_len and self._crc_ok(buf, other_len):
            # A valid frame in the header form this firmware does not speak.
            self.consumed.append(bytes(buf[:other_len]))
            del buf[:other_len]
            if self.mismatch == "error":
                self._reply_error(command, ERR_BAD_CRC)
            return True
        if own_len is None or len(buf) < own_len:
            return False  # wait for the rest of the frame
        del buf[:own_len]  # a complete frame in our own form with a bad CRC
        self._reply_error(command, ERR_BAD_CRC)
        return True

    def _reply_error(self, command: int, error_code: int) -> None:
        self._send(build_error_reply_frame(command, error_code, long_header=self.long_header))

    def _send(self, reply: bytes) -> None:
        if self.corrupt_crc_of_next_reply:
            corrupted = bytearray(reply)
            corrupted[-3] ^= 0xFF  # first CRC byte
            reply = bytes(corrupted)
            self.corrupt_crc_of_next_reply = False
        if self.garbage_before_next_reply:
            self._to_host.extend(self.garbage_before_next_reply)
            self.garbage_before_next_reply = b""
        if self.stale_before_next_reply is not None:
            stale_command = self.stale_before_next_reply
            self.stale_before_next_reply = None
            self._to_host.extend(
                build_reply_frame(stale_command, b"\x00", long_header=self.long_header)
            )
        self._to_host.extend(reply)

    def _handle(self, frame: bytes) -> None:
        header_len = LONG_HEADER_LEN if self.long_header else SHORT_HEADER_LEN
        (command,) = struct.unpack_from("<H", frame, 2)
        payload = frame[header_len:-2]
        self.received.append((command, payload))
        self.frames.append(frame)

        if command in self.mute:
            return
        if command in self.error_override:
            self._reply_error(command, self.error_override[command])
            return
        reply_payload, error_code = self._execute(command, payload)
        if error_code is None:
            self._send(build_reply_frame(command, reply_payload, long_header=self.long_header))
        else:
            self._reply_error(command, error_code)

    def _string(self, payload: bytes) -> str | None:
        """Decode a path string; None when this firmware insists on a trailing 00."""
        if self.require_nul and not payload.endswith(b"\x00"):
            return None
        return payload.rstrip(b"\x00").decode("ascii")

    def _lookup(self, path: str) -> str:
        if self.active_volume is None:
            return "no-folder"
        return self.active_volume.lookup(path)

    def _execute(self, command: int, payload: bytes) -> tuple[bytes, int | None]:
        if command == Command.PING_SELF:
            return bytes([self.ping_state]), None
        if command == Command.GETMODEL:
            return self.model, None
        if command == Command.GETAPPVER:
            return bytes(self.firmware), None

        if command == Command.VOLUME:
            if payload not in (b"\x01", b"\x02"):
                return b"", ERR_PARAMETER_RANGE
            self.active_volume = self.volumes[payload[0]]
            return b"", None

        if command == Command.FINDNEXT:
            if not self.matches:
                return b"", self.listing_end_error  # the end of a listing is an error reply
            return self.matches.pop(0), None

        if command == Command.CLOSE:
            was_open = self.open_data is not None
            self.open_data, self.read_pos = None, 0
            # The spec does not know yet whether CLOSE with nothing open is an error.
            return b"", (None if was_open else ERR_FILE_NOT_OPEN)

        if command == Command.READ:
            if self.open_data is None:
                return b"", ERR_FILE_NOT_OPEN
            (count,) = struct.unpack("<H", payload)
            if self.read_error_after is not None and self.read_pos >= self.read_error_after:
                return b"", self.read_error_code  # cut the copy short with another error
            chunk = self.open_data[self.read_pos : self.read_pos + count]
            self.read_pos += len(chunk)
            if not chunk and self.eof_mode == "error":
                return b"", ERR_END_OF_FILE
            return chunk, None

        # The remaining commands carry a path string.
        text = self._string(payload)
        if text is None:
            return b"", ERR_INVALID_NAME

        if command == Command.FINDFIRST:
            return self._findfirst(text)
        if command == Command.OPEN:
            return self._open(text)
        if command == Command.SIZE:
            return self._size(text)
        return b"", ERR_UNKNOWN_ACTION

    def _findfirst(self, text: str) -> tuple[bytes, int | None]:
        folder, _, pattern = text.replace("/", "\\").rpartition("\\")
        if self.active_volume is None or _key(folder) not in self.active_volume.folders:
            return b"", ERR_INVALID_FOLDER
        # "*.*" lists everything, as it does on Windows: a folder name needs no dot.
        matches_everything = pattern == "*.*"
        self.matches = [
            encode_dir_record(entry)
            for entry in self.active_volume.folders[_key(folder)]
            if matches_everything or fnmatch.fnmatch(entry.name.lower(), pattern.lower())
        ]
        if not self.matches:
            return b"", ERR_NOT_FOUND
        return self.matches.pop(0), None

    def _open(self, text: str) -> tuple[bytes, int | None]:
        path, _, mode = text.rpartition(":")
        if not path or mode != "r":
            return b"", ERR_ACCESS_DENIED
        error = {"no-folder": ERR_INVALID_FOLDER, "no-file": ERR_NOT_FOUND, "dir": ERR_INVALID_NAME}
        kind = self._lookup(path)
        if kind in error:
            return b"", error[kind]
        self.open_data, self.read_pos = self._entry(path).data, 0
        return b"", None

    def _size(self, text: str) -> tuple[bytes, int | None]:
        error = {"no-folder": ERR_INVALID_FOLDER, "no-file": ERR_NOT_FOUND, "dir": ERR_INVALID_NAME}
        kind = self._lookup(text)
        if kind in error:
            return b"", error[kind]
        if self.size_reply is not None:
            return self.size_reply, None
        size = len(self._entry(text).data) if self.reported_size is None else self.reported_size
        return struct.pack("<I", size), None

    def _entry(self, path: str) -> FakeEntry:
        folder, _, name = path.replace("/", "\\").rpartition("\\")
        return next(
            entry for entry in self.active_volume.folders[_key(folder)]
            if entry.name.lower() == name.lower()
        )
