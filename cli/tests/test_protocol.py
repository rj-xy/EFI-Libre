"""Unit tests for the wire protocol: CRC, framing, reply parsing, records, allow-list."""

from __future__ import annotations

import struct
from datetime import datetime

import pytest

from efi.errors import CrcError, DisallowedCommandError, ProtocolError, describe_device_error
from efi.protocol import (
    ALLOWED_COMMANDS,
    ATTR_DIRECTORY,
    ATTR_HIDDEN,
    ATTR_SYSTEM,
    CRC16_ARC_TABLE,
    DIR_RECORD_LEN,
    FRAME_REJECTED_ERROR_CODES,
    MAX_PAYLOAD_LEN,
    VOLUME_CONFIG,
    VOLUME_DATA,
    Command,
    build_error_reply_frame,
    build_findfirst_pattern,
    build_reply_frame,
    build_request,
    command_name,
    command_timeout_ms,
    crc16_arc,
    decode_fat_datetime,
    encode_ascii_string,
    normalize_remote_path,
    parse_app_version_reply,
    parse_directory_record,
    parse_error_payload,
    parse_model_reply,
    parse_reply_header,
    parse_size_reply,
    verify_reply_crc,
    volume_for_path,
)

# Every code on the spec's never-send list, plus read-only commands the tool has no use for.
NEVER_SEND = [
    0x8001, 0x8002, 0x8003, 0x8010, 0x8040, 0x8084,  # group 0x80: erase, flash, reboot, boot block
    0x8502, 0x8503, 0x8504, 0x8505, 0x8509, 0x850E,  # MKDIR RMDIR RM MV WRITE FLUSH
    0x8510, 0x8512, 0x8514, 0x8519, 0x851A, 0x851B,  # FORMAT SETDATETIME SETSETTINGS
    0x8589,  # WRITE_OFF
    0x8300, 0x8301, 0x8400, 0x8401, 0x84FF,  # licensing, security, crypto, settings
    0x8604,  # SETBCMODE: HAPI's connect probe, not sent until a capture shows it is needed
    0x8800,  # PTM_PROTOCOL: same
    0x8511, 0x8515, 0x8516,  # SPACE, GETSETTINGS, DATAMEDIA
    0x8500, 0x8501, 0x850A, 0x8588,  # PWD, CHDIR, SEEK, READ_OFF
]


class TestCrc:
    def test_table_values_named_in_the_spec(self) -> None:
        assert len(CRC16_ARC_TABLE) == 256
        assert CRC16_ARC_TABLE[1] == 0xC0C1
        assert CRC16_ARC_TABLE[128] == 0xA001

    def test_check_value(self) -> None:
        assert crc16_arc(b"123456789") == 0xBB3D

    def test_empty_input(self) -> None:
        assert crc16_arc(b"") == 0x0000

    def test_spec_worked_example(self) -> None:
        # "GETMODEL for slot 7 is 01 54 ... 81 77. The CRC over the first 12 bytes is 0x7781
        # and goes on the wire low byte first."
        frame = bytes.fromhex("01 54 01 82 07 00 00 00 00 00 00 00 81 77")
        assert crc16_arc(frame[:12]) == 0x7781
        assert build_request(Command.GETMODEL, slot=7) == frame


    def test_table_driven_crc_matches_a_bitwise_reference(self) -> None:
        import random

        def reference(data: bytes) -> int:
            crc = 0
            for byte in data:
                crc ^= byte
                for _ in range(8):
                    crc = (crc >> 1) ^ 0xA001 if crc & 1 else crc >> 1
            return crc

        rng = random.Random(20261213)
        for _ in range(300):
            data = bytes(rng.randrange(256) for _ in range(rng.randrange(0, 400)))
            assert crc16_arc(data) == reference(data)


class TestRequestFrames:
    def test_long_header_layout(self) -> None:
        frame = build_request(Command.VOLUME, b"\x02", slot=7)
        assert frame == bytes.fromhex("01 54 0f 85 07 00 00 00 00 00 01 00") + b"\x02" + frame[-2:]
        assert frame[:4] == bytes.fromhex("01 54 0f 85")  # command 0x850F little-endian
        assert frame[4] == 7  # slot
        assert struct.unpack("<I", frame[6:10])[0] == 0  # 32-bit argument is 0
        assert struct.unpack("<H", frame[10:12])[0] == 1  # payload length
        assert frame[-2:] == struct.pack("<H", crc16_arc(frame[:-2]))  # CRC low byte first

    def test_short_header_layout(self) -> None:
        frame = build_request(Command.FINDNEXT, slot=11, long_header=False)
        assert len(frame) == 10
        assert frame[:8] == bytes.fromhex("01 54 0c 85 0b 00 00 00")
        assert frame[-2:] == struct.pack("<H", crc16_arc(frame[:8]))

    def test_string_payload_is_ascii(self) -> None:
        frame = build_request(Command.FINDFIRST, encode_ascii_string(r"\EFILive\Scan/*.*"))
        assert frame[12:-2] == rb"\EFILive\Scan/*.*"
        assert struct.unpack("<H", frame[10:12])[0] == 17

    def test_read_count_is_u16_little_endian(self) -> None:
        frame = build_request(Command.READ, struct.pack("<H", 16384))
        assert frame[12:14] == bytes.fromhex("00 40")

    @pytest.mark.parametrize("slot", [-1, 256, 1000])
    def test_slot_must_fit_a_byte(self, slot: int) -> None:
        with pytest.raises(ValueError):
            build_request(Command.PING_SELF, slot=slot)

    def test_payload_over_limit_is_refused(self) -> None:
        with pytest.raises(ProtocolError):
            build_request(Command.SIZE, b"a" * (MAX_PAYLOAD_LEN + 1))


class TestReplyParsing:
    @pytest.mark.parametrize("long_header", [True, False])
    def test_round_trip(self, long_header: bool) -> None:
        raw = build_reply_frame(Command.GETMODEL, b"ACV2", slot=7, long_header=long_header,
                                trailing_byte=0x5A)
        frame = verify_reply_crc(raw, long_header=long_header)
        assert frame.command == Command.GETMODEL
        assert frame.slot == 7
        assert frame.payload == b"ACV2"
        assert frame.trailing_byte == 0x5A  # read and ignored
        assert frame.raw == raw
        assert frame.long_header is long_header

    def test_empty_payload_reply(self) -> None:
        frame = verify_reply_crc(build_reply_frame(Command.READ, b""), long_header=True)
        assert frame.payload == b""

    def test_corrupted_crc(self) -> None:
        raw = bytearray(build_reply_frame(Command.PING_SELF, b"\x01"))
        raw[4] ^= 0xFF
        with pytest.raises(CrcError):
            verify_reply_crc(bytes(raw), long_header=True)

    def test_wrong_length(self) -> None:
        raw = build_reply_frame(Command.PING_SELF, b"\x01")
        with pytest.raises(ProtocolError):
            verify_reply_crc(raw[:-1], long_header=True)

    def test_payload_length_over_limit(self) -> None:
        header = struct.pack("<BBHBBIH", 0x01, 0x52, 0x8508, 7, 0, 0, MAX_PAYLOAD_LEN + 1)
        with pytest.raises(ProtocolError, match="protocol limit"):
            parse_reply_header(header, long_header=True)

    def test_wrong_start_bytes(self) -> None:
        raw = bytearray(build_reply_frame(Command.PING_SELF, b"\x01"))
        raw[1] = 0x54
        with pytest.raises(ProtocolError, match="expected 01 52"):
            parse_reply_header(bytes(raw[:12]), long_header=True)

    def test_truncated_header(self) -> None:
        with pytest.raises(ProtocolError):
            parse_reply_header(b"\x01\x52\x00\x81", long_header=True)


class TestErrorReplies:
    def test_long_header_carries_failed_command_and_error(self) -> None:
        raw = build_error_reply_frame(Command.OPEN, 0x0185, long_header=True)
        frame = verify_reply_crc(raw, long_header=True)
        assert frame.command == 0xFF00
        error = parse_error_payload(frame.payload, long_header=True)
        assert error.failed_command == Command.OPEN
        assert error.error_code == 0x0185
        assert describe_device_error(error.error_code) == "file or folder not found"

    def test_short_header_carries_error_only(self) -> None:
        frame = verify_reply_crc(build_error_reply_frame(Command.READ, 0x0189, long_header=False),
                                 long_header=False)
        error = parse_error_payload(frame.payload, long_header=False)
        assert (error.failed_command, error.error_code) == (None, 0x0189)

    def test_truncated_payload(self) -> None:
        with pytest.raises(ProtocolError):
            parse_error_payload(b"\x06\x85\x85", long_header=True)
        with pytest.raises(ProtocolError):
            parse_error_payload(b"\x00", long_header=False)

    def test_unknown_code_falls_back_to_its_range(self) -> None:
        assert describe_device_error(0x0199) == "file system error"
        assert describe_device_error(0x0401) == "SD card hardware error"
        assert describe_device_error(0x7777) == "unknown device error"


class TestFatDatetime:
    def test_value_from_a_real_device(self) -> None:
        # A DTC report on an AutoCal V2 (firmware 2.07.139); the report's own text says 13 Jul 2019 08:30.
        assert decode_fat_datetime(0x4EED43CA) == datetime(2019, 7, 13, 8, 30, 20)

    def test_date_in_high_half_time_in_low_half(self) -> None:
        assert decode_fat_datetime(0x598D6000) == datetime(2024, 12, 13, 12, 0, 0)

    def test_earliest_and_latest(self) -> None:
        assert decode_fat_datetime((1 << 5 | 1) << 16) == datetime(1980, 1, 1)
        latest = (127 << 9 | 12 << 5 | 31) << 16 | (23 << 11 | 59 << 5 | 29)
        assert decode_fat_datetime(latest) == datetime(2107, 12, 31, 23, 59, 58)

    @pytest.mark.parametrize("raw", [
        0,  # never stamped
        (13 << 5 | 1) << 16,  # month 13
        (2 << 5 | 30) << 16,  # 30 February
        (1 << 5 | 1) << 16 | 24 << 11,  # hour 24
        (1 << 5 | 1) << 16 | 60 << 5,  # minute 60
    ])
    def test_invalid_values_give_none(self, raw: int) -> None:
        assert decode_fat_datetime(raw) is None


class TestDirectoryRecord:
    def test_full_record(self) -> None:
        record = bytearray(DIR_RECORD_LEN)
        struct.pack_into("<IIIBB", record, 0, 33089, 0x598D6000, 7, 0x20, 0)
        record[0x0E:0x0E + 10] = b"LOG001.efi\x00"
        record[0x4E:0x4E + 18] = b"1G1YY22G965100001\x00"
        record[0x60:0x60 + 4] = b"LS3\x00"
        record[0x6C:0x6C + 4] = b"E38\x00"
        entry = parse_directory_record(bytes(record))
        assert (entry.name, entry.size, entry.attributes) == ("LOG001.efi", 33089, 0x20)
        assert (entry.raw_datetime, entry.extra_u32) == (0x598D6000, 7)
        assert entry.modified == datetime(2024, 12, 13, 12, 0, 0)
        assert (entry.col1, entry.col2, entry.col3) == ("1G1YY22G965100001", "LS3", "E38")
        assert entry.attr_flags == "-" and not entry.is_dir

    def test_short_record_is_zero_filled(self) -> None:
        record = struct.pack("<IIIBB", 4096, 0, 0, ATTR_DIRECTORY, 0) + b"Scan\x00"
        entry = parse_directory_record(record)
        assert entry.name == "Scan" and entry.is_dir and entry.attr_flags == "D"

    def test_long_record_is_cut_at_124(self) -> None:
        record = struct.pack("<IIIBB", 1, 0, 0, 0, 0) + b"X" * 63 + b"\x00" + b"junk" * 40
        entry = parse_directory_record(record)
        assert entry.name == "X" * 63
        assert entry == parse_directory_record(record[:124])  # only the first 124 bytes count

    def test_empty_reply_is_an_empty_record(self) -> None:
        entry = parse_directory_record(b"")
        assert (entry.name, entry.size, entry.attributes) == ("", 0, 0)

    def test_flags(self) -> None:
        hidden = parse_directory_record(struct.pack("<IIIBB", 0, 0, 0, ATTR_HIDDEN, 0))
        system = parse_directory_record(struct.pack("<IIIBB", 0, 0, 0, ATTR_SYSTEM, 0))
        both = parse_directory_record(
            struct.pack("<IIIBB", 0, 0, 0, ATTR_DIRECTORY | ATTR_HIDDEN | ATTR_SYSTEM, 0)
            + b"..\x00"
        )
        assert hidden.attr_flags == "H" and hidden.is_hidden
        assert system.attr_flags == "S" and system.is_system
        assert both.attr_flags == "DHS" and both.is_dot_entry


class TestAllowList:
    @pytest.mark.parametrize("code", NEVER_SEND)
    def test_never_send_codes_are_rejected_by_the_frame_builder(self, code: int) -> None:
        with pytest.raises(DisallowedCommandError):
            build_request(code)
        with pytest.raises(DisallowedCommandError):
            build_request(code, b"\x00", long_header=False)

    @pytest.mark.parametrize("payload", [b"", b"\x00", b"\x01\x00", b"\x01", b"\x02", b"\x00\x00"])
    def test_whole_command_space(self, payload: bytes) -> None:
        """All 65,536 codes with several payloads: nothing outside the allow-list ever builds."""
        for code in range(0x10000):
            try:
                build_request(code, payload)
            except (DisallowedCommandError, ProtocolError):
                continue
            assert code in ALLOWED_COMMANDS, f"built 0x{code:04X} with payload {payload!r}"

    def test_allow_list_is_exactly_the_ten_read_only_commands(self) -> None:
        assert sorted(ALLOWED_COMMANDS) == [
            0x8100, 0x8201, 0x8205, 0x8506, 0x8507, 0x8508, 0x850B, 0x850C, 0x850D, 0x850F,
        ]

    def test_only_frame_rejection_errors_trigger_the_header_fallback(self) -> None:
        assert FRAME_REJECTED_ERROR_CODES == {0x0103, 0x0104, 0x0105, 0x0107, 0x0108}

    @pytest.mark.parametrize(
        "bad_open",
        [
            rb"\EFILive\Scan\LOG001.efi:w+",
            rb"\EFILive\Scan\LOG001.efi:w",
            rb"\EFILive\Scan\LOG001.efi:r+",
            rb"\EFILive\Scan\LOG001.efi:a",
            rb"\EFILive\Scan\LOG001.efi:rb",
            rb"\EFILive\Scan\LOG001.efi",
            b":r",
            b"\x00:r",
        ],
    )
    def test_open_only_in_read_mode(self, bad_open: bytes) -> None:
        with pytest.raises(DisallowedCommandError):
            build_request(Command.OPEN, bad_open)

    def test_open_read_mode_with_and_without_terminator(self) -> None:
        build_request(Command.OPEN, rb"\EFILive\Scan\LOG001.efi:r")
        build_request(Command.OPEN, rb"\EFILive\Scan\LOG001.efi:r" + b"\x00")

    @pytest.mark.parametrize("bad_volume", [b"", b"\x00", b"\x03", b"\x01\x02"])
    def test_volume_only_1_or_2(self, bad_volume: bytes) -> None:
        with pytest.raises(DisallowedCommandError):
            build_request(Command.VOLUME, bad_volume)

    def test_volume_values(self) -> None:
        build_request(Command.VOLUME, bytes([VOLUME_CONFIG]))
        build_request(Command.VOLUME, bytes([VOLUME_DATA]))

    @pytest.mark.parametrize("bad_count", [b"", b"\x00", b"\x00\x00", b"\x01\xc1", b"\xff\xff\xff"])
    def test_read_count_is_bounded(self, bad_count: bytes) -> None:
        with pytest.raises(ProtocolError):
            build_request(Command.READ, bad_count)

    def test_read_count_bounds(self) -> None:
        build_request(Command.READ, b"\x01\x00")
        build_request(Command.READ, b"\x00\xc0")

    def test_no_payload_commands_refuse_one(self) -> None:
        for command in (Command.PING_SELF, Command.GETMODEL, Command.GETAPPVER, Command.FINDNEXT,
                        Command.CLOSE):
            with pytest.raises(ProtocolError):
                build_request(command, b"\x00")

    def test_control_characters_never_reach_the_wire(self) -> None:
        with pytest.raises(DisallowedCommandError):
            build_request(Command.SIZE, b"\\EFILive\x01")
        with pytest.raises(ValueError):
            build_request(Command.SIZE, encode_ascii_string("café"))


class TestHelpers:
    def test_volume_from_path_prefix(self) -> None:
        assert volume_for_path(r"\EFILive\Config") == VOLUME_CONFIG
        assert volume_for_path(r"\efilive\config\Options.txt") == VOLUME_CONFIG
        assert volume_for_path(r"\EFILive\Scan") == VOLUME_DATA
        assert volume_for_path(r"\EFILive\Tune\stock.ctz") == VOLUME_DATA
        assert volume_for_path(r"\EFILive\Trace\run.xalm") == VOLUME_DATA
        with pytest.raises(ValueError):
            volume_for_path(r"\EFILive\ConfigPlus\x")  # a prefix is not a folder
        with pytest.raises(ValueError):
            volume_for_path(r"\Other\Folder")

    def test_findfirst_pattern(self) -> None:
        assert build_findfirst_pattern(r"\EFILive\Scan") == r"\EFILive\Scan/*.*"
        assert build_findfirst_pattern("/EFILive/Scan/") == r"\EFILive\Scan/*.*"
        assert build_findfirst_pattern(r"\EFILive\Trace\*.xalm") == r"\EFILive\Trace\*.xalm"

    def test_normalize_path(self) -> None:
        assert normalize_remote_path("/EFILive/Scan/LOG001.efi") == r"\EFILive\Scan\LOG001.efi"
        assert normalize_remote_path(r"\EFILive\Scan\\") == r"\EFILive\Scan"
        assert normalize_remote_path("\\") == "\\"
        with pytest.raises(ValueError):
            normalize_remote_path("")

    def test_model_reply_is_trimmed(self) -> None:
        assert parse_model_reply(b"  ACV2\r\n") == ("ACV2", "EFILive AutoCal V2")
        assert parse_model_reply(b"FSV2\x00padding") == ("FSV2", "EFILive FlashScan V2")
        assert parse_model_reply(b"XYZ") == ("XYZ", "unknown model")

    def test_firmware_version_layout(self) -> None:
        # 2.08.222 is xx 02 08 DE
        version = parse_app_version_reply(bytes([0xAB, 0x02, 0x08, 0xDE]))
        assert str(version) == "2.08.222"
        with pytest.raises(ProtocolError):
            parse_app_version_reply(b"\x00\x02\x08")

    def test_size_reply(self) -> None:
        assert parse_size_reply(struct.pack("<I", 33089)) == 33089
        assert parse_size_reply(struct.pack("<I", 0)) == 0
        # Non-4-byte replies return None because SIZE's reply layout is TBD.
        assert parse_size_reply(b"") is None
        assert parse_size_reply(b"\x01\x02") is None
        assert parse_size_reply(b"\x00\x00\x00\x00\x00") is None

    def test_command_names(self) -> None:
        assert command_name(0x850B) == "FINDFIRST"
        assert command_name(0xFF00) == "ERROR"
        assert command_name(0x1234) == "0x1234"

    def test_timeouts(self) -> None:
        assert command_timeout_ms(Command.PING_SELF) == 5000
        assert command_timeout_ms(Command.GETAPPVER) == 5000  # spec says 100 ms, floor is 5000
        assert command_timeout_ms(Command.FINDFIRST) == 5000  # spec says 2500
        assert command_timeout_ms(Command.VOLUME) == 10000
        assert command_timeout_ms(Command.SIZE) == 12500
        assert command_timeout_ms(Command.READ, override_ms=100) == 250  # clamped like HAPI
        assert command_timeout_ms(Command.READ, override_ms=999999) == 65535
        assert command_timeout_ms(Command.READ, override_ms=1234) == 1234
