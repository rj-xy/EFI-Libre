"""Session layer: reply reading with resynchronisation, purge, header and string fallbacks."""

from __future__ import annotations

import pytest

from efi.errors import (
    ERR_END_OF_FILE,
    ERR_INVALID_NAME,
    ERR_NOT_FOUND,
    CrcError,
    DeviceReplyError,
    DeviceUnresponsiveError,
    DisallowedCommandError,
    ProtocolError,
    TransportTimeoutError,
)
from efi.framelog import FrameLogger
from efi.protocol import (
    ALLOWED_COMMANDS,
    LONG_HEADER_LEN,
    SHORT_HEADER_LEN,
    VOLUME_DATA,
    Command,
    crc16_arc,
)
from efi.session import FrameSession

SCAN_PATTERN = rb"\EFILive\Scan/*.*"
SCAN_PATTERN_NUL = SCAN_PATTERN + b"\x00"


class TestExchange:
    def test_ping_and_model(self, make_session) -> None:
        session, _ = make_session()
        ping = session.ping()
        assert (ping.state_byte, ping.long_header) == (0x01, True)
        reply = session.exchange(Command.GETMODEL)
        assert (reply.command, reply.payload) == (Command.GETMODEL, b"ACV2")

    def test_every_frame_sent_is_well_formed_and_allowed(self, make_session) -> None:
        session, device = make_session()
        for command in (Command.PING_SELF, Command.GETMODEL, Command.GETAPPVER):
            session.exchange(command)
        session.exchange(Command.VOLUME, b"\x02")
        assert [command for command, _ in device.received] == [
            Command.PING_SELF, Command.GETMODEL, Command.GETAPPVER, Command.VOLUME,
        ]
        assert set(device.commands_received()) <= ALLOWED_COMMANDS
        for frame in device.frames:
            assert frame[:2] == b"\x01\x54"
            assert frame[-2:] == crc16_arc(frame[:-2]).to_bytes(2, "little")
            assert len(frame) == LONG_HEADER_LEN + int.from_bytes(frame[10:12], "little") + 2

    def test_disallowed_command_never_reaches_the_transport(self, make_session) -> None:
        session, device = make_session()
        for code in (0x8509, 0x8510, 0x8001, 0x8604, 0x8800, 0xFF00):
            with pytest.raises(DisallowedCommandError):
                session.exchange(code)
        with pytest.raises(DisallowedCommandError):
            session.exchange(Command.OPEN, rb"\EFILive\Scan\LOG001.efi:w+")
        assert device.received == []

    def test_one_request_in_flight(self, make_session) -> None:
        session, device = make_session()
        session.exchange(Command.PING_SELF)
        session._in_flight = True  # as it is while a reply is being read
        with pytest.raises(ProtocolError, match="One request at a time"):
            session.exchange(Command.GETMODEL)
        assert len(device.received) == 1

    def test_error_reply_becomes_an_exception(self, make_session) -> None:
        session, device = make_session()
        device.error_override[Command.FINDNEXT] = ERR_NOT_FOUND
        with pytest.raises(DeviceReplyError) as info:
            session.exchange(Command.FINDNEXT)
        assert info.value.error_code == ERR_NOT_FOUND
        assert info.value.failed_command == Command.FINDNEXT
        assert info.value.request_command == Command.FINDNEXT
        assert device.purges == 0  # an error reply is a complete frame: nothing to purge

    def test_error_reply_naming_another_command_is_still_reported(self, make_session) -> None:
        session, device = make_session()
        device.stale_before_next_reply = Command.GETAPPVER
        device.error_override[Command.GETMODEL] = ERR_END_OF_FILE
        with pytest.raises(DeviceReplyError) as info:
            session.exchange(Command.GETMODEL)
        assert info.value.error_code == ERR_END_OF_FILE

    def test_frames_are_logged(self, make_session, tmp_path) -> None:
        log = tmp_path / "frames.log"
        session, _ = make_session(logger=FrameLogger(log))
        session.exchange(Command.GETMODEL)
        text = log.read_text(encoding="utf-8")
        assert "TX  GETMODEL" in text
        assert "01 54 01 82 07 00 00 00 00 00 00 00 81 77" in text  # the spec's worked example
        assert "RX  GETMODEL" in text and "41 43 56 32" in text  # "ACV2"


class TestResynchronisation:
    def test_garbage_before_the_reply_is_skipped(self, make_session, tmp_path) -> None:
        log = tmp_path / "frames.log"
        session, device = make_session(logger=FrameLogger(log))
        device.garbage_before_next_reply = bytes([0x00, 0xFF, 0xAA, 0x55, 0x52])
        assert session.exchange(Command.GETMODEL).payload == b"ACV2"
        assert device.purges == 0
        assert "discarded 5 byte(s)" in log.read_text(encoding="utf-8")

    def test_a_lone_01_in_the_garbage_is_not_a_frame_start(self, make_session) -> None:
        session, device = make_session()
        # "01 55" is not a start; the third byte (01) is followed by the reply's own "01 52".
        device.garbage_before_next_reply = bytes([0x01, 0x55, 0x01])
        assert session.exchange(Command.GETMODEL).payload == b"ACV2"

    def test_more_than_50_garbage_bytes_gives_up_and_purges(self, make_session) -> None:
        session, device = make_session()
        device.garbage_before_next_reply = bytes([0x77]) * 51
        with pytest.raises(ProtocolError, match="discarded without finding a reply"):
            session.exchange(Command.GETMODEL)
        assert device.purges == 1

    def test_exactly_50_garbage_bytes_are_tolerated(self, make_session) -> None:
        session, device = make_session()
        device.garbage_before_next_reply = bytes([0x77]) * 50
        assert session.exchange(Command.GETMODEL).payload == b"ACV2"

    def test_unsolicited_frame_is_read_and_discarded(self, make_session) -> None:
        session, device = make_session()
        device.stale_before_next_reply = Command.GETAPPVER  # a stale reply to another command
        assert session.exchange(Command.GETMODEL).payload == b"ACV2"
        assert device.purges == 0

    def test_corrupted_crc_raises_and_purges(self, make_session) -> None:
        session, device = make_session()
        device.corrupt_crc_of_next_reply = True
        with pytest.raises(CrcError):
            session.exchange(Command.GETMODEL)
        assert device.purges == 1
        assert session.exchange(Command.GETMODEL).payload == b"ACV2"  # the next request is fine

    def test_timeout_purges_both_fifos(self, make_session) -> None:
        session, device = make_session()
        device.mute.add(Command.PING_SELF)
        with pytest.raises(TransportTimeoutError):
            session.exchange(Command.PING_SELF)
        assert device.purges == 1
        device.mute.clear()
        assert session.exchange(Command.GETMODEL).payload == b"ACV2"

    def test_reply_arriving_one_byte_at_a_time(self, make_device, make_session) -> None:
        session, _ = make_session(make_device(dribble=1))
        assert session.exchange(Command.GETMODEL).payload == b"ACV2"

    def test_reply_arriving_in_random_pieces(self, make_device, make_session) -> None:
        session, _ = make_session(make_device(dribble=7))
        for command in (Command.PING_SELF, Command.GETMODEL, Command.GETAPPVER):
            assert session.exchange(command).command == command


class TestHeaderFallback:
    def test_fallback_to_short_header_when_long_gets_silence(self, make_device, make_session) -> None:
        session, device = make_session(make_device(long_header=False, mismatch="silence"))
        ping = session.ping()
        assert ping.long_header is False and ping.state_byte == 0x01
        assert session.long_header is False
        session.exchange(Command.GETMODEL)
        # Two PING_SELF frames were written (long, then short); only the short one was valid.
        assert device.commands_received() == [Command.PING_SELF, Command.GETMODEL]
        assert len(device.frames[0]) == SHORT_HEADER_LEN + 2
        assert device.purges == 1

    def test_fallback_when_long_header_gets_a_link_error_reply(self, make_device, make_session) -> None:
        session, device = make_session(make_device(long_header=False, mismatch="error"))
        assert session.ping().long_header is False
        assert device.commands_received()[0] == Command.PING_SELF

    def test_forced_long_header_does_not_fall_back(self, make_device, make_session) -> None:
        session, device = make_session(
            make_device(long_header=False, mismatch="silence"), header_mode="long"
        )
        with pytest.raises(TransportTimeoutError):
            session.ping()
        assert session.long_header is True
        assert device.commands_received() == []  # the long frame was never valid for the device

    def test_forced_short_header_is_used_from_the_start(self, make_device, make_session) -> None:
        session, device = make_session(make_device(long_header=False), header_mode="short")
        assert session.ping().long_header is False
        assert len(device.frames[0]) == SHORT_HEADER_LEN + 2

    def test_short_header_error_reply(self, make_device, make_session) -> None:
        session, device = make_session(
            make_device(long_header=False, require_nul=True), header_mode="short"
        )
        with pytest.raises(DeviceReplyError) as info:
            session.path_command(Command.FINDFIRST, r"\EFILive\Scan/*.*", VOLUME_DATA,
                                 allow_nul_retry=False)
        assert (info.value.error_code, info.value.failed_command) == (ERR_INVALID_NAME, None)

    def test_no_fallback_when_the_device_answers_with_a_real_error(self, make_session) -> None:
        session, device = make_session()
        device.error_override[Command.PING_SELF] = 0x010C  # device busy
        with pytest.raises(DeviceReplyError) as info:
            session.ping()
        assert info.value.error_code == 0x010C
        assert session.long_header is True
        assert device.commands_received() == [Command.PING_SELF]

    def test_neither_header_answered(self, make_session) -> None:
        session, device = make_session()
        device.mute.add(Command.PING_SELF)
        with pytest.raises(DeviceUnresponsiveError, match="long header .* short header"):
            session.ping()
        assert session.long_header is True  # left as configured
        assert len(device.consumed) == 2  # long PING_SELF, then short PING_SELF
        assert device.purges == 2


class TestStringTerminator:
    def test_auto_tries_without_00_then_retries_with_it_and_keeps_it(
        self, make_device, make_session
    ) -> None:
        session, device = make_session(make_device(require_nul=True))
        assert session.nul_terminated is False
        reply = session.path_command(Command.FINDFIRST, r"\EFILive\Scan/*.*", VOLUME_DATA,
                                     allow_nul_retry=True)
        assert len(reply.payload) == 124 and session.nul_terminated is True

        assert device.received == [
            (Command.VOLUME, b"\x02"),
            (Command.FINDFIRST, SCAN_PATTERN),
            (Command.VOLUME, b"\x02"),  # VOLUME again before the retried path command
            (Command.FINDFIRST, SCAN_PATTERN_NUL),
        ]

    def test_a_device_that_takes_both_forms_needs_no_retry(self, make_session) -> None:
        session, device = make_session()
        session.path_command(Command.FINDFIRST, r"\EFILive\Scan/*.*", VOLUME_DATA,
                             allow_nul_retry=True)
        assert session.nul_terminated is False
        assert device.received == [(Command.VOLUME, b"\x02"), (Command.FINDFIRST, SCAN_PATTERN)]

    def test_forced_nul_mode_sends_00_first(self, make_session) -> None:
        session, device = make_session(string_mode="nul")
        session.path_command(Command.FINDFIRST, r"\EFILive\Scan/*.*", VOLUME_DATA,
                             allow_nul_retry=False)
        assert device.received[-1] == (Command.FINDFIRST, SCAN_PATTERN_NUL)

    def test_forced_none_mode_does_not_retry(self, make_device, make_session) -> None:
        session, device = make_session(make_device(require_nul=True), string_mode="none")
        with pytest.raises(DeviceReplyError) as info:
            session.path_command(Command.FINDFIRST, r"\EFILive\Scan/*.*", VOLUME_DATA,
                                 allow_nul_retry=True)
        assert info.value.error_code == ERR_INVALID_NAME
        assert device.commands_received().count(Command.FINDFIRST) == 1

    def test_missing_folder_fails_both_forms(self, make_session) -> None:
        session, device = make_session()
        with pytest.raises(DeviceReplyError) as info:
            session.path_command(Command.FINDFIRST, r"\EFILive\Nope/*.*", VOLUME_DATA,
                                 allow_nul_retry=True)
        assert info.value.error_code == 0x0183
        assert [p for c, p in device.received if c == Command.FINDFIRST] == [
            rb"\EFILive\Nope/*.*", rb"\EFILive\Nope/*.*" + b"\x00",
        ]

    def test_size_uses_the_form_the_session_settled_on(self, make_device, make_session) -> None:
        session, device = make_session(make_device(require_nul=True))
        session.path_command(Command.FINDFIRST, r"\EFILive\Scan/*.*", VOLUME_DATA,
                             allow_nul_retry=True)
        reply = session.path_command(Command.SIZE, r"\EFILive\Scan\SMALL.efi", VOLUME_DATA,
                                     allow_nul_retry=False)
        assert int.from_bytes(reply.payload, "little") == 17
        assert device.received[-1] == (Command.SIZE, rb"\EFILive\Scan\SMALL.efi" + b"\x00")


class TestClose:
    def test_close_error_is_ignored(self, make_session) -> None:
        session, _ = make_session()  # nothing is open: the fake answers 0x0188
        assert session.close_quietly("test") is True

    def test_close_with_no_reply_is_reported_not_raised(self, make_session) -> None:
        session, device = make_session()
        device.mute.add(Command.CLOSE)
        assert session.close_quietly("test") is False
        assert device.purges == 1

    def test_close_after_open_is_a_normal_reply(self, make_session) -> None:
        session, device = make_session()
        session.path_command(Command.OPEN, r"\EFILive\Scan\SMALL.efi:r", VOLUME_DATA,
                             allow_nul_retry=False)
        assert session.close_quietly("test") is True
        assert device.open_data is None


class TestConstruction:
    @pytest.mark.parametrize(
        "kwargs",
        [
            {"header_mode": "medium"},
            {"string_mode": "zero"},
            {"slot": -1},
            {"slot": 256},
        ],
    )
    def test_bad_settings_are_refused(self, make_device, kwargs) -> None:
        with pytest.raises(ValueError):
            FrameSession(make_device(), **kwargs)
