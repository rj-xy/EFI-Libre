"""Shared fixtures: a fake device with a small, deterministic file system."""

from __future__ import annotations

import pytest
from fake_device import FakeAutoCalDevice

from efi.session import FrameSession

BLOCK = 16384
BIG_SIZE = BLOCK * 2 + 321  # two full blocks and a short final block


def payload(size: int) -> bytes:
    """Deterministic test data."""
    return bytes((i * 37 + (i >> 8)) & 0xFF for i in range(size))


BIG_DATA = payload(BIG_SIZE)
SMALL_DATA = payload(17)


@pytest.fixture
def make_device():
    def factory(**kwargs) -> FakeAutoCalDevice:
        device = FakeAutoCalDevice(**kwargs)
        scan = device.data
        scan.add_folder(r"\EFILive\Scan")
        scan.add_subdir(r"\EFILive\Scan", ".")
        scan.add_subdir(r"\EFILive\Scan", "..")
        scan.add_subdir(r"\EFILive\Scan", "Archive")
        scan.add_subdir(r"\EFILive\Scan", "Empty")
        scan.add_file(r"\EFILive\Scan", "HIDDEN.dat", b"secret", attributes=0x02)
        scan.add_file(r"\EFILive\Scan", "SYS.dat", b"sys", attributes=0x04)
        scan.add_file(
            r"\EFILive\Scan", "LOG001.efi", BIG_DATA,
            raw_datetime=0x598D6000, extra_u32=7, col1="1G1YY22G965100001", col2="LS3", col3="E38",
        )
        scan.add_file(r"\EFILive\Scan", "SMALL.efi", SMALL_DATA)
        scan.add_file(r"\EFILive\Scan", "EMPTY.efi", b"")
        scan.add_file(r"\EFILive\Scan\Archive", "OLD.ctz", payload(300))
        scan.add_folder(r"\EFILive\Tune")
        scan.add_file(r"\EFILive\Tune", "stock.ctz", payload(5000))
        scan.add_folder(r"\EFILive\Trace")
        scan.add_file(r"\EFILive\Trace", "run.xalm", payload(200))

        device.config.add_folder(r"\EFILive\Config")
        device.config.add_file(r"\EFILive\Config", "Options.txt", b"option=1\r\n")
        return device

    return factory


@pytest.fixture
def make_session(make_device):
    """A FrameSession over an opened fake device, plus the device for inspection."""

    def factory(
        device: FakeAutoCalDevice | None = None, **kwargs
    ) -> tuple[FrameSession, FakeAutoCalDevice]:
        device = device if device is not None else make_device()
        session = FrameSession(device, **kwargs)
        device.open()
        return session, device

    return factory
