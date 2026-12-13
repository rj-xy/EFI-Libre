"""Stand-ins for usb.core and usb.util, so the pyusb transport runs in tests without hardware.

Only what FtdiUsbTransport calls is modelled. Endpoint.read() returns one queued
"transfer" per call, the way a libusb bulk transfer returns a run of USB packets:
- a transfer that ends with a short packet completes as soon as its bytes arrive;
- a transfer made of whole packets only (no short packet) stays pending until
  the read's timeout fires, and libusb then hands over the bytes it did receive.
Time is a FakeClock that only moves when a mock advances it.
"""

from __future__ import annotations

import errno
import time
from array import array
from collections.abc import Callable
from typing import Any

BULK = 0x02


class FakeClock:
    """A monotonic clock in seconds that only moves when a test or a mock advances it."""

    def __init__(self) -> None:
        self.now_ms = 0

    def __call__(self) -> float:
        return self.now_ms / 1000.0

    def advance_ms(self, ms: float) -> None:
        if ms > 0:
            self.now_ms += int(ms)


class MockUSBError(IOError):
    def __init__(self, message: str, errno_code: int | None = None) -> None:
        super().__init__(message)
        self.errno = errno_code


class MockUSBTimeoutError(MockUSBError):
    def __init__(self) -> None:
        super().__init__("Libusb timeout", errno.ETIMEDOUT)


class MockEndpoint:
    def __init__(self, address: int, max_packet_size: int = 64, clock: FakeClock | None = None) -> None:
        self.bEndpointAddress = address
        self.bmAttributes = BULK
        self.wMaxPacketSize = max_packet_size
        self.clock = clock
        self.transfers: list[bytes] = []  # queued results of read(), one per USB transfer
        self.delays_ms: list[int] = []  # ms until the first byte of each transfer (missing = 0)
        self.written: list[bytes] = []
        self.read_sizes: list[int] = []
        self.read_timeouts: list[int] = []
        self.on_write: Callable[[bytes], None] | None = None  # tests wire a fake device here

    def queue(self, data: bytes, delay_ms: int = 0) -> None:
        """Queue one transfer. delay_ms is how long until its first byte is on the wire."""
        self.transfers.append(data)
        while len(self.delays_ms) < len(self.transfers):
            self.delays_ms.append(0)
        self.delays_ms[-1] = delay_ms

    def _advance(self, ms: float) -> None:
        """Pass `ms` of time: on the FakeClock when there is one, otherwise for real."""
        if ms <= 0:
            return
        if self.clock is not None:
            self.clock.advance_ms(ms)
        else:
            time.sleep(ms / 1000.0)

    def read(self, size: int, timeout: int | None = None) -> array:
        timeout = 250 if timeout is None else timeout
        self.read_sizes.append(size)
        self.read_timeouts.append(timeout)
        delay = self.delays_ms[0] if self.transfers and self.delays_ms else 0

        if not self.transfers or delay >= timeout:
            # Nothing arrives within this slice of the timeout.
            if self.transfers and self.delays_ms:
                self.delays_ms[0] -= timeout
            self._advance(timeout)
            raise MockUSBTimeoutError()
        self._advance(delay)
        if self.delays_ms:
            self.delays_ms.pop(0)
        data = self.transfers.pop(0)
        if len(data) % self.wMaxPacketSize == 0:
            self._advance(timeout - delay)  # whole packets only: no short packet to end it
        return array("B", data)

    def write(self, data: bytes, timeout: int | None = None) -> int:
        self.written.append(bytes(data))
        if self.on_write is not None:
            self.on_write(bytes(data))
        return len(data)


class MockInterface:
    def __init__(self, endpoints: list[MockEndpoint]) -> None:
        self.bInterfaceNumber = 0
        self._endpoints = endpoints

    def __iter__(self):
        return iter(self._endpoints)


class MockConfiguration(list[MockInterface]):
    pass


class MockDevice:
    def __init__(
        self,
        *,
        vid: int = 0x0403,
        pid: int = 0xE4A3,
        serial: str = "FTABC123",
        product: str = "EFILive AutoCal V2",
        manufacturer: str = "EFILive",
        kernel_driver: bool = False,
        configured: bool = True,
        max_packet_size: int = 64,
        bus: int = 3,
        address: int = 42,
        clock: FakeClock | None = None,
    ) -> None:
        self.vid, self.pid = vid, pid
        self.bus, self.address = bus, address
        self.iManufacturer, self.iProduct, self.iSerialNumber = 1, 2, 3
        self.strings = {1: manufacturer, 2: product, 3: serial}
        self.kernel_driver_active = kernel_driver
        self.configured = configured
        self.clock = clock
        self.ep_out = MockEndpoint(0x02, max_packet_size)
        self.ep_in = MockEndpoint(0x81, max_packet_size, clock)
        self.configuration = MockConfiguration([MockInterface([self.ep_out, self.ep_in])])

        self.control: list[tuple[int, int, int, int, object]] = []
        self.set_configuration_calls = 0
        self.claimed: list[int] = []
        self.released: list[int] = []
        self.disposed = False

    # -- control requests the real pyusb Device would send -------------------

    def ctrl_transfer(
        self, bmRequestType: int, bRequest: int, wValue: int = 0, wIndex: int = 0,
        data_or_wLength: Any = None, timeout: int | None = None,
    ) -> Any:
        self.control.append((bmRequestType, bRequest, wValue, wIndex, data_or_wLength))
        if data_or_wLength:  # a read, for example GET_CONFIGURATION
            return array("B", [1])
        return 0

    def is_kernel_driver_active(self, interface: int) -> bool:
        return self.kernel_driver_active

    def detach_kernel_driver(self, interface: int) -> None:
        self.kernel_driver_active = False

    def attach_kernel_driver(self, interface: int) -> None:
        self.kernel_driver_active = True

    def get_active_configuration(self) -> MockConfiguration:
        if not self.configured:
            raise MockUSBError("Configuration not set")
        return self.configuration

    def set_configuration(self) -> None:
        self.set_configuration_calls += 1
        self.configured = True


class MockCore:
    """The few pieces of usb.core the transport uses."""

    USBError = MockUSBError

    def __init__(self, devices: list[MockDevice]) -> None:
        self._devices = devices

    def find(self, find_all: bool = False, idVendor: int | None = None, idProduct: int | None = None):
        found = [d for d in self._devices if d.vid == idVendor and d.pid == idProduct]
        return found if find_all else (found[0] if found else None)


class MockUtil:
    """The few pieces of usb.util the transport uses."""

    ENDPOINT_IN = 0x80
    ENDPOINT_OUT = 0x00
    ENDPOINT_TYPE_BULK = BULK

    @staticmethod
    def endpoint_direction(address: int) -> int:
        return address & 0x80

    @staticmethod
    def endpoint_type(bmAttributes: int) -> int:
        return bmAttributes & 0x03

    @staticmethod
    def get_string(dev: MockDevice, index: int) -> str | None:
        if index == 0:
            return None
        return dev.strings.get(index)

    @staticmethod
    def find_descriptor(desc, find_all: bool = False, custom_match=None, **kws):
        found = [
            d for d in desc
            if (custom_match is None or custom_match(d))
            and all(getattr(d, key, None) == value for key, value in kws.items())
        ]
        return iter(found) if find_all else (found[0] if found else None)

    @staticmethod
    def claim_interface(dev: MockDevice, interface: int) -> None:
        dev.claimed.append(interface)

    @staticmethod
    def release_interface(dev: MockDevice, interface: int) -> None:
        dev.released.append(interface)

    @staticmethod
    def dispose_resources(dev: MockDevice) -> None:
        dev.disposed = True


def make_usb(devices: list[MockDevice]) -> tuple[MockCore, MockUtil]:
    return MockCore(devices), MockUtil()


def raising(exc: BaseException) -> Callable[..., Any]:
    """A stand-in for a USB method that fails with `exc`."""
    def fail(*args: Any, **kwargs: Any) -> Any:
        raise exc
    return fail


def packet(data: bytes) -> bytes:
    """One USB packet as the FTDI chip sends it: 2 status bytes, then up to 62 data bytes."""
    assert len(data) <= 62
    return b"\x01\x60" + data


def packets(data: bytes) -> list[bytes]:
    """Split data into 62-byte chunks, each wrapped as its own packet."""
    return [packet(data[i : i + 62]) for i in range(0, len(data), 62)]
