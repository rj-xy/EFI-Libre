"""Byte-stream transport over an FTDI FT245R, implemented with pyusb.

The tool never resets the FTDI chip and sends exactly two kinds of FTDI vendor
control request. Every constant below comes from public sources:

- Linux kernel: drivers/usb/serial/ftdi_sio.h (request numbers, request types
  and wValue meanings) and drivers/usb/serial/ftdi_sio.c (wIndex for a
  single-port FT232/FT245 chip, WDR_TIMEOUT).
- libftdi1: src/ftdi.h (FTDI_DEVICE_OUT_REQTYPE, SIO_* request values) and
  src/ftdi.c (ftdi_set_latency_timer, ftdi_tcioflush, and the two status bytes
  stripped in ftdi_read_data).
"""

from __future__ import annotations

import errno
import math
import time
from abc import ABC, abstractmethod
from collections.abc import Callable
from typing import Any

from efi.errors import DeviceNotFoundError, TransportError, TransportTimeoutError

# Spec: Device identification, and Transport steps 2 to 4.
DEFAULT_VID = 0x0403  # FTDI vendor ID
DEFAULT_PID = 0xE4A3  # EFILive AutoCal V2 (FlashScan V2 is 0xE4A1)
DEFAULT_PRODUCT_DESC = "EFILive AutoCal V2"
OPEN_SETTLE_DELAY_S = 0.075  # step 2: wait 75 ms
USB_CHUNK_SIZE = 8192  # step 3: FT_SetUSBParameters IN 8192, OUT 8192
LATENCY_TIMER_MS = 2  # step 4: FT_SetLatencyTimer(2)

# bmRequestType 0x40: vendor request, device recipient, host to device.
#   Linux ftdi_sio.h: FTDI_SIO_RESET_REQUEST_TYPE and FTDI_SIO_SET_LATENCY_TIMER_REQUEST_TYPE.
#   libftdi1 ftdi.h: FTDI_DEVICE_OUT_REQTYPE.
FTDI_DEVICE_OUT_REQTYPE = 0x40

# bRequest 0x00 is FTDI_SIO_RESET; wValue says what to reset or purge.
#   Linux ftdi_sio.h: "#define FTDI_SIO_RESET 0".
#   libftdi1 ftdi.h:  SIO_RESET_REQUEST = SIO_RESET = 0.
FTDI_SIO_RESET_REQUEST = 0x00

# wValue 1 purges one FIFO and wValue 2 the other. Sending both is ftdi_tcioflush(),
# the spec's step 7 (FT_Purge RX and TX).
#   Linux ftdi_sio.h: FTDI_SIO_RESET_PURGE_RX 1, FTDI_SIO_RESET_PURGE_TX 2.
#   libftdi1 ftdi.c:  ftdi_usb_purge_rx_buffer, ftdi_usb_purge_tx_buffer.
# wValue 0 (FTDI_SIO_RESET_SIO) would reset the port. It is deliberately not defined here.
FTDI_SIO_RESET_PURGE_RX = 0x01
FTDI_SIO_RESET_PURGE_TX = 0x02

# bRequest 0x09 sets the latency timer; wValue is the timer in milliseconds.
#   Linux ftdi_sio.h: "#define FTDI_SIO_SET_LATENCY_TIMER 9".
#   libftdi1 ftdi.h:  SIO_SET_LATENCY_TIMER_REQUEST 0x09.
FTDI_SIO_SET_LATENCY_TIMER_REQUEST = 0x09

# wIndex for the single interface of an FT232/FT245.
#   Linux ftdi_sio.c: struct ftdi_private.interface is "0 for FT232/245" and is
#                    passed as wIndex by write_latency_timer().
FTDI_PORT_INDEX = 0
INTERFACE_NUMBER = 0

# Control-transfer timeout: Linux ftdi_sio.c "#define WDR_TIMEOUT 5000".
CTRL_TIMEOUT_MS = 5000

# Every bulk IN packet starts with 2 status bytes that carry no data.
#   Linux ftdi_sio.h, "DATA FORMAT / IN Endpoint": "reserves the first two bytes".
#   libftdi1 ftdi.c, ftdi_read_data: "skip FTDI status bytes".
FTDI_STATUS_BYTES = 2
FTDI_DEFAULT_MAX_PACKET_SIZE = 64  # FT245R bulk endpoints use 64-byte packets

# Each USB bulk IN read uses a short timeout slice rather than the full command
# timeout (spec Timeouts: HAPI's read loop polls in 250 ms steps). On USB, a
# reply whose wire length is an exact multiple of wMaxPacketSize (64 bytes)
# produces no short packet, so a large bulk IN transfer only completes when its
# timeout fires and libusb returns the received bytes; slicing keeps that wait
# short so the session still has time left to consume the reply.
USB_READ_SLICE_MS = 250


def strip_ftdi_status(raw: bytes, max_packet_size: int) -> bytes:
    """Remove the 2 status bytes at the start of every USB packet in a bulk IN read.

    One read is a run of whole packets plus at most one short packet at the end.
    A packet of 2 bytes or fewer is status only.
    """
    if max_packet_size <= FTDI_STATUS_BYTES:
        raise ValueError(f"Unusable FTDI packet size {max_packet_size}")
    out = bytearray()
    for offset in range(0, len(raw), max_packet_size):
        packet = raw[offset : offset + max_packet_size]
        if len(packet) > FTDI_STATUS_BYTES:
            out.extend(packet[FTDI_STATUS_BYTES:])
    return bytes(out)


class Transport(ABC):
    """A byte stream to the device.

    read() returns 1 to `count` bytes, or b"" when `timeout_ms` passed with no
    data. write() sends every byte or raises.
    """

    @abstractmethod
    def open(self) -> None:
        """Open and configure the transport."""

    @abstractmethod
    def close(self) -> None:
        """Release the device."""

    @abstractmethod
    def write(self, data: bytes, timeout_ms: int) -> None:
        """Write all of data, or raise TransportError."""

    @abstractmethod
    def read(self, count: int, timeout_ms: int) -> bytes:
        """Read up to count bytes, or b"" on timeout."""

    @abstractmethod
    def purge(self) -> None:
        """Discard pending data in both directions."""

    @abstractmethod
    def describe(self) -> dict[str, Any]:
        """Return identification details for display."""

    def __enter__(self) -> Transport:
        self.open()
        return self

    def __exit__(self, exc_type: object, exc: object, tb: object) -> None:
        self.close()


def load_usb_modules() -> tuple[Any, Any]:
    """Import pyusb lazily, so a dry run never needs it."""
    import usb.core
    import usb.util

    return usb.core, usb.util


_HINTS: dict[int | None, str] = {
    errno.EACCES: "Permission denied. Install the udev rule (README, One-time setup), "
    "then unplug and replug the device.",
    errno.EBUSY: "The device is busy: another program, a serial terminal or a virtual machine "
    "owns it. Close that and retry.",
    errno.ENODEV: "The device disconnected. Check the cable.",
    errno.ENOENT: "The device is not present. Check the cable and that it is not attached to a "
    "virtual machine.",
}


def usb_error_message(exc: Exception) -> str:
    """A pyusb error as a sentence, with a hint when one is known."""
    hint = _HINTS.get(getattr(exc, "errno", None))
    text = str(exc) or exc.__class__.__name__
    return f"{text}. {hint}" if hint else text


def _is_timeout(exc: Exception) -> bool:
    # pyusb's libusb backend raises USBTimeoutError, whose errno is ETIMEDOUT.
    return getattr(exc, "errno", None) == errno.ETIMEDOUT


class FtdiUsbTransport(Transport):
    """pyusb implementation of the spec's open sequence and byte stream."""

    def __init__(
        self,
        *,
        vid: int = DEFAULT_VID,
        pid: int = DEFAULT_PID,
        serial: str | None = None,
        product_desc: str | None = DEFAULT_PRODUCT_DESC,
        read_chunk_size: int = USB_CHUNK_SIZE,
        write_chunk_size: int = USB_CHUNK_SIZE,
        latency_timer_ms: int = LATENCY_TIMER_MS,
        read_slice_ms: int = USB_READ_SLICE_MS,
        detach_kernel_driver: bool = False,
        usb_modules: tuple[Any, Any] | None = None,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        if read_slice_ms <= 0:
            raise ValueError(f"read_slice_ms must be positive, got {read_slice_ms}")
        self.vid = vid
        self.pid = pid
        self.serial = serial
        self.product_desc = product_desc
        self.read_chunk_size = read_chunk_size
        self.write_chunk_size = write_chunk_size
        self.latency_timer_ms = latency_timer_ms
        self.read_slice_ms = read_slice_ms
        self.detach_kernel_driver = detach_kernel_driver
        self.open_settle_delay_s = OPEN_SETTLE_DELAY_S
        self._usb_modules = usb_modules  # tests inject stand-ins for usb.core and usb.util
        self._clock = clock

        self._dev: Any = None
        self._ep_in: Any = None
        self._ep_out: Any = None
        self._max_packet_size = FTDI_DEFAULT_MAX_PACKET_SIZE
        self._rx_buf = bytearray()
        self._detached_driver = False
        self._claimed = False
        self._usb_util: Any = None

    def open(self) -> None:
        usb_core, usb_util = self._usb_modules or load_usb_modules()
        self._usb_util = usb_util
        try:
            dev = self._find_device(usb_core)
            self._dev = dev
            self._prepare(usb_core, usb_util, dev)
        except TransportError:
            self.close()
            raise
        except Exception as exc:
            self.close()
            raise TransportError(f"Could not open USB device: {usb_error_message(exc)}") from exc

    def _read_string(self, dev: Any, index: int) -> str | None:
        if not index:
            return None
        try:
            return self._usb_util.get_string(dev, index)
        except Exception:
            return None

    def _find_device(self, usb_core: Any) -> Any:
        matches = list(usb_core.find(find_all=True, idVendor=self.vid, idProduct=self.pid))
        if not matches:
            raise DeviceNotFoundError(
                f"No USB device with ID {self.vid:04x}:{self.pid:04x} is connected. "
                "Check the cable and that the device is not attached to a virtual machine."
            )
        if len(matches) > 1:
            if self.serial is not None:
                matches = [d for d in matches if self._read_string(d, d.iSerialNumber) == self.serial]
            elif self.product_desc:
                preferred = [d for d in matches if self._read_string(d, d.iProduct) == self.product_desc]
                matches = preferred or matches
        if len(matches) != 1:
            listing = ", ".join(
                f"bus {d.bus} address {d.address} (serial {self._read_string(d, d.iSerialNumber)})"
                for d in matches
            )
            raise DeviceNotFoundError(
                f"{len(matches)} devices match {self.vid:04x}:{self.pid:04x}: {listing}. "
                "Pass --serial to choose one."
            )
        return matches[0]

    def _prepare(self, usb_core: Any, usb_util: Any, dev: Any) -> None:
        label = f"{self.vid:04x}:{self.pid:04x} (bus {dev.bus} address {dev.address})"
        try:
            if dev.is_kernel_driver_active(INTERFACE_NUMBER):
                if not self.detach_kernel_driver:
                    raise TransportError(
                        f"A kernel driver (probably ftdi_sio) is bound to {label}. "
                        "Retry with --detach-kernel-driver, or unbind it yourself."
                    )
                dev.detach_kernel_driver(INTERFACE_NUMBER)
                self._detached_driver = True

            # SET_CONFIGURATION resets the chip, so it is sent only while no configuration is active.
            try:
                config = dev.get_active_configuration()
            except usb_core.USBError as exc:
                if "Configuration not set" not in str(exc):
                    raise
                dev.set_configuration()
                config = dev.get_active_configuration()

            interface = usb_util.find_descriptor(config, bInterfaceNumber=INTERFACE_NUMBER)
            if interface is None:
                raise TransportError(f"USB device {label} has no interface 0")
            usb_util.claim_interface(dev, INTERFACE_NUMBER)
            self._claimed = True

            def bulk_endpoints(direction: int) -> list[Any]:
                def match(endpoint: Any) -> bool:
                    return (
                        usb_util.endpoint_type(endpoint.bmAttributes) == usb_util.ENDPOINT_TYPE_BULK
                        and usb_util.endpoint_direction(endpoint.bEndpointAddress) == direction
                    )

                # find_descriptor returns an iterator when find_all is set.
                return list(usb_util.find_descriptor(interface, find_all=True, custom_match=match))

            endpoints_in = bulk_endpoints(usb_util.ENDPOINT_IN)
            endpoints_out = bulk_endpoints(usb_util.ENDPOINT_OUT)
            if len(endpoints_in) != 1 or len(endpoints_out) != 1:
                raise TransportError(
                    f"USB device {label} does not expose one bulk IN and one bulk OUT endpoint"
                )
            self._ep_in, self._ep_out = endpoints_in[0], endpoints_out[0]
            self._max_packet_size = self._ep_in.wMaxPacketSize or FTDI_DEFAULT_MAX_PACKET_SIZE

            time.sleep(self.open_settle_delay_s)  # step 2
            self._vendor_request(FTDI_SIO_SET_LATENCY_TIMER_REQUEST, self.latency_timer_ms)  # step 4
            self.purge()  # step 7
        except TransportError:
            raise
        except Exception as exc:
            raise TransportError(
                f"Could not configure USB device {label}: {usb_error_message(exc)}"
            ) from exc

    def close(self) -> None:
        dev, self._dev = self._dev, None
        self._ep_in = self._ep_out = None
        self._rx_buf.clear()
        if dev is None:
            return
        try:
            if self._claimed:
                self._usb_util.release_interface(dev, INTERFACE_NUMBER)
            if self._detached_driver:
                dev.attach_kernel_driver(INTERFACE_NUMBER)
        except Exception:
            pass
        finally:
            self._claimed = False
            self._detached_driver = False
            try:
                self._usb_util.dispose_resources(dev)
            except Exception:
                pass

    def _vendor_request(self, request: int, value: int) -> None:
        try:
            self._dev.ctrl_transfer(
                FTDI_DEVICE_OUT_REQTYPE,
                request,
                value,
                FTDI_PORT_INDEX,
                None,  # wLength 0: no data stage
                CTRL_TIMEOUT_MS,
            )
        except Exception as exc:
            raise TransportError(
                f"FTDI control request 0x{request:02X} (value {value}) failed: {usb_error_message(exc)}"
            ) from exc

    def purge(self) -> None:
        if self._dev is None:
            raise TransportError("Transport is not open")
        self._rx_buf.clear()
        self._vendor_request(FTDI_SIO_RESET_REQUEST, FTDI_SIO_RESET_PURGE_RX)
        self._vendor_request(FTDI_SIO_RESET_REQUEST, FTDI_SIO_RESET_PURGE_TX)

    def write(self, data: bytes, timeout_ms: int) -> None:
        if self._ep_out is None:
            raise TransportError("Transport is not open")
        offset = 0
        try:
            while offset < len(data):
                chunk = bytes(data[offset : offset + self.write_chunk_size])
                offset += int(self._ep_out.write(chunk, timeout=timeout_ms))
        except Exception as exc:
            if _is_timeout(exc):
                raise TransportTimeoutError(f"USB write timed out after {timeout_ms} ms") from exc
            raise TransportError(f"USB write failed: {usb_error_message(exc)}") from exc

    def read(self, count: int, timeout_ms: int) -> bytes:
        """Read up to count bytes.

        Buffered bytes are always returned immediately, whatever timeout_ms or
        the clock says. Otherwise USB bulk IN reads are issued in short slices
        (read_slice_ms) until any payload bytes arrive or timeout_ms elapses,
        keeping packet boundaries aligned for FTDI status-byte stripping.
        """
        if self._rx_buf:
            out = bytes(self._rx_buf[:count])
            del self._rx_buf[:count]
            return out
        if self._ep_in is None:
            raise TransportError("Transport is not open")
        if timeout_ms <= 0:
            return b""

        deadline = self._clock() + timeout_ms / 1000.0
        while True:
            remaining_s = deadline - self._clock()
            if remaining_s <= 0:
                return b""
            slice_ms = min(self.read_slice_ms, max(1, math.ceil(remaining_s * 1000)))
            try:
                raw = self._ep_in.read(self.read_chunk_size, timeout=slice_ms)
            except Exception as exc:
                if _is_timeout(exc):
                    continue  # slice timed out with 0 bytes; keep waiting until deadline
                raise TransportError(f"USB read failed: {usb_error_message(exc)}") from exc

            payload = strip_ftdi_status(bytes(raw), self._max_packet_size)
            if not payload:
                continue  # status-only packet: nothing to deliver yet
            out, self._rx_buf = payload[:count], bytearray(payload[count:])
            return out

    def describe(self) -> dict[str, Any]:
        dev = self._dev
        return {
            "usb_id": f"{self.vid:04x}:{self.pid:04x}",
            "bus": dev.bus,
            "address": dev.address,
            "manufacturer": self._read_string(dev, dev.iManufacturer),
            "product": self._read_string(dev, dev.iProduct),
            "serial": self._read_string(dev, dev.iSerialNumber),
            "kernel_driver_detached": self._detached_driver,
        }
