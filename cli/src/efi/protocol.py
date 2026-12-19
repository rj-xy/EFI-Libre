"""Wire protocol for EFILive AutoCal V2 file transfer.

CRC-16/ARC, request and reply framing (12-byte long and 8-byte short headers),
a strict read-only command allow-list, error-reply decoding and directory-record
parsing, as described in docs/autocal-v2-file-transfer-spec.md. This module has
no USB or command-line code in it.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass
from datetime import datetime
from enum import IntEnum

from efi.errors import CrcError, DisallowedCommandError, ProtocolError

FRAME_SOF = 0x01
DIR_REQUEST = 0x54  # ASCII 'T'
DIR_REPLY = 0x52  # ASCII 'R'
ERROR_REPLY_CMD = 0xFF00

LONG_HEADER_LEN = 12
SHORT_HEADER_LEN = 8
REPLY_TRAILER_LEN = 3  # 2-byte CRC plus 1 trailing byte that the host ignores

MAX_PAYLOAD_LEN = 0xC000  # 49,152: a reply length above this is a protocol error
DEFAULT_SLOT = 7  # HAPI numbers AutoCal devices 7-11 (FlashScan 2-6)
DEFAULT_READ_BLOCK_SIZE = 16384  # what Explorer asks READ for

VOLUME_CONFIG = 0x01  # \EFILive\Config
VOLUME_DATA = 0x02  # \EFILive\Scan, \EFILive\Tune, \EFILive\Trace

DIR_RECORD_LEN = 124
ATTR_HIDDEN = 0x02
ATTR_SYSTEM = 0x04
ATTR_DIRECTORY = 0x10

# HAPI clamps every FTDI read timeout to 250-65,535 ms and gives up writing after 1,000 ms.
MIN_TIMEOUT_MS = 250
MAX_TIMEOUT_MS = 65535
RECOMMENDED_TIMEOUT_MS = 5000  # "5,000 ms per reply" recommended for the Linux tool
WRITE_TIMEOUT_MS = 1000

MODEL_NAMES: dict[str, str] = {
    "ACV2": "EFILive AutoCal V2",
    "FSV2": "EFILive FlashScan V2",
}
AUTOCAL_MODEL = "ACV2"

# Link errors that mean "I could not parse the frame you sent": no CRC, bad CRC,
# wrong parameter count, message too short, message too long. HAPI treats "no
# valid reply" to the first PING_SELF as the signal to retry with the short header;
# these are the error replies that amount to the same thing. Busy (0x010C), locked
# (0x010B) and not-linked (0x010D) are real answers and are not in the set.
FRAME_REJECTED_ERROR_CODES = frozenset({0x0103, 0x0104, 0x0105, 0x0107, 0x0108})


class Command(IntEnum):
    """Every command this tool may transmit. There is no way to add to it at run time."""

    PING_SELF = 0x8100
    GETMODEL = 0x8201
    GETAPPVER = 0x8205
    OPEN = 0x8506
    CLOSE = 0x8507
    READ = 0x8508
    FINDFIRST = 0x850B
    FINDNEXT = 0x850C
    SIZE = 0x850D
    VOLUME = 0x850F


ALLOWED_COMMANDS: frozenset[int] = frozenset(int(cmd) for cmd in Command)
_EMPTY_PAYLOAD_COMMANDS: frozenset[int] = frozenset(
    int(cmd) for cmd in (Command.PING_SELF, Command.GETMODEL, Command.GETAPPVER,
                         Command.FINDNEXT, Command.CLOSE)
)
_STRING_COMMANDS: frozenset[int] = frozenset(
    int(cmd) for cmd in (Command.FINDFIRST, Command.SIZE)
)

# Per-command timeouts from the spec's command table, in milliseconds.
SPEC_TIMEOUTS_MS: dict[int, int] = {
    int(Command.PING_SELF): 5000,
    int(Command.GETMODEL): 5000,
    int(Command.GETAPPVER): 100,
    int(Command.VOLUME): 10000,
    int(Command.FINDFIRST): 2500,
    int(Command.FINDNEXT): 2500,
    int(Command.OPEN): 10000,
    int(Command.SIZE): 12500,
    int(Command.READ): 2500,
    int(Command.CLOSE): 10000,
}


def command_name(cmd: int) -> str:
    """Human-readable command name for logs and error messages."""
    if cmd == ERROR_REPLY_CMD:
        return "ERROR"
    try:
        return Command(cmd).name
    except ValueError:
        return f"0x{cmd:04X}"


def clamp_timeout_ms(timeout_ms: int) -> int:
    """Clamp a timeout to HAPI's 250-65,535 ms range."""
    return max(MIN_TIMEOUT_MS, min(MAX_TIMEOUT_MS, int(timeout_ms)))


def command_timeout_ms(cmd: int, override_ms: int | None = None) -> int:
    """Reply timeout for one command.

    An explicit override wins. Otherwise the spec's per-command value is raised
    to the recommended 5,000 ms floor, so a slow flash file system is not cut off.
    """
    if override_ms is not None:
        return clamp_timeout_ms(override_ms)
    return clamp_timeout_ms(max(RECOMMENDED_TIMEOUT_MS, SPEC_TIMEOUTS_MS.get(int(cmd), 0)))


def _make_crc16_arc_table() -> tuple[int, ...]:
    """Reflected CRC-16 table for polynomial 0xA001 (0x8005 reflected)."""
    table: list[int] = []
    for i in range(256):
        crc = i
        for _ in range(8):
            crc = (crc >> 1) ^ 0xA001 if crc & 1 else crc >> 1
        table.append(crc)
    return tuple(table)


CRC16_ARC_TABLE: tuple[int, ...] = _make_crc16_arc_table()


def crc16_arc(data: bytes | bytearray | memoryview) -> int:
    """CRC-16/ARC: poly 0x8005 (reflected 0xA001), init 0x0000, refin/refout, no xorout."""
    crc = 0
    table = CRC16_ARC_TABLE
    for byte in data:
        crc = (crc >> 8) ^ table[(crc ^ byte) & 0xFF]
    return crc


def _reject_non_ascii_payload(cmd: int, payload: bytes) -> None:
    """Path strings must be printable ASCII with at most one trailing NUL."""
    body = payload[:-1] if payload.endswith(b"\x00") else payload
    if any(byte < 0x20 or byte > 0x7E for byte in body):
        raise DisallowedCommandError(
            f"{command_name(cmd)} payload must be printable ASCII: {payload!r}"
        )


def _validate_request_safety(cmd: int, payload: bytes) -> None:
    """Enforce the read-only allow-list and the safe payload for each command."""
    if cmd not in ALLOWED_COMMANDS:
        raise DisallowedCommandError(
            f"Refusing to build a frame for command 0x{cmd:04X}: not on the read-only allow-list"
        )
    if len(payload) > MAX_PAYLOAD_LEN:
        raise ProtocolError(
            f"Request payload of {len(payload)} bytes exceeds the {MAX_PAYLOAD_LEN} byte limit"
        )

    if cmd in _EMPTY_PAYLOAD_COMMANDS and payload:
        raise ProtocolError(f"{command_name(cmd)} takes no payload")

    if cmd == Command.VOLUME:
        if payload not in (bytes([VOLUME_CONFIG]), bytes([VOLUME_DATA])):
            raise DisallowedCommandError(
                f"VOLUME payload must be 0x01 (CONFIG) or 0x02 (DATA), got {payload.hex(' ')}"
            )

    elif cmd == Command.OPEN:
        _reject_non_ascii_payload(cmd, payload)
        try:
            text = payload.decode("ascii")
        except UnicodeDecodeError as exc:  # unreachable after the ASCII check, kept as a guard
            raise DisallowedCommandError("OPEN payload must be ASCII") from exc
        if text.endswith("\x00"):
            text = text[:-1]
        path, sep, mode = text.rpartition(":")
        if not sep or not path:
            raise DisallowedCommandError("OPEN payload must be '<path>:r'")
        if mode != "r":
            raise DisallowedCommandError(
                f"Refusing OPEN with mode {mode!r}: only read mode 'r' is allowed"
            )

    elif cmd in _STRING_COMMANDS:
        _reject_non_ascii_payload(cmd, payload)

    elif cmd == Command.READ:
        if len(payload) != 2:
            raise ProtocolError(f"READ payload must be a 2-byte count, got {len(payload)} bytes")
        (count,) = struct.unpack("<H", payload)
        if not 1 <= count <= MAX_PAYLOAD_LEN:
            raise ProtocolError(f"READ byte count must be 1-{MAX_PAYLOAD_LEN}, got {count}")


def build_request(
    cmd: int,
    payload: bytes = b"",
    *,
    slot: int = DEFAULT_SLOT,
    long_header: bool = True,
    arg: int = 0,
) -> bytes:
    """Build one complete request frame: header, payload, CRC-16/ARC (low byte first).

    Raises DisallowedCommandError for anything not on the read-only allow-list.
    """
    cmd_int = int(cmd)
    _validate_request_safety(cmd_int, payload)
    if not 0 <= slot <= 0xFF:
        raise ValueError(f"Slot byte must be 0-255, got {slot}")
    if not 0 <= arg <= 0xFFFFFFFF:
        raise ValueError(f"Header argument must fit in 32 bits, got {arg}")

    if long_header:
        header = struct.pack(
            "<BBHBBIH", FRAME_SOF, DIR_REQUEST, cmd_int, slot, 0x00, arg, len(payload)
        )
    else:
        header = struct.pack(
            "<BBHBBH", FRAME_SOF, DIR_REQUEST, cmd_int, slot, 0x00, len(payload)
        )

    body = header + payload
    return body + struct.pack("<H", crc16_arc(body))


def build_reply_frame(
    cmd: int,
    payload: bytes = b"",
    *,
    slot: int = DEFAULT_SLOT,
    long_header: bool = True,
    trailing_byte: int = 0x00,
) -> bytes:
    """Build a reply frame the way the device does. Used by the dry run and the fake device."""
    if long_header:
        header = struct.pack(
            "<BBHBBIH", FRAME_SOF, DIR_REPLY, int(cmd), slot, 0x00, 0, len(payload)
        )
    else:
        header = struct.pack("<BBHBBH", FRAME_SOF, DIR_REPLY, int(cmd), slot, 0x00, len(payload))
    body = header + payload
    return body + struct.pack("<HB", crc16_arc(body), trailing_byte)


def build_error_reply_frame(
    failed_cmd: int,
    error_code: int,
    *,
    slot: int = DEFAULT_SLOT,
    long_header: bool = True,
) -> bytes:
    """Build a 0xFF00 error reply: long header carries (failed command, error code)."""
    if long_header:
        payload = struct.pack("<HH", int(failed_cmd), int(error_code))
    else:
        payload = struct.pack("<H", int(error_code))
    return build_reply_frame(ERROR_REPLY_CMD, payload, slot=slot, long_header=long_header)


def header_length(*, long_header: bool) -> int:
    """Header size for the long (12) or short (8) header."""
    return LONG_HEADER_LEN if long_header else SHORT_HEADER_LEN


@dataclass(frozen=True)
class ReplyHeader:
    """Parsed reply header."""

    command: int
    slot: int
    arg: int
    payload_len: int
    long_header: bool


@dataclass(frozen=True)
class ReplyFrame:
    """A complete reply: header, payload, CRC and the trailing byte."""

    command: int
    slot: int
    arg: int
    payload: bytes
    crc: int
    trailing_byte: int
    long_header: bool
    raw: bytes


@dataclass(frozen=True)
class ErrorReply:
    """Payload of a 0xFF00 error reply."""

    error_code: int
    failed_command: int | None  # None with the short header, which carries only the error code


def parse_reply_header(header: bytes, *, long_header: bool = True) -> ReplyHeader:
    """Parse the first 12 (long) or 8 (short) bytes of a reply."""
    expected_len = header_length(long_header=long_header)
    if len(header) != expected_len:
        raise ProtocolError(f"Reply header is {len(header)} bytes, expected {expected_len}")
    if header[0] != FRAME_SOF or header[1] != DIR_REPLY:
        raise ProtocolError(
            f"Reply starts with {header[:2].hex(' ')}, expected 01 52"
        )

    if long_header:
        _, _, cmd, slot, _reserved, arg, payload_len = struct.unpack("<BBHBBIH", header)
    else:
        _, _, cmd, slot, _reserved, payload_len = struct.unpack("<BBHBBH", header)
        arg = 0

    if payload_len > MAX_PAYLOAD_LEN:
        raise ProtocolError(
            f"Reply payload length {payload_len} is above the {MAX_PAYLOAD_LEN} protocol limit"
        )
    return ReplyHeader(command=cmd, slot=slot, arg=arg, payload_len=payload_len,
                       long_header=long_header)


def verify_reply_crc(frame_bytes: bytes, *, long_header: bool) -> ReplyFrame:
    """Check a complete reply's CRC and split it into its parts."""
    hdr = parse_reply_header(frame_bytes[: header_length(long_header=long_header)],
                             long_header=long_header)
    payload_end = header_length(long_header=long_header) + hdr.payload_len
    if len(frame_bytes) != payload_end + REPLY_TRAILER_LEN:
        raise ProtocolError(
            f"Reply frame is {len(frame_bytes)} bytes, expected {payload_end + REPLY_TRAILER_LEN}"
        )

    (received_crc,) = struct.unpack("<H", frame_bytes[payload_end : payload_end + 2])
    computed_crc = crc16_arc(frame_bytes[:payload_end])
    if received_crc != computed_crc:
        raise CrcError(
            f"Reply CRC for {command_name(hdr.command)} is 0x{received_crc:04X}, "
            f"computed 0x{computed_crc:04X}"
        )

    return ReplyFrame(
        command=hdr.command,
        slot=hdr.slot,
        arg=hdr.arg,
        payload=bytes(frame_bytes[header_length(long_header=long_header) : payload_end]),
        crc=received_crc,
        trailing_byte=frame_bytes[-1],
        long_header=long_header,
        raw=bytes(frame_bytes),
    )


def parse_error_payload(payload: bytes, *, long_header: bool = True) -> ErrorReply:
    """Decode a 0xFF00 reply payload."""
    if long_header:
        if len(payload) < 4:
            raise ProtocolError(
                f"Error reply payload is {len(payload)} bytes, expected 4 (command, error code)"
            )
        failed_cmd, error_code = struct.unpack("<HH", payload[:4])
        return ErrorReply(error_code=error_code, failed_command=failed_cmd)

    if len(payload) < 2:
        raise ProtocolError(
            f"Error reply payload is {len(payload)} bytes, expected 2 (error code)"
        )
    (error_code,) = struct.unpack("<H", payload[:2])
    return ErrorReply(error_code=error_code, failed_command=None)


def encode_ascii_string(text: str, *, nul_terminated: bool = False) -> bytes:
    """Encode a path as ASCII bytes, optionally with the trailing 00 terminator."""
    for ch in text:
        if not 0x20 <= ord(ch) <= 0x7E:
            raise ValueError(
                f"Path contains a character that cannot be sent ({ch!r}); "
                "use printable ASCII only"
            )
    return text.encode("ascii") + (b"\x00" if nul_terminated else b"")


def normalize_remote_path(remote_path: str) -> str:
    """Accept '/EFILive/Scan' or '\\EFILive\\Scan' and return the backslash form."""
    if not remote_path:
        raise ValueError("Remote path must not be empty")
    normalized = remote_path.replace("/", "\\")
    encode_ascii_string(normalized)
    if not normalized.startswith("\\"):
        normalized = "\\" + normalized
    while len(normalized) > 1 and normalized.endswith("\\"):
        normalized = normalized[:-1]
    return normalized


def volume_for_path(remote_path: str) -> int:
    """Pick the volume byte from the path prefix: 01 for \\EFILive\\Config, 02 for DATA folders."""
    lower = normalize_remote_path(remote_path).lower()
    if lower == "\\efilive\\config" or lower.startswith("\\efilive\\config\\"):
        return VOLUME_CONFIG
    for data_folder in ("\\efilive\\scan", "\\efilive\\tune", "\\efilive\\trace"):
        if lower == data_folder or lower.startswith(data_folder + "\\"):
            return VOLUME_DATA
    raise ValueError(
        f"Cannot tell which volume holds {remote_path!r}. Known prefixes: \\EFILive\\Config "
        "(volume 1), \\EFILive\\Scan, \\EFILive\\Tune, \\EFILive\\Trace (volume 2). "
        "Pass --volume 1 or --volume 2 to choose."
    )


def build_findfirst_pattern(folder: str) -> str:
    """Explorer's listing pattern: the folder followed by '/*.*' (forward slash)."""
    if "*" in folder or "?" in folder:
        return normalize_remote_path(folder)
    norm = normalize_remote_path(folder)
    return "\\*.*" if norm == "\\" else f"{norm}/*.*"


def _decode_cstr(buf: bytes) -> str:
    """Decode a NUL-terminated 8-bit string slice."""
    end = buf.find(0)
    return bytes(buf[: end] if end != -1 else buf).decode("latin-1")


def decode_fat_datetime(raw: int) -> datetime | None:
    """Decode the directory record's date and time (offset 0x04): FAT packed format.

    High 16 bits date (bits 15-9 year since 1980, 8-5 month, 4-0 day), low 16 bits time
    (15-11 hour, 10-5 minute, 4-0 seconds / 2). Confirmed on an AutoCal V2 (firmware 2.07.139,
    2026-12-19). The device clock has no time zone, so the result is naive. None when the
    value is not a real date and time (0 on folders some devices never stamped, for example).
    """
    date, time = raw >> 16, raw & 0xFFFF
    try:
        return datetime(
            1980 + (date >> 9), (date >> 5) & 0x0F, date & 0x1F,
            time >> 11, (time >> 5) & 0x3F, (time & 0x1F) * 2,
        )
    except ValueError:
        return None


@dataclass(frozen=True)
class DirectoryEntry:
    """One 124-byte FINDFIRST/FINDNEXT record."""

    name: str
    size: int
    attributes: int
    raw_datetime: int
    extra_u32: int
    col1: str
    col2: str
    col3: str

    @property
    def is_dir(self) -> bool:
        return bool(self.attributes & ATTR_DIRECTORY)

    @property
    def is_hidden(self) -> bool:
        return bool(self.attributes & ATTR_HIDDEN)

    @property
    def is_system(self) -> bool:
        return bool(self.attributes & ATTR_SYSTEM)

    @property
    def modified(self) -> datetime | None:
        """Date and time last written, by the device's clock; None when not a valid date."""
        return decode_fat_datetime(self.raw_datetime)

    @property
    def is_dot_entry(self) -> bool:
        return self.name in (".", "..")

    @property
    def attr_flags(self) -> str:
        flags = "".join(
            letter for letter, on in (("D", self.is_dir), ("H", self.is_hidden), ("S", self.is_system))
            if on
        )
        return flags or "-"


def parse_directory_record(payload: bytes) -> DirectoryEntry:
    """Parse a directory record. Explorer zero-fills short replies and copies at most 124 bytes."""
    buf = (payload + b"\x00" * DIR_RECORD_LEN)[:DIR_RECORD_LEN]
    size, raw_datetime, extra_u32, attributes, _unused = struct.unpack("<IIIBB", buf[:14])
    return DirectoryEntry(
        name=_decode_cstr(buf[0x0E:0x4E]),
        size=size,
        attributes=attributes,
        raw_datetime=raw_datetime,
        extra_u32=extra_u32,
        col1=_decode_cstr(buf[0x4E:0x60]),
        col2=_decode_cstr(buf[0x60:0x6C]),
        col3=_decode_cstr(buf[0x6C:0x79]),
    )


@dataclass(frozen=True)
class FirmwareVersion:
    """GETAPPVER reply: byte 0 unused, 1 major, 2 minor, 3 build."""

    major: int
    minor: int
    build: int

    def __str__(self) -> str:
        return f"{self.major}.{self.minor:02d}.{self.build:03d}"


def parse_model_reply(payload: bytes) -> tuple[str, str]:
    """GETMODEL reply as (model code, full name). HAPI trims surrounding whitespace."""
    code = _decode_cstr(payload).strip()
    return code, MODEL_NAMES.get(code, "unknown model")


def parse_app_version_reply(payload: bytes) -> FirmwareVersion:
    """Parse the 4-byte GETAPPVER reply."""
    if len(payload) < 4:
        raise ProtocolError(f"Firmware version reply is {len(payload)} bytes, expected 4")
    return FirmwareVersion(major=payload[1], minor=payload[2], build=payload[3])


def parse_size_reply(payload: bytes) -> int | None:
    """Parse a SIZE reply if it has the guessed 4-byte u32 LE layout, else None.

    The spec marks SIZE's reply TBD (Explorer sends SIZE but never reads it).
    """
    if len(payload) != 4:
        return None
    (size,) = struct.unpack("<I", payload)
    return size
