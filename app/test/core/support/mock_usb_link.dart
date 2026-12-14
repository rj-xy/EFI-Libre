// Ports cli/tests/usb_mock.py: a UsbLink stand-in so FtdiTransport runs in
// tests without hardware.
//
// bulkIn() returns one queued "transfer" per call, the way a bulk transfer
// returns a run of USB packets:
// - a transfer that ends with a short packet completes as soon as its bytes arrive;
// - a transfer made of whole packets only (no short packet) stays pending until
//   the read's timeout fires, and the received bytes are then handed over.
// Time is a FakeClock that only moves when the mock advances it.

import 'dart:typed_data';

import 'package:efilibre/src/core/usb_link.dart';

import 'fake_device.dart';

/// One USB packet as the FTDI chip sends it: 2 status bytes, then up to 62 data bytes.
Uint8List packet(List<int> data) {
  assert(data.length <= 62);
  return Uint8List.fromList([0x01, 0x60, ...data]);
}

/// Split data into 62-byte chunks, each wrapped as its own packet.
List<Uint8List> packets(List<int> data) => [
  for (var i = 0; i < data.length; i += 62)
    packet(data.sublist(i, i + 62 < data.length ? i + 62 : data.length)),
];

Uint8List concat(Iterable<List<int>> parts) =>
    Uint8List.fromList([for (final part in parts) ...part]);

class MockUsbLink implements UsbLink {
  MockUsbLink({required this.clock, this.packetSize = 64});

  final FakeClock clock;
  final int packetSize;

  final List<Uint8List> transfers = []; // queued results of bulkIn(), one per USB transfer
  final List<int> delaysMs = []; // ms until the first byte of each transfer
  final List<Uint8List> written = [];
  final List<int> readSizes = [];
  final List<int> readTimeouts = [];
  final List<(int, int, int)> control = []; // (bRequest, wValue, wIndex)
  void Function(Uint8List data)? onWrite; // tests wire a fake device here

  bool isOpen = false;
  int opens = 0;
  int closes = 0;
  UsbLinkException? openError;
  UsbLinkException? writeError;
  UsbLinkException? readError;
  UsbLinkException? controlError;

  /// Queue one transfer. [delayMs] is how long until its first byte is on the wire.
  void queue(List<int> data, {int delayMs = 0}) {
    transfers.add(Uint8List.fromList(data));
    delaysMs.add(delayMs);
  }

  @override
  Future<void> open() async {
    opens += 1;
    final error = openError;
    if (error != null) throw error;
    isOpen = true;
  }

  @override
  Future<void> close() async {
    closes += 1;
    isOpen = false;
  }

  @override
  int get maxPacketSize => packetSize;

  @override
  Future<void> controlOut(int request, int value, int index) async {
    final error = controlError;
    if (error != null) throw error;
    control.add((request, value, index));
  }

  @override
  Future<void> bulkOut(Uint8List data, int timeoutMs) async {
    final error = writeError;
    if (error != null) throw error;
    written.add(Uint8List.fromList(data));
    onWrite?.call(Uint8List.fromList(data));
  }

  @override
  Future<Uint8List> bulkIn(int length, int timeoutMs) async {
    readSizes.add(length);
    readTimeouts.add(timeoutMs);
    final error = readError;
    if (error != null) throw error;
    final delay = transfers.isNotEmpty ? delaysMs[0] : 0;

    if (transfers.isEmpty || delay >= timeoutMs) {
      // Nothing arrives within this slice of the timeout.
      if (transfers.isNotEmpty) delaysMs[0] -= timeoutMs;
      clock.advance(timeoutMs);
      return Uint8List(0);
    }
    clock.advance(delay);
    delaysMs.removeAt(0);
    final data = transfers.removeAt(0);
    if (data.length % packetSize == 0) {
      clock.advance(timeoutMs - delay); // whole packets only: no short packet to end it
    }
    return data;
  }

  @override
  Map<String, String> describe() => {
    'usbId': '0403:e4a3',
    'manufacturer': 'EFILive',
    'product': 'EFILive AutoCal V2',
    'serial': 'FTABC123',
  };
}

/// Wire the mock USB endpoints to a fake device, as the FTDI chip would.
///
/// Each reply is queued as [pieces] separate USB transfers (one packet per
/// transfer when [pieces] is null), each starting [delayMs] after the previous one.
void linkToFake(MockUsbLink mock, FakeAutoCalDevice fake, {int delayMs = 0, int? pieces = 1}) {
  fake.isOpen = true;
  mock.onWrite = (data) {
    fake.deviceWrite(data);
    final toHost = fake.takeToHost();
    final usbPackets = packets(toHost);
    final perPiece = pieces == null ? 1 : (usbPackets.length / pieces).ceil().clamp(1, 1 << 30);
    for (var start = 0; start < usbPackets.length; start += perPiece) {
      final end = start + perPiece < usbPackets.length ? start + perPiece : usbPackets.length;
      mock.queue(concat(usbPackets.sublist(start, end)), delayMs: delayMs);
    }
  };
}
