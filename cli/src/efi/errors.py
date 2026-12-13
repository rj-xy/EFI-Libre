"""Exceptions and device error codes from the AutoCal V2 file transfer spec."""

from __future__ import annotations

from pathlib import Path

# Device error codes the file tool can meet (spec: Errors and timeouts).
DEVICE_ERROR_CODES: dict[int, str] = {
    # Link and command errors, 0x0100-0x010F
    0x0103: "no CRC",
    0x0104: "bad CRC",
    0x0105: "wrong parameter count",
    0x0106: "parameter out of range",
    0x0107: "message too short",
    0x0108: "message too long",
    0x0109: "unknown command group",
    0x010A: "unknown command action",
    0x010B: "device locked by user PIN",
    0x010C: "device busy (logging or flashing)",
    0x010D: "AutoCal not linked to a FlashScan",
    # Firmware internal errors, 0x00C1-0x00D6
    0x00C2: "sequence error",
    0x00D2: "resource busy",
    0x00D3: "internal timeout",
    0x00D6: "resource not open",
    # File system errors, 0x0180-0x019C
    0x0182: "file system not formatted",
    0x0183: "invalid folder",
    0x0184: "invalid name",
    0x0185: "file or folder not found",
    0x0188: "file not open",
    0x0189: "end of file",
    0x018C: "file locked",
    0x018D: "access denied",
    0x018F: "file system not initialised",
    0x0190: "SD card removed",
    0x0193: "read failure",
    0x0196: "file system busy",
    # SD card hardware errors, 0x0401-0x0418
    0x0402: "no SD card",
    0x0407: "SD card read error",
    0x0408: "SD card timeout",
}

_ERROR_RANGES: tuple[tuple[int, int, str], ...] = (
    (0x0100, 0x010F, "link or command error"),
    (0x00C1, 0x00D6, "firmware internal error"),
    (0x0180, 0x019C, "file system error"),
    (0x0401, 0x0418, "SD card hardware error"),
)

ERR_BAD_CRC = 0x0104
ERR_END_OF_FILE = 0x0189
ERR_INVALID_FOLDER = 0x0183
ERR_INVALID_NAME = 0x0184
ERR_NOT_FOUND = 0x0185
ERR_FILE_NOT_OPEN = 0x0188
ERR_ACCESS_DENIED = 0x018D

# An error reply with one of these codes to a string without a trailing 00 means
# "retry once with the 00 appended" (spec: Strings).
STRING_RETRY_ERROR_CODES = frozenset({ERR_INVALID_FOLDER, ERR_INVALID_NAME, ERR_NOT_FOUND})


def describe_device_error(error_code: int) -> str:
    """Human-readable meaning of a device error code."""
    if error_code in DEVICE_ERROR_CODES:
        return DEVICE_ERROR_CODES[error_code]
    for low, high, label in _ERROR_RANGES:
        if low <= error_code <= high:
            return label
    return "unknown device error"


class AutoCalError(Exception):
    """Base error for all AutoCal CLI failures."""


class DisallowedCommandError(AutoCalError):
    """A frame was requested for a command or payload outside the read-only allow-list."""


class TransportError(AutoCalError):
    """USB or transport-level failure."""


class DeviceNotFoundError(TransportError):
    """No USB device matches, or several do."""


class TransportTimeoutError(TransportError):
    """A read or write timed out."""


class DeviceUnresponsiveError(TransportError):
    """The device answered neither the long-header nor the short-header PING_SELF."""


class ProtocolError(AutoCalError):
    """A reply violates the wire protocol."""


class CrcError(ProtocolError):
    """A reply's CRC-16/ARC does not match."""


class DeviceReplyError(AutoCalError):
    """The device replied with an error frame (command 0xFF00)."""

    def __init__(
        self,
        error_code: int,
        failed_command: int | None = None,
        request_command: int | None = None,
    ) -> None:
        self.error_code = error_code
        self.failed_command = failed_command
        self.request_command = request_command
        self.description = describe_device_error(error_code)
        super().__init__(f"Device error 0x{error_code:04X} ({self.description})")


class DownloadIncompleteError(AutoCalError):
    """READ stopped before it reported end of file.

    The copy may be incomplete. Bytes already received are kept in a .part
    file (partial_path) rather than renamed over the destination.
    """

    def __init__(
        self,
        remote_path: str,
        bytes_received: int,
        blocks_read: int,
        *,
        error_code: int | None = None,
        cause: BaseException | None = None,
        interrupted: bool = False,
    ) -> None:
        self.remote_path = remote_path
        self.bytes_received = bytes_received
        self.blocks_read = blocks_read
        self.error_code = error_code  # device error code READ answered with, if any
        self.cause = cause  # transport or protocol failure, if any
        self.interrupted = interrupted
        self.partial_path: Path | None = None  # set by the client once it decides to keep the file
        super().__init__(remote_path)

    def attach_partial(self, partial_path: Path | None) -> None:
        self.partial_path = partial_path

    def __str__(self) -> str:
        if self.error_code is not None:
            reason = (
                f"READ answered with device error 0x{self.error_code:04X} "
                f"({describe_device_error(self.error_code)})"
            )
        elif self.interrupted:
            reason = "interrupted"
        elif self.cause is not None:
            reason = str(self.cause)
        else:
            reason = "unknown reason"
        kept = (
            f" The {self.bytes_received:,} byte(s) received are kept in {self.partial_path}."
            if self.partial_path is not None
            else ""
        )
        return f"Copy of {self.remote_path} stopped before end of file: {reason}.{kept}"
