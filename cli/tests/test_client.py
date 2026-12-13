"""End to end: info, ls and get against the in-process fake device."""

from __future__ import annotations

from pathlib import Path

import pytest
from conftest import BIG_DATA, BIG_SIZE, SMALL_DATA
from fake_device import FakeAutoCalDevice

from efi.client import AutoCalClient
from efi.errors import (
    ERR_END_OF_FILE,
    ERR_INVALID_FOLDER,
    ERR_NOT_FOUND,
    AutoCalError,
    DeviceReplyError,
    DownloadIncompleteError,
)
from efi.framelog import FrameLogger
from efi.protocol import ALLOWED_COMMANDS, Command
from efi.session import FrameSession

SCAN = r"\EFILive\Scan"
SCAN_ENTRIES = [
    ".", "..", "Archive", "Empty", "HIDDEN.dat", "SYS.dat", "LOG001.efi", "SMALL.efi", "EMPTY.efi",
]


def make_client(device: FakeAutoCalDevice, **kwargs) -> AutoCalClient:
    device.open()
    return AutoCalClient(FrameSession(device), **kwargs)


def only_files(directory: Path) -> list[str]:
    return sorted(entry.name for entry in directory.iterdir())


class TestInfo:
    def test_info_with_the_long_header(self, make_device) -> None:
        device = make_device()
        info = make_client(device).info()
        assert info.long_header is True
        assert info.ping_state == 0x01
        assert (info.model_code, info.model_name) == ("ACV2", "EFILive AutoCal V2")
        assert str(info.firmware_version) == "2.08.222"  # xx 02 08 DE
        assert device.commands_received() == [
            Command.PING_SELF, Command.GETMODEL, Command.GETAPPVER,
        ]

    def test_info_after_the_header_fallback(self, make_device) -> None:
        info = make_client(make_device(long_header=False)).info()
        assert info.long_header is False
        assert str(info.firmware_version) == "2.08.222"

    def test_other_model_is_reported_as_is(self, make_device) -> None:
        device = make_device(model=b"FSV2")
        client = make_client(device)
        connect = client.connect()
        assert (connect.model_code, connect.is_autocal_v2) == ("FSV2", False)
        assert client.info().model_name == "EFILive FlashScan V2"


class TestListDir:
    def test_every_entry_with_size_attributes_and_folder_marks(self, make_device) -> None:
        result = make_client(make_device()).list_dir(SCAN)
        assert [entry.name for entry in result.entries] == SCAN_ENTRIES
        assert result.end_error_code == ERR_NOT_FOUND
        assert result.ended_normally is True
        by_name = {entry.name: entry for entry in result.entries}
        assert by_name["."].is_dir and by_name["Archive"].is_dir and by_name[".."].is_dir
        assert by_name["HIDDEN.dat"].is_hidden and by_name["SYS.dat"].is_system
        log = by_name["LOG001.efi"]
        assert (log.size, log.is_dir, log.attr_flags) == (BIG_SIZE, False, "-")
        assert (log.col1, log.col2, log.col3, log.extra_u32) == ("1G1YY22G965100001", "LS3", "E38", 7)

    def test_listing_ending_with_another_error_code_is_recorded(self, make_device) -> None:
        result = make_client(make_device(listing_end_error=0x0193)).list_dir(SCAN)
        assert [entry.name for entry in result.entries] == SCAN_ENTRIES
        assert result.end_error_code == 0x0193
        assert result.end_error_description == "read failure"
        assert result.ended_normally is False

    def test_command_order_volume_first_listing_ends_with_an_error_reply(self, make_device) -> None:
        device = make_device()
        result = make_client(device).list_dir(SCAN)
        assert len(result.entries) == len(SCAN_ENTRIES)
        commands = device.commands_received()
        assert commands == [
            Command.PING_SELF, Command.GETMODEL, Command.VOLUME, Command.FINDFIRST,
            *([Command.FINDNEXT] * len(SCAN_ENTRIES)),  # one per remaining entry, then the end
        ]
        # VOLUME 02 went before FINDFIRST; FINDNEXT needed no volume.
        volumes = [payload for command, payload in device.received if command == Command.VOLUME]
        assert volumes == [b"\x02"]
        findfirst = device.received[3]
        assert findfirst == (Command.FINDFIRST, rb"\EFILive\Scan/*.*")
        assert device.matches == []  # the listing ran to its end

    def test_config_folder_selects_volume_01(self, make_device) -> None:
        device = make_device()
        result = make_client(device).list_dir(r"\EFILive\Config")
        assert [entry.name for entry in result.entries] == ["Options.txt"]
        assert device.received[2] == (Command.VOLUME, b"\x01")

    def test_subfolder_and_other_data_folders(self, make_device) -> None:
        client = make_client(make_device())
        assert [e.name for e in client.list_dir(r"\EFILive\Scan\Archive").entries] == ["OLD.ctz"]
        assert [e.name for e in client.list_dir(r"\EFILive\Tune").entries] == ["stock.ctz"]
        assert [e.name for e in client.list_dir(r"\EFILive\Trace").entries] == ["run.xalm"]

    def test_forward_slashes_are_accepted(self, make_device) -> None:
        assert [e.name for e in make_client(make_device()).list_dir("/EFILive/Tune").entries] == ["stock.ctz"]

    def test_unknown_folder(self, make_device) -> None:
        device = make_device()
        with pytest.raises(DeviceReplyError) as info:
            make_client(device).list_dir(r"\EFILive\Scan\Nope")
        assert info.value.error_code == ERR_INVALID_FOLDER
        assert info.value.request_command == Command.FINDFIRST

    def test_empty_folder_is_indistinguishable_from_a_missing_one(self, make_device) -> None:
        """The spec does not say how an empty folder answers; no match is 0x0185 here."""
        with pytest.raises(DeviceReplyError) as info:
            make_client(make_device()).list_dir(r"\EFILive\Scan\Empty")
        assert info.value.error_code == ERR_NOT_FOUND

    def test_string_form_is_tried_both_ways_for_a_missing_folder(self, make_device) -> None:
        device = make_device()
        with pytest.raises(DeviceReplyError):
            make_client(device).list_dir(r"\EFILive\Scan\Nope")
        assert [p for c, p in device.received if c == Command.FINDFIRST] == [
            rb"\EFILive\Scan\Nope/*.*", rb"\EFILive\Scan\Nope/*.*" + b"\x00",
        ]
        assert [p for c, p in device.received if c == Command.VOLUME] == [b"\x02", b"\x02"]

    def test_volume_override(self, make_device) -> None:
        client = make_client(make_device(), volume_override=2)
        assert [e.name for e in client.list_dir(r"\EFILive\Trace").entries] == ["run.xalm"]
        with pytest.raises(DeviceReplyError) as info:
            client.list_dir(r"\EFILive\Nope")  # unknown prefix, volume given explicitly
        assert info.value.error_code == ERR_INVALID_FOLDER

    def test_unknown_prefix_without_override_fails_before_the_device_is_used(self, make_device) -> None:
        device = make_device()
        with pytest.raises(ValueError, match="--volume"):
            make_client(device).list_dir(r"\Other\Folder")
        assert device.received == []


class TestDownload:
    @pytest.mark.parametrize("eof_mode", ["zero", "error"])
    def test_multiblock_file_is_byte_exact(self, make_device, tmp_path, eof_mode) -> None:
        device = make_device(eof_mode=eof_mode)
        target = tmp_path / "LOG001.efi"
        result = make_client(device).download_file(r"\EFILive\Scan\LOG001.efi", target)

        assert target.read_bytes() == BIG_DATA
        assert only_files(tmp_path) == ["LOG001.efi"]  # no temporary file is left behind
        assert (result.size.reported, result.bytes_written) == (BIG_SIZE, BIG_SIZE)
        assert result.blocks_read == 3  # 16384 + 16384 + a short final block of 321 bytes
        assert result.eof_error_code == (ERR_END_OF_FILE if eof_mode == "error" else None)
        assert result.close_ok is True

        commands = device.commands_received()
        assert commands[:7] == [
            Command.PING_SELF, Command.GETMODEL,
            Command.CLOSE,  # Explorer always closes first
            Command.VOLUME, Command.OPEN,
            Command.VOLUME, Command.SIZE,
        ]
        assert commands[7:] == [Command.READ] * 4 + [Command.CLOSE]  # 3 blocks, end of file, then CLOSE
        opens = [p for c, p in device.received if c == Command.OPEN]
        assert opens == [rb"\EFILive\Scan\LOG001.efi:r"]
        sizes = [p for c, p in device.received if c == Command.SIZE]
        assert sizes == [rb"\EFILive\Scan\LOG001.efi"]
        reads = [p for c, p in device.received if c == Command.READ]
        assert reads == [(16384).to_bytes(2, "little")] * 4
        assert [p for c, p in device.received if c == Command.VOLUME] == [b"\x02", b"\x02"]

    def test_small_blocks(self, make_device, tmp_path) -> None:
        target = tmp_path / "LOG001.efi"
        make_client(make_device(), read_block_size=100).download_file(
            r"\EFILive\Scan\LOG001.efi", target
        )
        assert target.read_bytes() == BIG_DATA

    def test_replies_arriving_in_small_pieces(self, make_device, tmp_path) -> None:
        target = tmp_path / "LOG001.efi"
        make_client(make_device(dribble=13)).download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert target.read_bytes() == BIG_DATA

    def test_garbage_before_every_reply(self, make_device, tmp_path) -> None:
        device = make_device()
        send = device._send

        def noisy_send(reply: bytes) -> None:
            device.garbage_before_next_reply = b"\xff\x01\x7f"
            send(reply)

        device._send = noisy_send
        target = tmp_path / "LOG001.efi"
        make_client(device).download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert target.read_bytes() == BIG_DATA

    def test_empty_file(self, make_device, tmp_path) -> None:
        target = tmp_path / "EMPTY.efi"
        result = make_client(make_device()).download_file(r"\EFILive\Scan\EMPTY.efi", target)
        assert target.read_bytes() == b""
        assert (result.bytes_written, result.blocks_read) == (0, 0)

    def test_short_final_block_is_not_the_end_signal(self, make_device, tmp_path) -> None:
        """A block smaller than requested does not end the copy: only 0 bytes or 0x0189 does."""
        device = make_device()
        target = tmp_path / "SMALL.efi"
        make_client(device, read_block_size=8).download_file(r"\EFILive\Scan\SMALL.efi", target)
        assert target.read_bytes() == SMALL_DATA
        assert device.commands_received().count(Command.READ) == 4  # 8 + 8 + 1, then end of file

    def test_missing_file(self, make_device, tmp_path) -> None:
        device = make_device()
        with pytest.raises(DeviceReplyError) as info:
            make_client(device).download_file(r"\EFILive\Scan\MISSING.efi", tmp_path / "MISSING.efi")
        assert info.value.error_code == ERR_NOT_FOUND
        assert only_files(tmp_path) == []
        assert device.commands_received()[-1] == Command.CLOSE  # CLOSE even after a failure
        assert device.open_data is None

    def test_file_in_a_missing_folder(self, make_device, tmp_path) -> None:
        with pytest.raises(DeviceReplyError) as info:
            make_client(make_device()).download_file(r"\EFILive\Scan\Nope\x.efi", tmp_path / "x.efi")
        assert info.value.error_code == ERR_INVALID_FOLDER

    def test_opening_a_folder_is_refused_by_the_device(self, make_device, tmp_path) -> None:
        with pytest.raises(DeviceReplyError) as info:
            make_client(make_device()).download_file(r"\EFILive\Scan\Archive", tmp_path / "Archive")
        assert info.value.error_code == 0x0184

    @pytest.mark.parametrize("reported", [100, BIG_SIZE + 1, BIG_SIZE * 2, 0])
    def test_advisory_size_difference_never_discards_or_aborts(
        self, make_device, tmp_path, reported: int
    ) -> None:
        """SIZE's reply layout is TBD: a mismatch never aborts READ or drops a completed copy."""
        device = make_device(reported_size=reported)
        target = tmp_path / "LOG001.efi"
        result = make_client(device).download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert target.read_bytes() == BIG_DATA
        assert only_files(tmp_path) == ["LOG001.efi"]
        assert result.size.reported == reported
        assert result.bytes_written == BIG_SIZE
        assert device.commands_received()[-1] == Command.CLOSE

    @pytest.mark.parametrize("size_payload", [b"", b"\x01\x02", b"\x00" * 8])
    def test_unexpected_size_reply_length_keeps_copy(
        self, make_device, tmp_path, size_payload: bytes
    ) -> None:
        device = make_device(size_reply=size_payload)
        target = tmp_path / "LOG001.efi"
        result = make_client(device).download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert target.read_bytes() == BIG_DATA
        assert result.size.reported is None
        assert result.size.reply_len == len(size_payload)
        assert result.size.problem is not None

    def test_size_error_reply_does_not_abort_download(self, make_device, tmp_path) -> None:
        device = make_device()
        device.error_override[Command.SIZE] = 0x010A
        target = tmp_path / "SMALL.efi"
        result = make_client(device).download_file(r"\EFILive\Scan\SMALL.efi", target)
        assert target.read_bytes() == SMALL_DATA
        assert result.size.reported is None
        assert result.size.error_code == 0x010A

    def test_read_error_other_than_0189_keeps_partial_file_and_fails(
        self, make_device, tmp_path
    ) -> None:
        device = make_device(read_error_after=16384, read_error_code=0x0193)
        target = tmp_path / "LOG001.efi"
        with pytest.raises(DownloadIncompleteError) as info:
            make_client(device).download_file(r"\EFILive\Scan\LOG001.efi", target)

        err = info.value
        assert err.error_code == 0x0193
        assert err.bytes_received == 16384
        assert err.blocks_read == 1
        assert not target.exists()  # never renamed over the final destination
        assert err.partial_path is not None and err.partial_path.exists()
        assert err.partial_path.read_bytes() == BIG_DATA[:16384]
        assert device.commands_received()[-1] == Command.CLOSE

    def test_read_error_before_any_bytes_leaves_no_empty_part_file(
        self, make_device, tmp_path
    ) -> None:
        device = make_device(read_error_after=0, read_error_code=0x0190)
        target = tmp_path / "LOG001.efi"
        with pytest.raises(DownloadIncompleteError) as info:
            make_client(device).download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert info.value.error_code == 0x0190
        assert info.value.partial_path is None
        assert only_files(tmp_path) == []
        assert device.commands_received()[-1] == Command.CLOSE

    def test_existing_file_is_not_overwritten(self, make_device, tmp_path) -> None:
        target = tmp_path / "LOG001.efi"
        target.write_bytes(b"precious")
        client = make_client(make_device())
        with pytest.raises(AutoCalError, match="--force"):
            client.download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert target.read_bytes() == b"precious"
        client.download_file(r"\EFILive\Scan\LOG001.efi", target, overwrite=True)
        assert target.read_bytes() == BIG_DATA

    def test_string_form_fallback_during_a_download(self, make_device, tmp_path) -> None:
        device = make_device(require_nul=True)
        target = tmp_path / "SMALL.efi"
        make_client(device).download_file(r"\EFILive\Scan\SMALL.efi", target)
        assert target.read_bytes() == SMALL_DATA
        assert [p for c, p in device.received if c == Command.OPEN] == [
            rb"\EFILive\Scan\SMALL.efi:r", rb"\EFILive\Scan\SMALL.efi:r" + b"\x00",
        ]
        assert [p for c, p in device.received if c == Command.SIZE] == [
            rb"\EFILive\Scan\SMALL.efi" + b"\x00",
        ]

    def test_old_firmware_with_the_short_header(self, make_device, tmp_path) -> None:
        target = tmp_path / "LOG001.efi"
        make_client(make_device(long_header=False)).download_file(
            r"\EFILive\Scan\LOG001.efi", target
        )
        assert target.read_bytes() == BIG_DATA

    def test_progress_callback(self, make_device, tmp_path) -> None:
        calls: list[tuple[int, int | None]] = []
        make_client(make_device()).download_file(
            r"\EFILive\Scan\LOG001.efi", tmp_path / "LOG001.efi",
            progress=lambda received, expected: calls.append((received, expected)),
        )
        assert calls == [(16384, BIG_SIZE), (32768, BIG_SIZE), (BIG_SIZE, BIG_SIZE)]

    def test_without_writing_a_file(self, make_device, tmp_path) -> None:
        target = tmp_path / "LOG001.efi"
        result = make_client(make_device()).download_file(
            r"\EFILive\Scan\LOG001.efi", target, write_file=False
        )
        assert target.exists() is False
        assert result.bytes_written == BIG_SIZE

    def test_the_initial_close_error_is_ignored(self, make_device, tmp_path) -> None:
        """Nothing is open at the start, so the fake answers the first CLOSE with 0x0188."""
        target = tmp_path / "SMALL.efi"
        result = make_client(make_device()).download_file(r"\EFILive\Scan\SMALL.efi", target)
        assert target.read_bytes() == SMALL_DATA and result.close_ok is True

    def test_close_that_gets_no_reply_is_reported_not_raised(self, make_device, tmp_path) -> None:
        device = make_device()
        handle = device._handle

        def handle_then_stop_answering_close(frame: bytes) -> None:
            handle(frame)
            if device.received[-1][0] == Command.SIZE:  # from here on CLOSE gets no reply
                device.mute.add(Command.CLOSE)

        device._handle = handle_then_stop_answering_close
        target = tmp_path / "SMALL.efi"
        result = make_client(device).download_file(r"\EFILive\Scan\SMALL.efi", target)
        assert target.read_bytes() == SMALL_DATA
        assert result.close_ok is False


class TestReadOnly:
    def test_only_allow_listed_commands_ever_reach_the_device(self, make_device, tmp_path) -> None:
        device = make_device()
        client = make_client(device)
        client.info()
        client.list_dir(SCAN)
        client.download_file(r"\EFILive\Scan\SMALL.efi", tmp_path / "SMALL.efi")
        client.list_dir(r"\EFILive\Config")
        assert set(device.commands_received()) <= ALLOWED_COMMANDS
        for command, payload in device.received:
            if command == Command.OPEN:
                assert payload.rstrip(b"\x00").endswith(b":r")
            if command == Command.VOLUME:
                assert payload in (b"\x01", b"\x02")

    def test_nothing_is_written_to_the_volumes(self, make_device, tmp_path) -> None:
        device = make_device()

        def snapshot() -> list:
            return [
                [(e.name, e.data, e.attributes) for entries in vol.folders.values() for e in entries]
                for vol in device.volumes.values()
            ]

        before = snapshot()
        client = make_client(device)
        client.download_file(r"\EFILive\Scan\LOG001.efi", tmp_path / "LOG001.efi")
        assert snapshot() == before

    def test_constructor_refuses_bad_settings(self, make_device) -> None:
        with pytest.raises(ValueError):
            AutoCalClient(FrameSession(make_device()), read_block_size=0)
        with pytest.raises(ValueError):
            AutoCalClient(FrameSession(make_device()), read_block_size=49153)
        with pytest.raises(ValueError):
            AutoCalClient(FrameSession(make_device()), volume_override=3)


class TestLogging:
    def test_frame_log_contains_every_exchange(self, make_device, tmp_path) -> None:
        device = make_device()
        log = tmp_path / "frames.log"
        device.open()
        session = FrameSession(device, logger=FrameLogger(log))
        AutoCalClient(session).download_file(r"\EFILive\Scan\SMALL.efi", tmp_path / "SMALL.efi")
        lines = log.read_text(encoding="utf-8").splitlines()
        tx = [line for line in lines if " TX " in line]
        assert [line.split(" TX ")[1].split()[0] for line in tx] == [
            "PING_SELF", "GETMODEL", "CLOSE", "VOLUME", "OPEN", "VOLUME", "SIZE", "READ", "READ", "CLOSE",
        ]
        assert "CLOSE (before opening) answered 0x0188" in "\n".join(lines)
