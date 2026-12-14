"""Transport layer: FTDI constants, status-byte stripping, the pyusb transport over a mock,
USB read timing on a fake clock, and the dry-run transport. No real USB device is ever opened."""

from __future__ import annotations

import errno

import pytest
from conftest import BIG_DATA, BIG_SIZE, SMALL_DATA
from fake_device import FakeAutoCalDevice
from usb_mock import (
    FakeClock,
    MockDevice,
    MockUSBError,
    MockUSBTimeoutError,
    make_usb,
    packet,
    packets,
    raising,
)

import efi.transport as transport_module
from efi.client import AutoCalClient
from efi.dryrun import DryRunTransport
from efi.errors import DeviceNotFoundError, TransportError, TransportTimeoutError
from efi.protocol import (
    LONG_HEADER_LEN,
    MAX_PAYLOAD_LEN,
    SHORT_HEADER_LEN,
    Command,
    build_request,
    command_name,
    crc16_arc,
)
from efi.session import FrameSession
from efi.transport import (
    CTRL_TIMEOUT_MS,
    DEFAULT_PID,
    DEFAULT_VID,
    FTDI_DEVICE_OUT_REQTYPE,
    FTDI_PORT_INDEX,
    FTDI_SIO_RESET_PURGE_RX,
    FTDI_SIO_RESET_PURGE_TX,
    FTDI_SIO_RESET_REQUEST,
    FTDI_SIO_SET_LATENCY_TIMER_REQUEST,
    FTDI_STATUS_BYTES,
    LATENCY_TIMER_MS,
    USB_CHUNK_SIZE,
    USB_READ_SLICE_MS,
    FtdiUsbTransport,
    strip_ftdi_status,
)

SLICE = USB_READ_SLICE_MS  # 250 ms, as HAPI's read loop polls


def _transport(dev: MockDevice, **kwargs) -> FtdiUsbTransport:
    core, util = make_usb([dev])
    transport = FtdiUsbTransport(usb_modules=(core, util), **kwargs)
    transport.open_settle_delay_s = 0
    return transport


def _link(
    mock: MockDevice, fake: FakeAutoCalDevice, *, delay_ms: int = 0, pieces: int | None = 1
) -> None:
    """Wire the mock USB endpoints to a fake device, as the FTDI chip would.

    Each reply is queued as `pieces` separate USB transfers (one packet per
    transfer when pieces is None), each starting delay_ms after the previous one.
    """
    def on_write(data: bytes) -> None:
        fake.write(data, 1000)
        to_host = bytearray()
        while True:
            chunk = fake.read(65536, 1000)
            if not chunk:
                break
            to_host.extend(chunk)
        usb_packets = packets(bytes(to_host))
        per_piece = 1 if pieces is None else max(1, -(-len(usb_packets) // pieces))
        for start in range(0, len(usb_packets), per_piece):
            mock.ep_in.queue(b"".join(usb_packets[start : start + per_piece]), delay_ms)

    fake.open()
    mock.ep_out.on_write = on_write


def _timed(**kwargs) -> tuple[FtdiUsbTransport, MockDevice, FakeClock]:
    """A transport over a mock device whose time only moves when a mock advances it."""
    clock = FakeClock()
    device = MockDevice(clock=clock)
    transport = _transport(device, clock=clock, read_slice_ms=SLICE, **kwargs)
    return transport, device, clock


def _collect(transport: FtdiUsbTransport, count: int, timeout_ms: int) -> bytes:
    """What the session does: keep reading until count bytes are in."""
    got = bytearray()
    while len(got) < count:
        chunk = transport.read(count - len(got), timeout_ms)
        if not chunk:
            raise TimeoutError(f"Expected {count} bytes, got {len(got)}")
        got.extend(chunk)
    return bytes(got)


class TestConstants:
    def test_values_from_public_ftdi_documentation(self) -> None:
        assert (DEFAULT_VID, DEFAULT_PID) == (0x0403, 0xE4A3)
        assert FTDI_DEVICE_OUT_REQTYPE == 0x40  # ftdi_sio.h: *_REQUEST_TYPE 0x40
        assert FTDI_SIO_RESET_REQUEST == 0x00  # ftdi_sio.h: FTDI_SIO_RESET 0
        assert FTDI_SIO_RESET_PURGE_RX == 0x01  # ftdi_sio.h: FTDI_SIO_RESET_PURGE_RX 1
        assert FTDI_SIO_RESET_PURGE_TX == 0x02  # ftdi_sio.h: FTDI_SIO_RESET_PURGE_TX 2
        assert FTDI_SIO_SET_LATENCY_TIMER_REQUEST == 0x09  # ftdi_sio.h: FTDI_SIO_SET_LATENCY_TIMER 9
        assert FTDI_PORT_INDEX == 0  # ftdi_sio.c: interface is 0 for FT232/FT245
        assert CTRL_TIMEOUT_MS == 5000  # ftdi_sio.c: WDR_TIMEOUT

    def test_spec_transport_settings(self) -> None:
        assert USB_CHUNK_SIZE == 8192  # FT_SetUSBParameters IN 8192, OUT 8192
        assert LATENCY_TIMER_MS == 2  # FT_SetLatencyTimer 2
        assert FTDI_STATUS_BYTES == 2  # two status bytes per packet
        assert USB_READ_SLICE_MS == 250  # spec Timeouts: the Windows software polls in 250 ms steps

    def test_the_port_reset_is_not_defined_anywhere(self) -> None:
        """wValue 0 of FTDI_SIO_RESET is a reset. The spec says never to reset the chip."""
        assert not hasattr(transport_module, "FTDI_SIO_RESET_SIO")
        assert {FTDI_SIO_RESET_PURGE_RX, FTDI_SIO_RESET_PURGE_TX} == {1, 2}


class TestStripStatusBytes:
    def test_nothing_read(self) -> None:
        assert strip_ftdi_status(b"", 64) == b""

    def test_status_only_packet(self) -> None:
        assert strip_ftdi_status(b"\x01\x60", 64) == b""

    def test_one_short_packet(self) -> None:
        assert strip_ftdi_status(b"\x01\x60hello", 64) == b"hello"

    def test_several_packets_in_one_transfer(self) -> None:
        transfer = packet(b"A" * 62) + packet(b"B" * 62) + packet(b"end")
        assert strip_ftdi_status(transfer, 64) == b"A" * 62 + b"B" * 62 + b"end"

    def test_full_packet_then_status_only_packet(self) -> None:
        assert strip_ftdi_status(packet(b"A" * 62) + b"\x01\x60", 64) == b"A" * 62

    def test_transfer_of_exactly_one_packet(self) -> None:
        assert strip_ftdi_status(packet(b"A" * 62), 64) == b"A" * 62

    def test_transfer_cut_at_a_packet_boundary(self) -> None:
        """Sliced reads hand over whole packets only, so each result starts on a boundary."""
        first = packet(b"A" * 62) + packet(b"B" * 62)  # ends on a packet boundary
        second = packet(b"C" * 62) + packet(b"end")
        assert strip_ftdi_status(first, 64) + strip_ftdi_status(second, 64) == (
            b"A" * 62 + b"B" * 62 + b"C" * 62 + b"end"
        )

    def test_other_packet_sizes(self) -> None:
        big = b"\x01\x60" + b"x" * 510  # a 512-byte packet, as on FT2232H
        assert strip_ftdi_status(big, 512) == b"x" * 510

    def test_unusable_packet_size(self) -> None:
        with pytest.raises(ValueError):
            strip_ftdi_status(b"\x01\x60", 2)


class TestOpenSequence:
    def test_latency_timer_then_both_purges(self) -> None:
        device = MockDevice()
        transport = _transport(device)
        with transport:
            assert device.claimed == [0]
            # (bmRequestType, bRequest, wValue, wIndex, data stage)
            assert device.control == [
                (0x40, 0x09, 2, 0, None),  # set latency timer to 2 ms
                (0x40, 0x00, 1, 0, None),  # purge RX FIFO
                (0x40, 0x00, 2, 0, None),  # purge TX FIFO
            ]
            assert device.set_configuration_calls == 0  # never reset by SET_CONFIGURATION
        assert device.released == [0]
        assert device.disposed

    def test_describe_reads_the_descriptors(self) -> None:
        transport = _transport(MockDevice())
        with transport:
            assert transport.describe() == {
                "usb_id": "0403:e4a3",
                "bus": 3,
                "address": 42,
                "manufacturer": "EFILive",
                "product": "EFILive AutoCal V2",
                "serial": "FTABC123",
                "kernel_driver_detached": False,
            }

    def test_set_configuration_only_while_unconfigured(self) -> None:
        device = MockDevice(configured=False)
        with _transport(device):
            assert device.set_configuration_calls == 1
            assert device.claimed == [0]

    def test_no_device(self) -> None:
        core, util = make_usb([])
        with pytest.raises(DeviceNotFoundError, match="not attached to a virtual machine"):
            FtdiUsbTransport(usb_modules=(core, util)).open()

    def test_several_matching_devices(self) -> None:
        first = MockDevice(serial="AAA", address=1)
        second = MockDevice(serial="BBB", address=2)
        core, util = make_usb([first, second])
        with pytest.raises(DeviceNotFoundError, match="--serial"):
            FtdiUsbTransport(usb_modules=(core, util)).open()
        with FtdiUsbTransport(usb_modules=(core, util), serial="AAA") as transport:
            assert transport.describe()["serial"] == "AAA"

    def test_other_products_do_not_match(self) -> None:
        acv2 = MockDevice(serial="AAA", address=1)
        flashscan = MockDevice(pid=0xE4A1, serial="CCC", product="EFILive FlashScan V2", address=3)
        core, util = make_usb([flashscan, acv2])
        with FtdiUsbTransport(usb_modules=(core, util)) as transport:  # default PID is the AutoCal
            assert transport.describe()["serial"] == "AAA"
        with FtdiUsbTransport(usb_modules=(core, util), pid=0xE4A1, product_desc=None) as transport:
            assert transport.describe()["serial"] == "CCC"

    def test_kernel_driver_is_not_detached_unless_asked(self) -> None:
        device = MockDevice(kernel_driver=True)
        transport = _transport(device)
        with pytest.raises(TransportError, match="--detach-kernel-driver"):
            transport.open()
        assert device.claimed == [] and device.kernel_driver_active

    def test_kernel_driver_detached_and_reattached_when_asked(self) -> None:
        device = MockDevice(kernel_driver=True)
        transport = _transport(device)
        transport.detach_kernel_driver = True
        with transport:
            assert device.kernel_driver_active is False
            assert transport.describe()["kernel_driver_detached"] is True
        assert device.kernel_driver_active is True

    def test_usb_error_while_opening_carries_a_hint(self) -> None:
        device = MockDevice()
        core, util = make_usb([device])
        device.get_active_configuration = raising(
            MockUSBError("Access denied (insufficient permissions)", errno.EACCES)
        )
        with pytest.raises(TransportError, match="udev rule"):
            FtdiUsbTransport(usb_modules=(core, util)).open()


class TestByteStream:
    def test_write_is_split_into_8192_byte_transfers(self) -> None:
        device = MockDevice()
        with _transport(device) as transport:
            transport.write(bytes(range(256)) * 80, 1000)  # 20,480 bytes
        assert [len(chunk) for chunk in device.ep_out.written] == [8192, 8192, 4096]

    def test_write_timeout(self) -> None:
        device = MockDevice()
        device.ep_out.write = raising(MockUSBTimeoutError())
        with _transport(device) as transport, pytest.raises(TransportTimeoutError):
            transport.write(b"x", 1000)

    def test_read_spans_packets_and_keeps_the_surplus(self) -> None:
        device = MockDevice()
        with _transport(device) as transport:
            device.ep_in.transfers.append(packet(b"A" * 62) + packet(b"BCDE"))
            assert transport.read(1, 1000) == b"A"
            assert transport.read(61, 1000) == b"A" * 61
            assert transport.read(4, 1000) == b"BCDE"
            assert device.ep_in.read_sizes == [8192]  # one USB read served all three calls

    def test_read_waits_through_a_status_only_packet(self) -> None:
        device = MockDevice()
        with _transport(device) as transport:
            device.ep_in.transfers += [b"\x01\x60", packet(b"later")]
            assert transport.read(5, 1000) == b"later"
            assert len(device.ep_in.read_sizes) == 2

    def test_each_read_returns_one_transfer_and_the_session_loops(self) -> None:
        device = MockDevice()
        with _transport(device) as transport:
            device.ep_in.transfers += [packet(b"ab"), packet(b"cd")]
            assert transport.read(4, 1000) == b"ab"  # a short packet ends the USB transfer
            assert transport.read(4, 1000) == b"cd"

    def test_read_timeout_returns_nothing(self) -> None:
        transport, _, clock = _timed()
        with transport:
            assert transport.read(1, 50) == b""
        assert clock.now_ms == 50

    def test_read_error_is_a_transport_error(self) -> None:
        device = MockDevice()
        device.ep_in.read = raising(MockUSBError("Input/output error", errno.EIO))
        with _transport(device) as transport, pytest.raises(TransportError, match="USB read failed"):
            transport.read(1, 1000)

    def test_read_and_write_need_an_open_transport(self) -> None:
        transport = FtdiUsbTransport()
        with pytest.raises(TransportError):
            transport.read(1, 10)
        with pytest.raises(TransportError):
            transport.write(b"x", 10)
        with pytest.raises(TransportError):
            transport.purge()

    def test_purge_sends_both_fifo_requests(self) -> None:
        device = MockDevice()
        with _transport(device) as transport:
            device.control.clear()
            transport.purge()
        assert device.control == [(0x40, 0x00, 1, 0, None), (0x40, 0x00, 2, 0, None)]


class TestReadTiming:
    """USB timing: a bulk IN transfer ends only when its buffer is full, a short packet
    arrives, or the timeout fires. The FTDI chip sends nothing once its FIFO is empty, so a
    reply made of whole packets is handed over only at the timeout. Time is a FakeClock."""

    def test_a_reply_of_exactly_64_wire_bytes_is_read_after_one_slice(self) -> None:
        """One whole packet: no short packet, so USB delivers it when the slice times out."""
        transport, device, clock = _timed()
        with transport:
            device.ep_in.queue(packet(b"A" * 62))
            assert transport.read(62, 5000) == b"A" * 62
        assert clock.now_ms == SLICE  # one slice, not the whole 5 s timeout
        assert device.ep_in.read_timeouts == [SLICE]

    def test_a_reply_of_exactly_128_wire_bytes_is_read_after_one_slice(self) -> None:
        """Two whole packets: 128 bytes on the wire, 124 of data."""
        transport, device, clock = _timed()
        with transport:
            device.ep_in.queue(packet(b"A" * 62) + packet(b"B" * 62))
            assert transport.read(124, 5000) == b"A" * 62 + b"B" * 62
        assert clock.now_ms == SLICE

    def test_whole_packets_then_a_short_packet(self) -> None:
        transport, device, clock = _timed()
        with transport:
            device.ep_in.queue(packet(b"A" * 62) + packet(b"B" * 62))  # ends on a packet boundary
            device.ep_in.queue(packet(b"C" * 62) + packet(b"end"))
            assert _collect(transport, 189, 5000) == b"A" * 62 + b"B" * 62 + b"C" * 62 + b"end"
        assert clock.now_ms == SLICE  # the second transfer ends on its short packet at once

    def test_a_reply_that_starts_after_more_than_one_slice(self) -> None:
        transport, device, clock = _timed()
        with transport:
            device.ep_in.queue(packet(b"late"), delay_ms=700)
            assert transport.read(4, 5000) == b"late"
        assert clock.now_ms == 700  # two empty 250 ms slices, then 200 ms
        assert device.ep_in.read_timeouts == [SLICE, SLICE, SLICE]

    def test_a_silent_device_times_out(self) -> None:
        transport, device, clock = _timed()
        with transport:
            assert transport.read(1, 5000) == b""
        assert clock.now_ms == 5000
        assert max(device.ep_in.read_timeouts) == SLICE  # never one long blocking read

    def test_a_slice_never_exceeds_the_time_left(self) -> None:
        transport, device, clock = _timed()
        with transport:
            assert transport.read(1, 100) == b""
        assert device.ep_in.read_timeouts == [100]
        assert clock.now_ms == 100

    def test_a_reply_in_many_small_pieces_still_completes(self) -> None:
        transport, device, clock = _timed()
        with transport:
            for index in range(20):
                device.ep_in.queue(packet(bytes([65 + index])), delay_ms=100)
            assert _collect(transport, 20, 5000) == bytes(range(65, 85))
        assert clock.now_ms == 2000  # one piece every 100 ms

    def test_buffered_bytes_are_delivered_whatever_the_clock_says(self) -> None:
        transport, device, clock = _timed()
        with transport:
            device.ep_in.queue(packet(b"abcdef"))
            assert transport.read(1, 5000) == b"a"
            clock.advance_ms(24 * 60 * 60 * 1000)  # a day later, with no time left to wait
            assert transport.read(5, 0) == b"bcdef"

    def test_a_transport_that_dribbles_returns_what_arrives_within_the_timeout(self) -> None:
        transport, device, clock = _timed()
        with transport:
            device.ep_in.queue(packet(b"x"), delay_ms=4000)
            assert transport.read(3, 5000) == b"x"
        assert clock.now_ms == 4000


class TestFullStackOverMockUsb:
    """FrameSession -> FtdiUsbTransport -> mock USB -> fake device, with real packet framing."""

    @staticmethod
    def _stack(fake: FakeAutoCalDevice, **client_kwargs):
        clock = FakeClock()
        mock = MockDevice(clock=clock)
        core, util = make_usb([mock])
        transport = _transport(mock, clock=clock)
        session = FrameSession(transport, clock=clock)
        return transport, AutoCalClient(session, **client_kwargs), mock, clock

    def test_download_is_byte_exact_through_ftdi_packets(self, tmp_path) -> None:
        fake = FakeAutoCalDevice()
        fake.data.add_folder(r"\EFILive\Scan")
        fake.data.add_file(r"\EFILive\Scan", "LOG001.efi", BIG_DATA)
        fake.data.add_file(r"\EFILive\Scan", "SMALL.efi", SMALL_DATA)
        transport, client, mock, _clock = self._stack(fake, read_block_size=4096)
        _link(mock, fake)

        target = tmp_path / "LOG001.efi"
        with transport:
            info = client.info()
            assert str(info.firmware_version) == "2.08.222"
            result = client.download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert target.read_bytes() == BIG_DATA
        assert (result.bytes_written, result.size.reported) == (BIG_SIZE, BIG_SIZE)
        # Every byte the host wrote went out in whole USB transfers, in order.
        assert b"".join(mock.ep_out.written) == b"".join(fake.consumed)

    def test_timeout_purges_the_chip(self) -> None:
        fake = FakeAutoCalDevice()
        fake.mute.add(Command.GETMODEL)
        transport, client, mock, clock = self._stack(fake)
        with transport:
            mock.control.clear()
            with pytest.raises(TransportTimeoutError, match="No reply bytes for 5000 ms"):
                client.session.exchange(Command.GETMODEL)
            assert mock.control == [(0x40, 0x00, 1, 0, None), (0x40, 0x00, 2, 0, None)]
        assert clock.now_ms == 5000  # a silent device still times out, after exactly one timeout

    @pytest.mark.parametrize("padding, wire_bytes", [(43, 64), (105, 128)])
    def test_replies_that_fill_whole_usb_packets_are_read_correctly(
        self, padding: int, wire_bytes: int
    ) -> None:
        """The GETMODEL reply is 12 + 4 + padding + 3 bytes: 62 or 124, so exactly 1 or 2 whole
        64-byte packets. No short packet ends it, so USB hands it over at the slice timeout."""
        fake = FakeAutoCalDevice(model=b"ACV2" + b" " * padding)
        transport, client, mock, clock = self._stack(fake)
        _link(mock, fake)
        with transport:
            info = client.info()
        assert info.model_code == "ACV2"
        assert info.firmware_version.major == 2
        assert clock.now_ms == SLICE  # delivered after one 250 ms slice, well inside the timeout
        assert fake.purges == 0  # the reply was never mistaken for a timeout
        assert max(mock.ep_in.read_timeouts) == SLICE

    def test_replies_that_start_late_are_read_correctly(self) -> None:
        """Every reply starts 700 ms after its request: later than one slice, inside the timeout."""
        fake = FakeAutoCalDevice()
        transport, client, mock, clock = self._stack(fake)
        _link(mock, fake, delay_ms=700)
        fake.data.add_folder(r"\EFILive\Scan")
        fake.data.add_file(r"\EFILive\Scan", "SMALL.efi", SMALL_DATA)
        with transport:
            assert client.info().model_code == "ACV2"
            result = client.download_file(
                r"\EFILive\Scan\SMALL.efi", "/tmp/opencode/unused.efi", write_file=False
            )
            assert result.bytes_written == len(SMALL_DATA)
        assert fake.purges == 0
        assert clock.now_ms == len(fake.received) * 700  # every reply arrived 700 ms after its request

    def test_replies_in_many_small_pieces_are_read_correctly(self, tmp_path) -> None:
        fake = FakeAutoCalDevice()
        transport, client, mock, clock = self._stack(fake, read_block_size=1024)
        _link(mock, fake, delay_ms=100, pieces=None)  # one USB packet per transfer, 100 ms apart
        fake.data.add_folder(r"\EFILive\Scan")
        fake.data.add_file(r"\EFILive\Scan", "LOG001.efi", BIG_DATA)
        target = tmp_path / "LOG001.efi"
        with transport:
            client.download_file(r"\EFILive\Scan\LOG001.efi", target)
        assert target.read_bytes() == BIG_DATA
        assert fake.purges == 0

    def test_a_trickling_device_cannot_hang_the_tool(self) -> None:
        """One packet every 4 s is inside the 5 s idle timeout, but the reply must still end."""
        fake = FakeAutoCalDevice(model=b"ACV2" + b" " * 1000)  # a 1019-byte reply: 17 packets
        transport, client, mock, clock = self._stack(fake)
        _link(mock, fake, delay_ms=4000, pieces=None)
        with transport:
            with pytest.raises(TransportTimeoutError, match="4 x 5000 ms"):
                client.session.exchange(Command.GETMODEL)
        assert clock.now_ms == 4 * 5000  # stopped at the overall limit, not after 17 x 4 s


class TestDryRunTransport:
    def test_records_the_real_frames_and_needs_no_usb(self) -> None:
        transport = DryRunTransport()
        with transport:
            session = FrameSession(transport)
            AutoCalClient(session).info()
        assert [command_name(f.command) for f in transport.recorded_frames] == [
            "PING_SELF", "GETMODEL", "GETAPPVER",
        ]
        for recorded in transport.recorded_frames:
            assert recorded.frame == build_request(
                recorded.command, recorded.payload, slot=7, long_header=True
            )
            assert len(recorded.frame) == LONG_HEADER_LEN + len(recorded.payload) + 2
        assert crc16_arc(transport.recorded_frames[1].frame[:-2]) == 0x7781

    def test_short_header(self) -> None:
        transport = DryRunTransport(long_header=False)
        with transport:
            FrameSession(transport, header_mode="short").ping()
        assert len(transport.recorded_frames[0].frame) == SHORT_HEADER_LEN + 2

    def test_listing_shows_findfirst_and_findnext(self) -> None:
        transport = DryRunTransport()
        with transport:
            result = AutoCalClient(FrameSession(transport)).list_dir(r"\EFILive\Scan")
        assert [e.name for e in result.entries] == ["DRYRUN.efi"]  # one record, then end of list
        assert result.end_error_code == 0x0185
        assert [command_name(f.command) for f in transport.recorded_frames] == [
            "PING_SELF", "GETMODEL", "VOLUME", "FINDFIRST", "FINDNEXT",
        ]
        findfirst = transport.recorded_frames[3]
        assert findfirst.payload == rb"\EFILive\Scan/*.*"

    def test_download_sequence(self, tmp_path) -> None:
        transport = DryRunTransport()
        target = tmp_path / "out.efi"
        with transport:
            AutoCalClient(FrameSession(transport), read_block_size=MAX_PAYLOAD_LEN).download_file(
                r"\EFILive\Scan\LOG001.efi", target, write_file=False
            )
        assert not target.exists()
        assert [command_name(f.command) for f in transport.recorded_frames] == [
            "PING_SELF", "GETMODEL", "CLOSE", "VOLUME", "OPEN", "VOLUME", "SIZE", "READ", "CLOSE",
        ]
        assert transport.recorded_frames[4].payload == rb"\EFILive\Scan\LOG001.efi:r"
        assert transport.recorded_frames[7].payload == MAX_PAYLOAD_LEN.to_bytes(2, "little")

    def test_describe(self) -> None:
        assert DryRunTransport().describe() == {"mode": "dry-run", "long_header": True}

    def test_truncated_frame_is_refused(self) -> None:
        with pytest.raises(TransportError):
            DryRunTransport().write(b"\x01\x54", 0)
