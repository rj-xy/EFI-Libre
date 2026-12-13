"""Session layer: one request in flight, reply reading with resynchronisation,
purge on timeout, the long-to-short header fallback and the string-terminator
fallback described in the spec."""

from __future__ import annotations

import math
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Literal

from efi.errors import (
    STRING_RETRY_ERROR_CODES,
    DeviceReplyError,
    DeviceUnresponsiveError,
    ProtocolError,
    TransportError,
    TransportTimeoutError,
)
from efi.framelog import FrameLogger
from efi.protocol import (
    DEFAULT_SLOT,
    DIR_REPLY,
    ERROR_REPLY_CMD,
    FRAME_REJECTED_ERROR_CODES,
    FRAME_SOF,
    REPLY_TRAILER_LEN,
    WRITE_TIMEOUT_MS,
    Command,
    ReplyFrame,
    build_request,
    command_name,
    command_timeout_ms,
    encode_ascii_string,
    header_length,
    parse_error_payload,
    parse_reply_header,
    verify_reply_crc,
)
from efi.transport import Transport

HeaderMode = Literal["auto", "long", "short"]
StringMode = Literal["auto", "none", "nul"]

MAX_RESYNC_ATTEMPTS = 50  # Spec: 50 attempts at most to find the 0x01 start byte
MAX_STALE_FRAMES = 50  # unsolicited or stale frames discarded before giving up on one reply
# A reply may pause for up to one command timeout between bytes, but must finish
# within this many command timeouts in total, so a device that trickles bytes
# cannot hang the tool. Raise --timeout to allow a slower device.
DEFAULT_REPLY_TIMEOUT_FACTOR = 4


@dataclass(frozen=True)
class PingResult:
    """PING_SELF reply."""

    state_byte: int | None  # 0x01, 0x02 or 0xFF: device state, meaning not yet known
    long_header: bool


class FrameSession:
    """Synchronous request/reply exchange over a byte-stream transport."""

    def __init__(
        self,
        transport: Transport,
        *,
        slot: int = DEFAULT_SLOT,
        header_mode: HeaderMode = "auto",
        string_mode: StringMode = "auto",
        timeout_override_ms: int | None = None,
        logger: FrameLogger | None = None,
        clock: Callable[[], float] = time.monotonic,
        reply_timeout_factor: int = DEFAULT_REPLY_TIMEOUT_FACTOR,
    ) -> None:
        if header_mode not in ("auto", "long", "short"):
            raise ValueError(f"header_mode must be auto, long or short, not {header_mode!r}")
        if string_mode not in ("auto", "none", "nul"):
            raise ValueError(f"string_mode must be auto, none or nul, not {string_mode!r}")
        if not 0 <= slot <= 0xFF:
            raise ValueError(f"slot must be 0-255, not {slot}")
        if reply_timeout_factor < 1:
            raise ValueError(f"reply_timeout_factor must be at least 1, not {reply_timeout_factor}")

        self.transport = transport
        self.slot = slot
        self.header_mode: HeaderMode = header_mode
        self.string_mode: StringMode = string_mode
        self.timeout_override_ms = timeout_override_ms
        self.logger = logger if logger is not None else FrameLogger()
        self._clock = clock
        self.reply_timeout_factor = reply_timeout_factor

        self._long_header = header_mode != "short"
        self._nul_terminated = string_mode == "nul"
        self._in_flight = False

    @property
    def long_header(self) -> bool:
        """Header form in use: True for the 12-byte long header."""
        return self._long_header

    @property
    def nul_terminated(self) -> bool:
        """String form in use: True when paths are sent with a trailing 00."""
        return self._nul_terminated

    def _read_exact(self, count: int, idle_timeout_ms: int, overall_deadline: float) -> bytes:
        """Read exactly count bytes.

        Each wait is bounded by idle_timeout_ms, measured from the last byte that
        arrived, so a slow reply completes as long as its gaps stay shorter than
        the command timeout. overall_deadline bounds the whole reply so a device
        that trickles bytes cannot hang the session. The transport is called even
        with a wait of 0 ms, so bytes it has buffered are always delivered.
        """
        buf = bytearray()
        idle_deadline = self._clock() + idle_timeout_ms / 1000.0
        while len(buf) < count:
            now = self._clock()
            idle_left_ms = max(0, math.ceil((idle_deadline - now) * 1000))
            overall_left_ms = max(0, math.ceil((overall_deadline - now) * 1000))
            chunk = self.transport.read(count - len(buf), min(idle_left_ms, overall_left_ms))
            if not chunk:
                if self._clock() >= overall_deadline:
                    raise TransportTimeoutError(
                        f"Reply did not complete within {self.reply_timeout_factor} x "
                        f"{idle_timeout_ms} ms ({len(buf)} of {count} byte(s) received); "
                        "the device is trickling data"
                    )
                raise TransportTimeoutError(
                    f"No reply bytes for {idle_timeout_ms} ms "
                    f"(have {len(buf)} of {count} byte(s))"
                )
            buf.extend(chunk)
            idle_deadline = self._clock() + idle_timeout_ms / 1000.0
        return bytes(buf)

    def _find_frame_start(self, idle_timeout_ms: int, overall_deadline: float) -> None:
        """Discard bytes until the 01 52 pair that starts a reply.

        A 0x01 that is not followed by 0x52 was not a start byte; that second
        byte is examined again, because it may itself be the real 0x01.
        """
        discarded = bytearray()
        sof_seen = False
        while True:
            byte = self._read_exact(1, idle_timeout_ms, overall_deadline)[0]
            if not sof_seen:
                if byte == FRAME_SOF:
                    sof_seen = True
                else:
                    discarded.append(byte)
            elif byte == DIR_REPLY:
                if discarded:
                    self.logger.log_note(
                        f"Resynchronised: discarded {len(discarded)} byte(s) before the "
                        f"reply start: {bytes(discarded).hex(' ')}"
                    )
                return
            else:
                discarded.append(FRAME_SOF)
                sof_seen = byte == FRAME_SOF
                if not sof_seen:
                    discarded.append(byte)
            if len(discarded) > MAX_RESYNC_ATTEMPTS:
                raise ProtocolError(
                    f"More than {MAX_RESYNC_ATTEMPTS} bytes discarded without finding a reply "
                    f"start: {bytes(discarded).hex(' ')}"
                )

    def _read_reply(
        self, cmd: int, timeout_ms: int, overall_deadline: float
    ) -> ReplyFrame:
        header_len = header_length(long_header=self._long_header)

        for _ in range(MAX_STALE_FRAMES):
            self._find_frame_start(timeout_ms, overall_deadline)

            # Step 3: the rest of the header, 10 bytes for long and 6 for short.
            raw_header = bytes([FRAME_SOF, DIR_REPLY]) + self._read_exact(
                header_len - 2, timeout_ms, overall_deadline
            )
            header = parse_reply_header(raw_header, long_header=self._long_header)

            # Step 6: payload, then the 2-byte CRC and the trailing byte the host ignores.
            raw = raw_header + self._read_exact(
                header.payload_len + REPLY_TRAILER_LEN, timeout_ms, overall_deadline
            )

            # Step 4: same code as the request, 0xFF00 for an error, anything else is stale.
            if header.command not in (cmd, ERROR_REPLY_CMD):
                self.logger.log_frame("RX", header.command, raw)
                self.logger.log_note(
                    f"Discarded stale or unsolicited reply {command_name(header.command)} "
                    f"while waiting for {command_name(cmd)}"
                )
                continue

            self.logger.log_frame("RX", header.command, raw)
            frame = verify_reply_crc(raw, long_header=self._long_header)

            if frame.command == ERROR_REPLY_CMD:
                error = parse_error_payload(frame.payload, long_header=self._long_header)
                if error.failed_command is not None and error.failed_command != cmd:
                    self.logger.log_note(
                        f"Error reply names command {command_name(error.failed_command)} "
                        f"but was received after {command_name(cmd)}"
                    )
                raise DeviceReplyError(
                    error.error_code, failed_command=error.failed_command, request_command=cmd
                )
            return frame

        raise ProtocolError(
            f"Discarded {MAX_STALE_FRAMES} stale frames without a reply to {command_name(cmd)}"
        )

    def _recover(self, cmd: int, timeout_ms: int) -> None:
        """After a timeout or a broken frame: purge both FIFOs before the next request."""
        self.logger.log_note(
            f"{command_name(cmd)}: no usable reply within {timeout_ms} ms; purging both FIFOs"
        )
        try:
            self.transport.purge()
        except TransportError as exc:
            self.logger.log_note(f"Purge failed: {exc}")

    def exchange(
        self, cmd: Command, payload: bytes = b"", *, timeout_ms: int | None = None
    ) -> ReplyFrame:
        """Send one request and return its reply. Never more than one request in flight."""
        if self._in_flight:
            raise ProtocolError("One request at a time: a request is already in flight")

        self._in_flight = True
        try:
            # The allow-list is enforced here, in the frame builder, not by the caller.
            frame = build_request(cmd, payload, slot=self.slot, long_header=self._long_header)
            timeout = command_timeout_ms(
                cmd, timeout_ms if timeout_ms is not None else self.timeout_override_ms
            )
            self.logger.log_frame("TX", cmd, frame)
            try:
                self.transport.write(frame, WRITE_TIMEOUT_MS)
                overall_deadline = (
                    self._clock() + (timeout * self.reply_timeout_factor) / 1000.0
                )
                return self._read_reply(cmd, timeout, overall_deadline)
            except (TransportTimeoutError, ProtocolError):
                self._recover(cmd, timeout)
                raise
        finally:
            self._in_flight = False

    def _may_fall_back_to_short_header(self, error: Exception) -> bool:
        """Only in auto mode, only once, and only when the device gave no usable answer.

        A timeout or a broken frame is no usable answer. So is an error reply that
        says the frame could not be parsed (bad CRC, too short, ...): that is how
        old firmware would reject a long header. Any other error reply, such as
        "device busy", is a real answer and is passed on.
        """
        return (
            self.header_mode == "auto"
            and self._long_header
            and (
                not isinstance(error, DeviceReplyError)
                or error.error_code in FRAME_REJECTED_ERROR_CODES
            )
        )

    def ping(self) -> PingResult:
        """PING_SELF. In auto mode this is where the long header falls back to the short one."""
        try:
            reply = self.exchange(Command.PING_SELF)
        except (TransportTimeoutError, ProtocolError, DeviceReplyError) as first_error:
            if not self._may_fall_back_to_short_header(first_error):
                raise
            self.logger.log_note(
                f"PING_SELF with the long header failed ({first_error}); "
                "retrying with the short header"
            )
            self._long_header = False
            try:
                reply = self.exchange(Command.PING_SELF)
            except (TransportTimeoutError, ProtocolError, DeviceReplyError) as second_error:
                # Neither header got a usable answer: leave the session as it was configured.
                self._long_header = True
                if isinstance(second_error, DeviceReplyError):
                    raise
                raise DeviceUnresponsiveError(
                    "Device did not answer PING_SELF with the long header "
                    f"({first_error}) or with the short header ({second_error})"
                ) from second_error
        state = reply.payload[0] if reply.payload else None
        return PingResult(state_byte=state, long_header=self._long_header)

    def path_command(
        self, cmd: Command, text: str, volume: int, *, allow_nul_retry: bool
    ) -> ReplyFrame:
        """Select the volume, then send a command whose payload is a path string.

        VOLUME is sent before every path command. If the device answers a string
        sent without a trailing 00 with 0x0183, 0x0184 or 0x0185, the string is
        retried once with the 00 appended and that form is kept for the session.
        """
        self.exchange(Command.VOLUME, bytes([volume]))
        try:
            return self.exchange(cmd, encode_ascii_string(text, nul_terminated=self._nul_terminated))
        except DeviceReplyError as error:
            may_retry = (
                allow_nul_retry
                and self.string_mode == "auto"
                and not self._nul_terminated
                and error.error_code in STRING_RETRY_ERROR_CODES
            )
            if not may_retry:
                raise
            self.logger.log_note(
                f"{command_name(cmd)} with no string terminator answered 0x{error.error_code:04X}; "
                "retrying once with a trailing 00"
            )
            self._nul_terminated = True
            self.exchange(Command.VOLUME, bytes([volume]))
            return self.exchange(cmd, encode_ascii_string(text, nul_terminated=True))

    def close_quietly(self, reason: str) -> bool:
        """CLOSE the open file. Its error reply is ignored. False when the device stayed silent."""
        try:
            self.exchange(Command.CLOSE)
        except DeviceReplyError as error:
            self.logger.log_note(
                f"CLOSE ({reason}) answered 0x{error.error_code:04X} {error.description}: ignored"
            )
        except TransportError as error:
            self.logger.log_note(f"CLOSE ({reason}) failed: {error}")
            return False
        return True
