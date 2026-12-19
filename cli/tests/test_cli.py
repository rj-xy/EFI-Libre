"""Command-line interface: dry run, options, output and exit codes."""

from __future__ import annotations

import argparse

import pytest
from conftest import BIG_DATA, BIG_SIZE, SMALL_DATA

from efi.cli import (
    EXIT_FAILURE,
    EXIT_OK,
    EXIT_USAGE,
    build_parser,
    parse_number,
    run_cli,
)
from efi.protocol import Command

WORKED_EXAMPLE = "01 54 01 82 07 00 00 00 00 00 00 00 81 77"


def row(kind: str, attr: str, size: str, name: str, modified: str = "-") -> str:
    return f"{kind:<5} {attr:<9} {size:>12}  {modified:<19}  {name}"


class TestParsing:
    @pytest.mark.parametrize(
        "text, value",
        [("0x0403", 0x0403), ("0403", 0x0403), ("e4a3", 0xE4A3), ("E4A3", 0xE4A3),
         ("16384", 16384), ("7", 7), ("0", 0)],
    )
    def test_numbers_are_hex_unless_clearly_decimal(self, text: str, value: int) -> None:
        assert parse_number(text) == value

    @pytest.mark.parametrize("text", ["", "xyz", "0x", "12 34"])
    def test_bad_numbers(self, text: str) -> None:
        with pytest.raises(argparse.ArgumentTypeError):
            parse_number(text)

    def test_help(self) -> None:
        help_text = build_parser().format_help()
        for word in ("info", "ls", "get", "--dry-run", "--log", "--verbose", "--slot", "--vid",
                     "--pid", "--header", "--string-mode", "--block-size", "--timeout"):
            assert word in help_text

    @pytest.mark.parametrize("command", ["info", "ls", "get"])
    def test_subcommand_help_shows_defaults(self, command, capsys) -> None:
        # Sub-command options default to SUPPRESS, so their help must not use %(default)s:
        # Python 3.14 rejects it when the option is added, and older versions raise KeyError on --help.
        with pytest.raises(SystemExit) as exit_info:
            build_parser().parse_args([command, "--help"])
        assert exit_info.value.code == 0
        help_text = capsys.readouterr().out
        assert "default: 7;" in help_text
        assert "(default: 16384)" in help_text
        assert "SUPPRESS" not in help_text

    def test_defaults(self) -> None:
        args = build_parser().parse_args(["info"])
        assert (args.slot, args.vid, args.pid) == (7, 0x0403, 0xE4A3)
        assert (args.header, args.string_mode, args.block_size) == ("auto", "auto", 16384)
        assert (args.dry_run, args.log, args.verbose, args.timeout, args.volume) == (
            False, None, False, None, None,
        )

    def test_options_before_or_after_the_command(self) -> None:
        before = build_parser().parse_args(["--slot", "9", "--dry-run", "ls", r"\EFILive\Scan"])
        after = build_parser().parse_args(["ls", r"\EFILive\Scan", "--slot", "9", "--dry-run"])
        mixed = build_parser().parse_args(["--slot", "9", "ls", r"\EFILive\Scan", "--dry-run"])
        for args in (before, after, mixed):
            assert (args.command, args.slot, args.dry_run) == ("ls", 9, True)

    def test_a_command_is_required(self) -> None:
        with pytest.raises(SystemExit) as info:
            build_parser().parse_args([])
        assert info.value.code == 2


class TestDryRun:
    def test_info(self, capsys) -> None:
        assert run_cli(["--dry-run", "info"]) == EXIT_OK
        out = capsys.readouterr().out.splitlines()
        assert out[0].startswith("🟠 Dry run: no USB device opened")
        assert "slot=7 header=long string-terminator=none" in out[1]
        assert [line.split()[1] for line in out[2:]] == ["PING_SELF", "GETMODEL", "GETAPPVER"]
        assert out[3].endswith(WORKED_EXAMPLE)  # the spec's worked example, byte for byte
        assert "0x8100  14 B" in out[2] and "0x8205  14 B" in out[4]

    def test_ls(self, capsys) -> None:
        assert run_cli(["--dry-run", "ls", r"\EFILive\Scan"]) == EXIT_OK
        out = capsys.readouterr().out
        lines = out.splitlines()
        assert [line.split()[1] for line in lines[2:]] == [
            "PING_SELF", "GETMODEL", "VOLUME", "FINDFIRST", "FINDNEXT",
        ]
        assert "VOLUME     0x850F  15 B  01 54 0f 85 07 00 00 00 00 00 01 00 02" in out
        assert lines[5].endswith(r'"\EFILive\Scan/*.*"')
        assert "5c 45 46 49 4c 69 76 65 5c 53 63 61 6e 2f 2a 2e 2a" in lines[5]  # same string in hex

    def test_get_writes_nothing(self, tmp_path, capsys) -> None:
        target = tmp_path / "LOG001.efi"
        assert run_cli(["--dry-run", "get", r"\EFILive\Scan\LOG001.efi", str(target)]) == EXIT_OK
        assert list(tmp_path.iterdir()) == []
        lines = capsys.readouterr().out.splitlines()
        assert [line.split()[1] for line in lines[2:]] == [
            "PING_SELF", "GETMODEL", "CLOSE", "VOLUME", "OPEN", "VOLUME", "SIZE", "READ", "CLOSE",
        ]
        assert lines[6].endswith(r'"\EFILive\Scan\LOG001.efi:r"')  # frame 5, OPEN in read mode
        assert lines[8].endswith(r'"\EFILive\Scan\LOG001.efi"')  # frame 7, SIZE
        assert lines[9].endswith("01 54 08 85 07 00 00 00 00 00 02 00 00 40 26 56")  # READ 16384

    def test_overrides_change_the_frames(self, capsys) -> None:
        assert run_cli(
            ["--dry-run", "--header", "short", "--string-mode", "nul", "--slot", "8",
             "--block-size", "512", "ls", r"\EFILive\Scan"]
        ) == EXIT_OK
        out = capsys.readouterr().out
        assert "slot=8 header=short string-terminator=nul block-size=512" in out
        assert "PING_SELF  0x8100  10 B  01 54 00 81 08 00 00 00" in out  # 8-byte header
        assert out.count("01 54") == 5
        findfirst = next(line for line in out.splitlines() if line.split()[1] == "FINDFIRST")
        # The string is visible in hex and ends with the 00 terminator before the CRC.
        assert "5c 45 46 49 4c 69 76 65 5c 53 63 61 6e 2f 2a 2e 2a 00" in findfirst
        assert r"\EFILive" not in findfirst  # a payload with a NUL byte gets no text column

    def test_short_header_read_and_string_frames(self, capsys) -> None:
        run_cli(["--dry-run", "--header", "short", "--string-mode", "nul", "info"])
        run_cli(["--dry-run", "--header", "short", "--string-mode", "nul", "--block-size", "512",
                 "get", r"\EFILive\Scan\LOG001.efi", "/tmp/opencode/unused.efi"])
        out = capsys.readouterr().out
        read = next(line for line in out.splitlines() if line.split()[1] == "READ")
        assert "12 B  01 54 08 85 07 00 02 00 00 02" in read  # short header, count 512 = 0x0200

    def test_volume_override_for_an_unknown_prefix(self, capsys) -> None:
        assert run_cli(["--dry-run", "--volume", "1", "ls", r"\Other\Folder"]) == EXIT_OK
        out = capsys.readouterr().out
        assert "01 54 0f 85 07 00 00 00 00 00 01 00 01" in out  # VOLUME 01

    def test_unknown_prefix_without_volume_override(self, capsys) -> None:
        assert run_cli(["--dry-run", "ls", r"\Other\Folder"]) == EXIT_FAILURE
        assert "Cannot tell which volume" in capsys.readouterr().err

    def test_no_usb_is_touched_in_a_dry_run(self, monkeypatch, capsys) -> None:
        def explode(*args, **kwargs):
            raise AssertionError("USB must not be opened in a dry run")

        monkeypatch.setattr("efi.transport.load_usb_modules", explode)
        assert run_cli(["--dry-run", "info"]) == EXIT_OK


class TestAgainstFakeDevice:
    def test_info(self, make_device, capsys) -> None:
        assert run_cli(["info"], transport_override=make_device()) == EXIT_OK
        out = capsys.readouterr().out
        assert "🟢 Device answers: PING_SELF state 0x01, long header" in out
        assert "Model      ACV2 (EFILive AutoCal V2)" in out
        assert "Firmware   2.08.222" in out
        assert "Slot       7" in out

    def test_ls(self, make_device, capsys) -> None:
        assert run_cli(["ls", r"\EFILive\Scan"], transport_override=make_device()) == EXIT_OK
        lines = capsys.readouterr().out.splitlines()
        assert lines[0] == "🟢 \\EFILive\\Scan: 9 entries (volume 2)"
        assert lines[1].split() == ["TYPE", "ATTR", "SIZE", "MODIFIED", "NAME"]
        assert lines[2:11] == [
            row("DIR", "0x10 [D]", "-", ".\\"),
            row("DIR", "0x10 [D]", "-", "..\\"),
            row("DIR", "0x10 [D]", "-", "Archive\\"),
            row("DIR", "0x10 [D]", "-", "Empty\\"),
            row("FILE", "0x02 [H]", "6", "HIDDEN.dat"),
            row("FILE", "0x04 [S]", "3", "SYS.dat"),
            row("FILE", "0x00 [-]", f"{BIG_SIZE:,}", "LOG001.efi", "2024-12-13 12:00:00"),
            row("FILE", "0x00 [-]", "17", "SMALL.efi"),
            row("FILE", "0x00 [-]", "0", "EMPTY.efi"),
        ]
        assert lines[11] == "🟢 Listing ended with 0x0185 (file or folder not found)"

    def test_ls_marks_unexpected_end_code_as_needing_attention(self, make_device, capsys) -> None:
        device = make_device(listing_end_error=0x0193)
        assert run_cli(["ls", r"\EFILive\Scan"], transport_override=device) == EXIT_OK
        out = capsys.readouterr().out
        assert "🟠 Listing ended with 0x0193 (read failure)" in out
        assert "expected 0x0185" in out

    def test_get(self, make_device, tmp_path, capsys) -> None:
        target = tmp_path / "LOG001.efi"
        assert run_cli(
            ["get", r"\EFILive\Scan\LOG001.efi", str(target)], transport_override=make_device()
        ) == EXIT_OK
        assert target.read_bytes() == BIG_DATA
        out = capsys.readouterr().out
        assert f"🟢 Downloaded \\EFILive\\Scan\\LOG001.efi to {target.resolve()} " in out
        assert f"{BIG_SIZE:,} bytes in 3 block(s); size matches SIZE" in out
        assert list(tmp_path.iterdir()) == [target]

    def test_get_ended_on_0189_says_so_plainly(self, make_device, tmp_path, capsys) -> None:
        target = tmp_path / "LOG001.efi"
        assert run_cli(
            ["get", r"\EFILive\Scan\LOG001.efi", str(target)],
            transport_override=make_device(eof_mode="error"),
        ) == EXIT_OK
        assert target.read_bytes() == BIG_DATA
        out = capsys.readouterr().out
        assert "ended on error 0x0189 (end of file), not on a zero-length reply" in out

    def test_get_size_disagreement_warns_and_keeps_completed_copy(
        self, make_device, tmp_path, capsys
    ) -> None:
        target = tmp_path / "LOG001.efi"
        assert run_cli(
            ["get", r"\EFILive\Scan\LOG001.efi", str(target)],
            transport_override=make_device(reported_size=123),
        ) == EXIT_OK
        assert target.read_bytes() == BIG_DATA
        captured = capsys.readouterr()
        assert "SIZE reported 123 bytes, which differs" in captured.out
        assert "🟠 SIZE reported 123 bytes" in captured.err

    def test_get_uncheckable_size_says_so_plainly(self, make_device, tmp_path, capsys) -> None:
        target = tmp_path / "SMALL.efi"
        assert run_cli(
            ["get", r"\EFILive\Scan\SMALL.efi", str(target)],
            transport_override=make_device(size_reply=b"\x01\x02"),
        ) == EXIT_OK
        assert target.read_bytes() == SMALL_DATA
        captured = capsys.readouterr()
        assert "size not checked" in captured.out
        assert "🟠 Size could not be checked" in captured.err

    def test_get_cut_short_by_other_read_error_keeps_file_and_fails(
        self, make_device, tmp_path, capsys
    ) -> None:
        target = tmp_path / "LOG001.efi"
        device = make_device(read_error_after=16384, read_error_code=0x0193)
        assert run_cli(
            ["get", r"\EFILive\Scan\LOG001.efi", str(target)],
            transport_override=device,
        ) == EXIT_FAILURE
        err = capsys.readouterr().err
        assert "🔴 Copy of \\EFILive\\Scan\\LOG001.efi stopped before end of file" in err
        assert "0x0193 (read failure)" in err
        assert not target.exists()
        parts = list(tmp_path.glob(".*.part"))
        assert len(parts) == 1
        assert parts[0].read_bytes() == BIG_DATA[:16384]
        assert str(parts[0]) in err

    def test_get_small_block_size_and_force(self, make_device, tmp_path, capsys) -> None:
        target = tmp_path / "SMALL.efi"
        target.write_bytes(b"old")
        assert run_cli(
            ["get", r"\EFILive\Scan\SMALL.efi", str(target), "--force", "--block-size", "5"],
            transport_override=make_device(),
        ) == EXIT_OK
        assert target.read_bytes() == SMALL_DATA

    def test_get_refuses_to_overwrite(self, make_device, tmp_path, capsys) -> None:
        target = tmp_path / "SMALL.efi"
        target.write_bytes(b"old")
        assert run_cli(
            ["get", r"\EFILive\Scan\SMALL.efi", str(target)], transport_override=make_device()
        ) == EXIT_FAILURE
        assert target.read_bytes() == b"old"
        assert "--force" in capsys.readouterr().err

    def test_missing_file(self, make_device, tmp_path, capsys) -> None:
        assert run_cli(
            ["get", r"\EFILive\Scan\MISSING.efi", str(tmp_path / "MISSING.efi")],
            transport_override=make_device(),
        ) == EXIT_FAILURE
        err = capsys.readouterr().err
        assert "🔴 Device error 0x0185 (file or folder not found) in reply to OPEN" in err
        assert list(tmp_path.iterdir()) == []

    def test_unknown_folder_names_the_command(self, make_device, capsys) -> None:
        assert run_cli(
            ["ls", r"\EFILive\Scan\Nope"], transport_override=make_device()
        ) == EXIT_FAILURE
        assert "🔴 Device error 0x0183 (invalid folder) in reply to FINDFIRST" in capsys.readouterr().err

    def test_silent_device(self, make_device, capsys) -> None:
        device = make_device()
        device.mute.add(Command.PING_SELF)
        assert run_cli(["info"], transport_override=device) == EXIT_FAILURE
        assert "🔴 Device did not answer PING_SELF with the long header" in capsys.readouterr().err

    def test_warnings_after_fallbacks(self, make_device, capsys) -> None:
        device = make_device(long_header=False, require_nul=True)
        assert run_cli(["ls", r"\EFILive\Scan"], transport_override=device) == EXIT_OK
        err = capsys.readouterr().err
        assert "🟠 The device answered with the 8-byte short header" in err
        assert "🟠 Path strings are sent with a trailing 00" in err

    def test_another_model_is_flagged(self, make_device, capsys) -> None:
        assert run_cli(["info"], transport_override=make_device(model=b"FSV2")) == EXIT_OK
        captured = capsys.readouterr()
        assert "Model      FSV2 (EFILive FlashScan V2)  (not an AutoCal V2)" in captured.out
        assert "🟠 GETMODEL answered FSV2, not ACV2." in captured.err

    def test_transport_override_wins_over_dry_run(self, make_device, tmp_path, capsys) -> None:
        target = tmp_path / "SMALL.efi"
        assert run_cli(
            ["--dry-run", "get", r"\EFILive\Scan\SMALL.efi", str(target)],
            transport_override=make_device(),
        ) == EXIT_OK
        assert target.read_bytes() == SMALL_DATA


class TestLoggingOptions:
    def test_log_file_and_verbose(self, make_device, tmp_path, capsys) -> None:
        log = tmp_path / "frames.log"
        assert run_cli(
            ["info", "--log", str(log), "--verbose"], transport_override=make_device()
        ) == EXIT_OK
        text = log.read_text(encoding="utf-8")
        assert "TX  PING_SELF   " in text and "RX  GETAPPVER " in text
        assert WORKED_EXAMPLE in text
        err = capsys.readouterr().err
        assert f"🪵 TX GETMODEL (14 bytes): {WORKED_EXAMPLE}" in err
        assert "🪵 RX PING_SELF" in err
        # The log is appended to, never truncated.
        assert run_cli(["info", "--log", str(log)], transport_override=make_device()) == EXIT_OK
        assert log.read_text(encoding="utf-8").count("TX  PING_SELF") == 2

    def test_log_records_the_ignored_close_error(self, make_device, tmp_path) -> None:
        log = tmp_path / "frames.log"
        run_cli(["get", r"\EFILive\Scan\SMALL.efi", str(tmp_path / "SMALL.efi"), "--log", str(log)],
                transport_override=make_device())
        assert "CLOSE (before opening) answered 0x0188 file not open: ignored" in log.read_text(
            encoding="utf-8"
        )

    def test_log_of_a_timeout_shows_the_purge(self, make_device, tmp_path) -> None:
        log = tmp_path / "frames.log"
        device = make_device()
        device.mute.add(Command.GETAPPVER)
        run_cli(["info", "--log", str(log)], transport_override=device)
        text = log.read_text(encoding="utf-8")
        assert "GETAPPVER: no usable reply" in text and "purging both FIFOs" in text


class TestExitCodes:
    @pytest.mark.parametrize(
        "argv",
        [["--slot", "300", "info"], ["--block-size", "0", "info"], ["--block-size", "49153", "info"],
         ["--vid", "123456", "info"], ["--slot", "-1", "info"]],
    )
    def test_bad_option_values(self, argv, capsys) -> None:
        assert run_cli(argv) == EXIT_USAGE
        assert "🔴" in capsys.readouterr().err

    def test_an_option_that_is_not_a_number_is_an_argparse_error(self) -> None:
        with pytest.raises(SystemExit) as info:
            run_cli(["--pid", "not-a-number", "info"])
        assert info.value.code == EXIT_USAGE

    def test_usage_failure_and_success(self, make_device) -> None:
        assert run_cli(["--slot", "-1", "info"]) == EXIT_USAGE
        assert run_cli(["info"], transport_override=make_device()) == EXIT_OK
        device = make_device()
        device.mute.add(Command.GETMODEL)
        assert run_cli(["info"], transport_override=device) == EXIT_FAILURE
