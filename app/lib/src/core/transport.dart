// Ports the abstract Transport class of cli/src/efi/transport.py.
// The FTDI implementation is in ftdi_transport.dart.

import 'dart:typed_data';

/// A byte stream to the device.
///
/// [read] returns 1 to `count` bytes, or an empty list when `timeoutMs`
/// passed with no data. [write] sends every byte or throws.
abstract class Transport {
  /// Open and configure the transport.
  Future<void> open();

  /// Release the device.
  Future<void> close();

  /// Write all of [data], or throw a `TransportException`.
  Future<void> write(Uint8List data, int timeoutMs);

  /// Read up to [count] bytes, or an empty list on timeout.
  Future<Uint8List> read(int count, int timeoutMs);

  /// Discard pending data in both directions.
  Future<void> purge();

  /// Identification details for display.
  Future<Map<String, String>> describe();
}
