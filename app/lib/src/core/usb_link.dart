import 'dart:typed_data';

/// Raw USB access to one FTDI-based EFILive device, one implementation per
/// platform: WebUSB in the browser, the Android USB host API on Android, and
/// fakes in tests.
///
/// It knows nothing about FTDI status bytes or the AutoCal protocol: that is
/// the job of `FtdiTransport` in `ftdi_transport.dart`.
abstract class UsbLink {
  /// Open the device, select its configuration, claim interface 0 and find
  /// its one bulk IN and one bulk OUT endpoint.
  ///
  /// Throws [UsbLinkException] when that fails.
  Future<void> open();

  /// Release the interface and close the device. Never throws.
  Future<void> close();

  /// wMaxPacketSize of the bulk IN endpoint (64 on the FT245R). Valid after
  /// [open].
  int get maxPacketSize;

  /// A vendor control transfer to the device with no data stage
  /// (bmRequestType 0x40, wLength 0). Used for FTDI purge and latency timer.
  Future<void> controlOut(int request, int value, int index);

  /// Send all of [data] on the bulk OUT endpoint.
  ///
  /// Throws [UsbLinkTimeoutException] if it does not complete within
  /// [timeoutMs], or [UsbLinkException] on any other failure.
  Future<void> bulkOut(Uint8List data, int timeoutMs);

  /// One bulk IN transfer of up to [length] bytes, raw from the wire (FTDI
  /// status bytes included).
  ///
  /// Returns an empty list when nothing arrived within [timeoutMs]. No bytes
  /// may be lost: an implementation that cannot cancel a transfer must keep
  /// it and return its data on the next call. Throws [UsbLinkException] on
  /// failure.
  Future<Uint8List> bulkIn(int length, int timeoutMs);

  /// Identification for display: keys such as `usbId`, `manufacturer`,
  /// `product`, `serial`. Valid after [open].
  Map<String, String> describe();
}

class UsbLinkException implements Exception {
  UsbLinkException(this.message);
  final String message;
  @override
  String toString() => message;
}

class UsbLinkTimeoutException extends UsbLinkException {
  UsbLinkTimeoutException(super.message);
}
