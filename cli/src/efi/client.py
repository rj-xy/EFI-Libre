"""Read-only operations on the AutoCal V2: identify, list a folder, download a file.

Sequences follow the spec's "Download sequence" section. Every path command is
preceded by VOLUME, the end of a listing is an error reply, the end of a file is
a zero-length reply or error 0x0189, SIZE is advisory until confirmed by capture,
and CLOSE is sent at the end whatever happened.
"""

from __future__ import annotations

import os
import struct
import tempfile
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from efi.errors import (
    ERR_END_OF_FILE,
    ERR_NOT_FOUND,
    AutoCalError,
    DeviceReplyError,
    DownloadIncompleteError,
    ProtocolError,
    TransportError,
)
from efi.framelog import FrameLogger
from efi.protocol import (
    AUTOCAL_MODEL,
    DEFAULT_READ_BLOCK_SIZE,
    MAX_PAYLOAD_LEN,
    Command,
    DirectoryEntry,
    FirmwareVersion,
    build_findfirst_pattern,
    normalize_remote_path,
    parse_app_version_reply,
    parse_directory_record,
    parse_model_reply,
    parse_size_reply,
    volume_for_path,
)
from efi.session import FrameSession

MAX_LIST_ENTRIES = 100_000  # a listing that never ends is stopped here
MAX_DOWNLOAD_BYTES = 2 * 1024 * 1024 * 1024  # 2 GiB hard guard against a device that never ends


@dataclass(frozen=True)
class ConnectResult:
    """What the device said about itself at the start of a session."""

    ping_state: int | None  # PING_SELF reply byte: 0x01, 0x02 or 0xFF (meaning not yet known)
    model_code: str
    model_name: str
    long_header: bool

    @property
    def is_autocal_v2(self) -> bool:
        return self.model_code == AUTOCAL_MODEL


@dataclass(frozen=True)
class DeviceInfo:
    """Result of `info`."""

    ping_state: int | None
    model_code: str
    model_name: str
    firmware_version: FirmwareVersion
    long_header: bool


@dataclass(frozen=True)
class ListResult:
    """Result of `ls`: directory records plus the error code that ended FINDNEXT."""

    entries: list[DirectoryEntry]
    end_error_code: int | None  # None only when MAX_LIST_ENTRIES stopped the loop
    end_error_description: str | None

    @property
    def ended_normally(self) -> bool:
        return self.end_error_code == ERR_NOT_FOUND


@dataclass(frozen=True)
class SizeInfo:
    """What SIZE said. The reply layout is TBD in the spec, so this is advisory."""

    reported: int | None  # the 4-byte count, when the reply had the guessed layout
    reply_len: int | None  # payload length of a normal reply
    error_code: int | None  # error code when SIZE answered with an error reply
    problem: str | None  # why the size is unknown, when it is


@dataclass(frozen=True)
class DownloadResult:
    """A completed copy: READ ended on 0 bytes or on error 0x0189."""

    remote_path: str
    local_path: Path
    size: SizeInfo
    bytes_written: int
    blocks_read: int
    eof_error_code: int | None  # 0x0189 when READ ended on it; None for a zero-length reply
    close_ok: bool  # False when the final CLOSE got no reply at all


class AutoCalClient:
    """Read-only operations built on a FrameSession."""

    def __init__(
        self,
        session: FrameSession,
        *,
        read_block_size: int = DEFAULT_READ_BLOCK_SIZE,
        volume_override: int | None = None,
    ) -> None:
        if not 1 <= read_block_size <= MAX_PAYLOAD_LEN:
            raise ValueError(f"read_block_size must be 1-{MAX_PAYLOAD_LEN}, got {read_block_size}")
        if volume_override is not None and volume_override not in (1, 2):
            raise ValueError(f"volume_override must be 1 or 2, got {volume_override}")
        self.session = session
        self.read_block_size = read_block_size
        self.volume_override = volume_override
        self.last_connect: ConnectResult | None = None  # set by connect()

    @property
    def logger(self) -> FrameLogger:
        return self.session.logger

    def volume_for(self, remote_path: str) -> int:
        """Volume byte for a path: the override if given, else from the path prefix."""
        if self.volume_override is not None:
            return self.volume_override
        return volume_for_path(remote_path)

    def connect(self) -> ConnectResult:
        """PING_SELF (with the header fallback) and GETMODEL. Both read-only."""
        ping = self.session.ping()
        reply = self.session.exchange(Command.GETMODEL)
        model_code, model_name = parse_model_reply(reply.payload)
        self.last_connect = ConnectResult(
            ping_state=ping.state_byte,
            model_code=model_code,
            model_name=model_name,
            long_header=ping.long_header,
        )
        return self.last_connect

    def info(self) -> DeviceInfo:
        """Model and firmware version."""
        connect = self.connect()
        reply = self.session.exchange(Command.GETAPPVER)
        return DeviceInfo(
            ping_state=connect.ping_state,
            model_code=connect.model_code,
            model_name=connect.model_name,
            firmware_version=parse_app_version_reply(reply.payload),
            long_header=connect.long_header,
        )

    def list_dir(self, folder: str) -> ListResult:
        """List one folder: VOLUME, FINDFIRST, then FINDNEXT until an error reply.

        0x0185 is the expected way for a listing to end. Any other code is
        returned to the caller in ListResult so it can be shown.
        """
        norm = normalize_remote_path(folder)
        volume = self.volume_for(norm)
        self.connect()

        first = self.session.path_command(
            Command.FINDFIRST, build_findfirst_pattern(norm), volume, allow_nul_retry=True
        )
        entries = [parse_directory_record(first.payload)]

        while len(entries) < MAX_LIST_ENTRIES:
            try:
                reply = self.session.exchange(Command.FINDNEXT)
            except DeviceReplyError as error:
                self.logger.log_note(
                    f"Listing of {norm} ended after {len(entries)} entry/entries with "
                    f"error reply 0x{error.error_code:04X} ({error.description})"
                )
                return ListResult(
                    entries=entries,
                    end_error_code=error.error_code,
                    end_error_description=error.description,
                )
            entries.append(parse_directory_record(reply.payload))

        self.logger.log_note(f"Listing of {norm} stopped at {MAX_LIST_ENTRIES} entries")
        return ListResult(entries=entries, end_error_code=None, end_error_description=None)

    def _query_size(self, remote_path: str, volume: int) -> SizeInfo:
        """Send SIZE. Its reply layout is TBD, so nothing here may stop the copy."""
        try:
            reply = self.session.path_command(
                Command.SIZE, remote_path, volume, allow_nul_retry=False
            )
        except DeviceReplyError as error:
            note = f"error reply 0x{error.error_code:04X} ({error.description})"
            return SizeInfo(None, None, error.error_code, f"SIZE answered with {note}")
        except (TransportError, ProtocolError) as error:
            return SizeInfo(None, None, None, f"SIZE failed: {error}")

        reported = parse_size_reply(reply.payload)
        if reported is None:
            return SizeInfo(
                None, len(reply.payload), None,
                f"SIZE replied with {len(reply.payload)} byte(s), not the guessed 4-byte count",
            )
        return SizeInfo(reported, len(reply.payload), None, None)

    def _read_open_file(
        self,
        out,
        remote_path: str,
        size: SizeInfo,
        progress: Callable[[int, int | None], None] | None,
    ) -> tuple[int, int, int | None]:
        """READ until 0 bytes or error 0x0189. Returns (bytes, blocks, eof error code).

        Any other READ error reply, and any transport or protocol failure, means
        the copy may be incomplete and raises DownloadIncompleteError.
        """
        request = struct.pack("<H", self.read_block_size)
        total = 0
        blocks = 0

        while True:
            try:
                reply = self.session.exchange(Command.READ, request)
            except DeviceReplyError as error:
                if error.error_code == ERR_END_OF_FILE:
                    self.logger.log_note(
                        f"READ answered 0x{error.error_code:04X} ({error.description}); "
                        "the copy is complete"
                    )
                    return total, blocks, error.error_code
                self.logger.log_note(
                    f"READ answered 0x{error.error_code:04X} ({error.description}); "
                    "the copy may be incomplete"
                )
                raise DownloadIncompleteError(
                    remote_path, total, blocks, error_code=error.error_code
                ) from error
            except KeyboardInterrupt:
                raise DownloadIncompleteError(
                    remote_path, total, blocks, interrupted=True
                ) from None
            except (TransportError, ProtocolError) as error:
                raise DownloadIncompleteError(remote_path, total, blocks, cause=error) from error

            chunk = reply.payload
            if not chunk:
                return total, blocks, None  # 0 bytes = end of file
            if total + len(chunk) > MAX_DOWNLOAD_BYTES:
                raise DownloadIncompleteError(
                    remote_path, total, blocks,
                    cause=ProtocolError(
                        f"READ returned more than {MAX_DOWNLOAD_BYTES} bytes without reporting "
                        "end of file"
                    ),
                )
            if out is not None:
                out.write(chunk)
            total += len(chunk)
            blocks += 1
            if progress is not None:
                progress(total, size.reported)

    def download_file(
        self,
        remote_path: str,
        local_path: str | Path,
        *,
        overwrite: bool = False,
        write_file: bool = True,
        progress: Callable[[int, int | None], None] | None = None,
    ) -> DownloadResult:
        """Copy one file to a temporary file and rename it when READ reports end of file.

        Complete when READ returns 0 bytes or error 0x0189: the file is renamed
        into place whatever SIZE said (a difference is only reported). Any other
        READ error keeps the received bytes in the .part file and raises
        DownloadIncompleteError.
        """
        norm = normalize_remote_path(remote_path)
        volume = self.volume_for(norm)
        dest = Path(local_path)
        if write_file and dest.exists() and not overwrite:
            raise AutoCalError(f"{dest} already exists. Pass --force to replace it.")

        self.connect()
        # 1. CLOSE first: a file may still be open. Its error reply (0x0188) is ignored.
        self.session.close_quietly("before opening")

        tmp_path: Path | None = None
        keep_partial = False
        try:
            # 2-3. VOLUME, then OPEN in read mode.
            self.session.path_command(Command.OPEN, f"{norm}:r", volume, allow_nul_retry=True)
            # 4-5. VOLUME, then SIZE: advisory only.
            size = self._query_size(norm, volume)
            if size.problem is not None:
                self.logger.log_note(f"{size.problem} for {norm}; the size will not be checked")

            out = None
            if write_file:
                dest.parent.mkdir(parents=True, exist_ok=True)
                out = tempfile.NamedTemporaryFile(
                    mode="wb",
                    dir=dest.parent,
                    prefix=f".{dest.name}.",
                    suffix=".part",
                    delete=False,
                )
                tmp_path = Path(out.name)

            try:
                # 6. READ until 0 bytes or 0x0189.
                total, blocks, eof_error_code = self._read_open_file(out, norm, size, progress)
            except DownloadIncompleteError as error:
                # "Keep the file": an empty one is not worth keeping.
                keep_partial = write_file and error.bytes_received > 0
                error.attach_partial(tmp_path if keep_partial else None)
                raise
            finally:
                if out is not None:
                    out.close()

            if write_file:
                # Same directory as the destination, so the rename is atomic.
                os.replace(tmp_path, dest)
                tmp_path = None
        finally:
            # 7. CLOSE, sent even when a step above failed. Its error reply is ignored.
            close_ok = self.session.close_quietly("after the copy")
            if tmp_path is not None and not keep_partial:
                tmp_path.unlink(missing_ok=True)

        return DownloadResult(
            remote_path=norm,
            local_path=dest,
            size=size,
            bytes_written=total,
            blocks_read=blocks,
            eof_error_code=eof_error_code,
            close_ok=close_ok,
        )
