// A fake UsbLink that behaves like an FTDI FT245R in front of a fake AutoCal
// (ideas from cli/tests/usb_mock.py and the _link() helper in
// cli/tests/test_transport.py).
//
// - Every 64-byte bulk IN packet starts with 2 status bytes (01 60), then up
//   to 62 data bytes.
// - With nothing to send, the chip answers each bulk IN with a status-only
//   packet when its latency timer expires (16 ms until the host sets it).
// - A transfer ends on a short packet, or when the host's buffer is full.
// - After a run of whole packets that empties the FIFO, the next packet is a
//   status-only one when the latency timer fires, which ends the transfer
//   ([endWholePacketsWithStatus] true, the real chip). With it false, the
//   transfer instead stays pending until the bulk IN timeout, as the CLI's
//   mock models it.
//
// Time is a FakeClock that only this link advances.

import 'dart:typed_data';

import 'package:efilibre/src/core/usb_link.dart';

import '../core/support/fake_device.dart';

class _Segment {
  _Segment(this.availableAt, this.bytes);
  final int availableAt;
  final List<int> bytes;
}

class Ft245rLink implements UsbLink {
  Ft245rLink(
    this.device, {
    required this.clock,
    this.replyDelayMs = 5,
    this.endWholePacketsWithStatus = true,
  });

  static const int packetSize = 64;
  static const List<int> status = [0x01, 0x60];

  final FakeAutoCalDevice device;
  final FakeClock clock;

  /// How long the device takes before its reply reaches the chip's FIFO.
  int replyDelayMs;
  final bool endWholePacketsWithStatus;

  int latencyMs = 16; // the chip's default until SET_LATENCY_TIMER
  bool isOpen = false;
  final List<_Segment> _fifo = [];
  final List<(int, int, int)> control = []; // (bRequest, wValue, wIndex)
  final List<Uint8List> written = [];
  final List<Uint8List> transfers = []; // every bulk IN result, raw
  int statusOnlyTransfers = 0;
  int rxPurges = 0;

  @override
  Future<void> open() async {
    isOpen = true;
    device.isOpen = true;
  }

  @override
  Future<void> close() async => isOpen = false;

  @override
  int get maxPacketSize => packetSize;

  @override
  Map<String, String> describe() => {
    'usbId': '0403:e4a3',
    'product': 'EFILive AutoCal V2',
    'serial': 'FAKE0001',
  };

  @override
  Future<void> controlOut(int request, int value, int index) async {
    if (!isOpen) throw UsbLinkException('not open');
    control.add((request, value, index));
    if (request == 0x09) latencyMs = value;
    if (request == 0x00 && value == 0x01) {
      rxPurges += 1;
      _fifo.clear();
    }
  }

  @override
  Future<void> bulkOut(Uint8List data, int timeoutMs) async {
    if (!isOpen) throw UsbLinkException('not open');
    written.add(Uint8List.fromList(data));
    device.deviceWrite(data);
    final reply = device.takeToHost();
    if (reply.isNotEmpty) _fifo.add(_Segment(clock.now() + replyDelayMs, reply));
  }

  int _available() {
    var n = 0;
    for (final segment in _fifo) {
      if (segment.availableAt > clock.now()) break;
      n += segment.bytes.length;
    }
    return n;
  }

  List<int> _take(int count) {
    final out = <int>[];
    while (out.length < count && _fifo.isNotEmpty && _fifo.first.availableAt <= clock.now()) {
      final segment = _fifo.first;
      final n = count - out.length < segment.bytes.length
          ? count - out.length
          : segment.bytes.length;
      out.addAll(segment.bytes.sublist(0, n));
      if (n == segment.bytes.length) {
        _fifo.removeAt(0);
      } else {
        _fifo[0] = _Segment(segment.availableAt, segment.bytes.sublist(n));
      }
    }
    return out;
  }

  Uint8List _done(List<int> raw) {
    final out = Uint8List.fromList(raw);
    transfers.add(out);
    return out;
  }

  @override
  Future<Uint8List> bulkIn(int length, int timeoutMs) async {
    if (!isOpen) throw UsbLinkException('not open');
    final start = clock.now();
    final maxPackets = length ~/ packetSize < 1 ? 1 : length ~/ packetSize;

    if (_available() == 0) {
      // Idle: the latency timer sends a status-only packet, unless data arrives first.
      final wait = latencyMs < timeoutMs ? latencyMs : timeoutMs;
      final next = _fifo.isEmpty ? null : _fifo.first.availableAt;
      if (next != null && next - start < wait) {
        clock.advance(next - start);
      } else {
        clock.advance(wait);
        if (wait < latencyMs) return _done(const []); // the host's timeout came first
        statusOnlyTransfers += 1;
        return _done(status);
      }
    }

    final raw = <int>[];
    var packets = 0;
    while (packets < maxPackets) {
      final available = _available();
      if (available == 0) break;
      final data = _take(available < 62 ? available : 62);
      raw
        ..addAll(status)
        ..addAll(data);
      packets += 1;
      if (data.length < 62) return _done(raw); // a short packet ends the transfer
    }
    if (packets == maxPackets) return _done(raw); // the host's buffer is full

    // The FIFO ran dry right after a whole packet.
    if (endWholePacketsWithStatus) {
      clock.advance(latencyMs);
      return _done([...raw, ...status]);
    }
    clock.advance(start + timeoutMs - clock.now());
    return _done(raw);
  }
}
