"""Clean-room read-only Linux client for the EFILive AutoCal V2 file protocol."""

from importlib.metadata import PackageNotFoundError, version

try:
    __version__ = version("efi-cli")
except PackageNotFoundError:  # running from a source tree that was never installed
    __version__ = "0.0.0+unknown"
