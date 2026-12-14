// Ports the FTDI parts of cli/tests/test_transport.py: constants, status-byte
// stripping, the open sequence, the byte stream, USB read timing on a fake
// clock, and the full stack over a mock USB link. Device discovery, kernel
// driver and SET_CONFIGURATION tests are left out: UsbLink.open() owns those.

import 'dart:typed_data';

import 'package:efilibre/src/core/client.dart';
import 'package:efilibre/src/core/errors.dart';
import 'package:efilibre/src/core/ftdi_transport.dart';
import 'package:efilibre/src/core/protocol.dart';
import 'package:efilibre/src/core/session.dart';
import 'package:efilibre/src/core/usb_link.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_device.dart';
import 'support/mock_usb_link.dart';

const int slice = usbReadSliceMs; // 250 ms, as HAPI's read loop polls

class Rig {
  Rig({int writeChunkSize = usbChunkSize}) {
    link = MockUsbLink(clock: clock);
    transport = FtdiTransport(
      link,
      writeChunkSize: writeChunkSize,
      clock: clock.now,
      delay: (d) async => delays.add(d),
    );
  }

  final FakeClock clock = FakeClock();
  late final MockUsbLink link;
  late final FtdiTransport transport;
  final List<Duration> delays = [];
}

/// What the session does: keep reading until count bytes are in.
Future<Uint8List> collect(FtdiTransport transport, int count, int timeoutMs) async {
  final got = <int>[];
  while (got.length < count) {
    final chunk = await transport.read(count - got.length, timeoutMs);
    if (chunk.isEmpty) throw StateError('Expected $count bytes, got ${got.length}');
    got.addAll(chunk);
  }
  return Uint8List.fromList(got);
}

Uint8List filled(int length, String char) =>
    Uint8List(length)..fillRange(0, length, char.codeUnitAt(0));

void main() {
  group('Constants', () {
    test('values from public FTDI documentation', () {
      expect((defaultVid, defaultPid), (0x0403, 0xE4A3));
      expect(ftdiDeviceOutReqType, 0x40); // ftdi_sio.h: *_REQUEST_TYPE 0x40
      expect(ftdiSioResetRequest, 0x00); // ftdi_sio.h: FTDI_SIO_RESET 0
      expect(ftdiSioResetPurgeRx, 0x01); // ftdi_sio.h: FTDI_SIO_RESET_PURGE_RX 1
      expect(ftdiSioResetPurgeTx, 0x02); // ftdi_sio.h: FTDI_SIO_RESET_PURGE_TX 2
      expect(ftdiSioSetLatencyTimerRequest, 0x09); // ftdi_sio.h: FTDI_SIO_SET_LATENCY_TIMER 9
      expect(ftdiPortIndex, 0); // ftdi_sio.c: interface is 0 for FT232/FT245
    });

    test('spec transport settings', () {
      expect(usbChunkSize, 8192); // FT_SetUSBParameters IN 8192, OUT 8192
      expect(latencyTimerMs, 2); // FT_SetLatencyTimer 2
      expect(ftdiStatusBytes, 2); // two status bytes per packet
      expect(usbReadSliceMs, 250); // spec Timeouts: the Windows software polls in 250 ms steps
      expect(openSettleDelay, const Duration(milliseconds: 75));
    });
  });

  group('Strip status bytes', () {
    test('nothing read', () => expect(stripFtdiStatus(Uint8List(0), 64), isEmpty));

    test('status-only packet', () => expect(stripFtdiStatus(bytes([1, 0x60]), 64), isEmpty));

    test('one short packet', () {
      expect(stripFtdiStatus(bytes([1, 0x60, ...ascii('hello')]), 64), ascii('hello'));
    });

    test('several packets in one transfer', () {
      final transfer = concat([
        packet(filled(62, 'A')),
        packet(filled(62, 'B')),
        packet(ascii('end')),
      ]);
      expect(
        stripFtdiStatus(transfer, 64),
        concat([filled(62, 'A'), filled(62, 'B'), ascii('end')]),
      );
    });

    test('full packet then status-only packet', () {
      expect(
        stripFtdiStatus(
          concat([
            packet(filled(62, 'A')),
            bytes([1, 0x60]),
          ]),
          64,
        ),
        filled(62, 'A'),
      );
    });

    test('transfer of exactly one packet', () {
      expect(stripFtdiStatus(packet(filled(62, 'A')), 64), filled(62, 'A'));
    });

    test('transfer cut at a packet boundary', () {
      // Sliced reads hand over whole packets only, so each result starts on a boundary.
      final first = concat([packet(filled(62, 'A')), packet(filled(62, 'B'))]);
      final second = concat([packet(filled(62, 'C')), packet(ascii('end'))]);
      expect(
        concat([stripFtdiStatus(first, 64), stripFtdiStatus(second, 64)]),
        concat([filled(62, 'A'), filled(62, 'B'), filled(62, 'C'), ascii('end')]),
      );
    });

    test('other packet sizes', () {
      final big = concat([
        bytes([1, 0x60]),
        filled(510, 'x'),
      ]); // a 512-byte packet, as on FT2232H
      expect(stripFtdiStatus(big, 512), filled(510, 'x'));
    });

    test('unusable packet size', () {
      expect(() => stripFtdiStatus(bytes([1, 0x60]), 2), throwsA(isA<ArgumentError>()));
    });
  });

  group('Open sequence', () {
    test('settle, latency timer, then both purges', () async {
      final rig = Rig();
      await rig.transport.open();
      expect(rig.link.isOpen, isTrue);
      expect(rig.delays, [const Duration(milliseconds: 75)]);
      // (bRequest, wValue, wIndex); bmRequestType 0x40 is fixed by UsbLink.controlOut
      expect(rig.link.control, [
        (0x09, 2, 0), // set latency timer to 2 ms
        (0x00, 1, 0), // purge RX FIFO
        (0x00, 2, 0), // purge TX FIFO
      ]);
      await rig.transport.close();
      expect(rig.link.isOpen, isFalse);
      expect(rig.link.closes, 1);
      await rig.transport.close(); // closing twice is harmless
      expect(rig.link.closes, 1);
    });

    test('no control request ever resets the chip', () async {
      final rig = Rig();
      await rig.transport.open();
      await rig.transport.purge();
      for (final (request, value, _) in rig.link.control) {
        expect(request == ftdiSioResetRequest && value == 0, isFalse);
      }
    });

    test('describe passes the link details on', () async {
      final rig = Rig();
      await rig.transport.open();
      expect(await rig.transport.describe(), {
        'usbId': '0403:e4a3',
        'manufacturer': 'EFILive',
        'product': 'EFILive AutoCal V2',
        'serial': 'FTABC123',
      });
    });

    test('a link that fails to open is a transport error', () async {
      final rig = Rig();
      rig.link.openError = UsbLinkException('Access denied');
      await expectLater(
        rig.transport.open(),
        throwsA(
          isA<TransportException>().having(
            (e) => e.message,
            'message',
            contains('Could not open USB device'),
          ),
        ),
      );
      expect(rig.transport.isOpen, isFalse);
    });

    test('a failed control request closes the link again', () async {
      final rig = Rig();
      rig.link.controlError = UsbLinkException('stall');
      await expectLater(
        rig.transport.open(),
        throwsA(
          isA<TransportException>().having(
            (e) => e.message,
            'message',
            contains('FTDI control request 0x09'),
          ),
        ),
      );
      expect(rig.link.isOpen, isFalse);
      expect(rig.transport.isOpen, isFalse);
    });
  });

  group('Byte stream', () {
    test('a write is split into 8192-byte transfers', () async {
      final rig = Rig();
      await rig.transport.open();
      await rig.transport.write(Uint8List(20480), 1000);
      expect(rig.link.written.map((c) => c.length), [8192, 8192, 4096]);
    });

    test('write timeout', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.writeError = UsbLinkTimeoutException('timed out');
      await expectLater(
        rig.transport.write(bytes([1]), 1000),
        throwsA(isA<TransportTimeoutException>()),
      );
    });

    test('write failure', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.writeError = UsbLinkException('gone');
      await expectLater(
        rig.transport.write(bytes([1]), 1000),
        throwsA(
          isA<TransportException>()
              .having((e) => e, 'type', isNot(isA<TransportTimeoutException>()))
              .having((e) => e.message, 'message', contains('USB write failed')),
        ),
      );
    });

    test('a read spans packets and keeps the surplus', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.queue(concat([packet(filled(62, 'A')), packet(ascii('BCDE'))]));
      expect(await rig.transport.read(1, 1000), ascii('A'));
      expect(await rig.transport.read(61, 1000), filled(61, 'A'));
      expect(await rig.transport.read(4, 1000), ascii('BCDE'));
      expect(rig.link.readSizes, [8192]); // one USB read served all three calls
    });

    test('a read waits through a status-only packet', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link
        ..queue(bytes([1, 0x60]))
        ..queue(packet(ascii('later')));
      expect(await rig.transport.read(5, 1000), ascii('later'));
      expect(rig.link.readSizes.length, 2);
    });

    test('each read returns one transfer and the session loops', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link
        ..queue(packet(ascii('ab')))
        ..queue(packet(ascii('cd')));
      expect(await rig.transport.read(4, 1000), ascii('ab')); // a short packet ends the transfer
      expect(await rig.transport.read(4, 1000), ascii('cd'));
    });

    test('a read timeout returns nothing', () async {
      final rig = Rig();
      await rig.transport.open();
      expect(await rig.transport.read(1, 50), isEmpty);
      expect(rig.clock.nowMs, 50);
    });

    test('a read error is a transport error', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.readError = UsbLinkException('Input/output error');
      await expectLater(
        rig.transport.read(1, 1000),
        throwsA(
          isA<TransportException>().having(
            (e) => e.message,
            'message',
            contains('USB read failed'),
          ),
        ),
      );
    });

    test('a link that throws a timeout from bulkIn keeps waiting', () async {
      final rig = Rig();
      await rig.transport.open();
      var calls = 0;
      final link = _TimeoutThenDataLink(rig.link, () => calls++);
      final transport = FtdiTransport(link, clock: rig.clock.now, delay: (_) async {});
      await transport.open();
      rig.link.queue(packet(ascii('ok')));
      expect(await transport.read(2, 1000), ascii('ok'));
      expect(calls, 1);
    });

    test('read, write and purge need an open transport', () async {
      final rig = Rig();
      await expectLater(rig.transport.read(1, 10), throwsA(isA<TransportException>()));
      await expectLater(rig.transport.write(bytes([1]), 10), throwsA(isA<TransportException>()));
      await expectLater(rig.transport.purge(), throwsA(isA<TransportException>()));
    });

    test('purge sends both FIFO requests and drops buffered bytes', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.queue(packet(ascii('stale')));
      expect(await rig.transport.read(1, 1000), ascii('s'));
      rig.link.control.clear();
      await rig.transport.purge();
      expect(rig.link.control, [(0x00, 1, 0), (0x00, 2, 0)]);
      expect(await rig.transport.read(4, 100), isEmpty);
    });
  });

  group('Read timing', () {
    // USB timing: a bulk IN transfer ends only when its buffer is full, a short packet
    // arrives, or the timeout fires. A reply made of whole packets is handed over only
    // at the timeout. Time is a FakeClock.

    test('a reply of exactly 64 wire bytes is read after one slice', () async {
      // One whole packet: no short packet, so USB delivers it when the slice times out.
      final rig = Rig();
      await rig.transport.open();
      rig.link.queue(packet(filled(62, 'A')));
      expect(await rig.transport.read(62, 5000), filled(62, 'A'));
      expect(rig.clock.nowMs, slice); // one slice, not the whole 5 s timeout
      expect(rig.link.readTimeouts, [slice]);
    });

    test('a reply of exactly 128 wire bytes is read after one slice', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.queue(concat([packet(filled(62, 'A')), packet(filled(62, 'B'))]));
      expect(await rig.transport.read(124, 5000), concat([filled(62, 'A'), filled(62, 'B')]));
      expect(rig.clock.nowMs, slice);
    });

    test('whole packets then a short packet', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link
        ..queue(concat([packet(filled(62, 'A')), packet(filled(62, 'B'))]))
        ..queue(concat([packet(filled(62, 'C')), packet(ascii('end'))]));
      expect(
        await collect(rig.transport, 189, 5000),
        concat([filled(62, 'A'), filled(62, 'B'), filled(62, 'C'), ascii('end')]),
      );
      expect(rig.clock.nowMs, slice); // the second transfer ends on its short packet at once
    });

    test('a reply that starts after more than one slice', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.queue(packet(ascii('late')), delayMs: 700);
      expect(await rig.transport.read(4, 5000), ascii('late'));
      expect(rig.clock.nowMs, 700); // two empty 250 ms slices, then 200 ms
      expect(rig.link.readTimeouts, [slice, slice, slice]);
    });

    test('a silent device times out', () async {
      final rig = Rig();
      await rig.transport.open();
      expect(await rig.transport.read(1, 5000), isEmpty);
      expect(rig.clock.nowMs, 5000);
      expect(rig.link.readTimeouts.reduce((a, b) => a > b ? a : b), slice); // never one long read
    });

    test('a slice never exceeds the time left', () async {
      final rig = Rig();
      await rig.transport.open();
      expect(await rig.transport.read(1, 100), isEmpty);
      expect(rig.link.readTimeouts, [100]);
      expect(rig.clock.nowMs, 100);
    });

    test('a reply in many small pieces still completes', () async {
      final rig = Rig();
      await rig.transport.open();
      for (var index = 0; index < 20; index++) {
        rig.link.queue(packet([65 + index]), delayMs: 100);
      }
      expect(await collect(rig.transport, 20, 5000), [for (var i = 65; i < 85; i++) i]);
      expect(rig.clock.nowMs, 2000); // one piece every 100 ms
    });

    test('buffered bytes are delivered whatever the clock says', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.queue(packet(ascii('abcdef')));
      expect(await rig.transport.read(1, 5000), ascii('a'));
      rig.clock.advance(24 * 60 * 60 * 1000); // a day later, with no time left to wait
      expect(await rig.transport.read(5, 0), ascii('bcdef'));
    });

    test('a transport that dribbles returns what arrives within the timeout', () async {
      final rig = Rig();
      await rig.transport.open();
      rig.link.queue(packet(ascii('x')), delayMs: 4000);
      expect(await rig.transport.read(3, 5000), ascii('x'));
      expect(rig.clock.nowMs, 4000);
    });
  });

  group('Full stack over a mock USB link', () {
    // FrameSession -> FtdiTransport -> mock USB link -> fake device, with real packet framing.

    (FtdiTransport, AutoCalClient, MockUsbLink, FakeClock) stack(
      FakeAutoCalDevice fake, {
      int readBlockSize = defaultReadBlockSize,
    }) {
      final clock = FakeClock();
      final link = MockUsbLink(clock: clock);
      final transport = FtdiTransport(link, clock: clock.now, delay: (_) async {});
      final session = FrameSession(transport, clock: clock.now);
      return (transport, AutoCalClient(session, readBlockSize: readBlockSize), link, clock);
    }

    test('a download is byte-exact through FTDI packets', () async {
      final fake = FakeAutoCalDevice();
      fake.data
        ..addFolder(r'\EFILive\Scan')
        ..addFile(r'\EFILive\Scan', FakeEntry('LOG001.efi', data: bigData))
        ..addFile(r'\EFILive\Scan', FakeEntry('SMALL.efi', data: smallData));
      final (transport, client, link, _) = stack(fake, readBlockSize: 4096);
      linkToFake(link, fake);

      await transport.open();
      final info = await client.info();
      expect(info.firmwareVersion.toString(), '2.08.222');
      final result = await client.downloadFile(r'\EFILive\Scan\LOG001.efi');
      await transport.close();
      expect(result.data, bigData);
      expect(result.size.reported, bigSize);
      // Every byte the host wrote went out in whole USB transfers, in order.
      expect(concat(link.written), concat(fake.consumed));
    });

    test('a timeout purges the chip', () async {
      final fake = FakeAutoCalDevice();
      fake.mute.add(Command.getModel);
      final (transport, client, link, clock) = stack(fake);
      linkToFake(link, fake);
      await transport.open();
      link.control.clear();
      await expectLater(
        client.session.exchange(Command.getModel),
        throwsA(
          isA<TransportTimeoutException>().having(
            (e) => e.message,
            'message',
            contains('No reply bytes for 5000 ms'),
          ),
        ),
      );
      expect(link.control, [(0x00, 1, 0), (0x00, 2, 0)]);
      expect(clock.nowMs, 5000); // a silent device still times out, after exactly one timeout
    });

    for (final (padding, wireBytes) in [(43, 64), (105, 128)]) {
      test(
        'replies that fill whole USB packets ($wireBytes wire bytes) are read correctly',
        () async {
          // The GETMODEL reply is 12 + 4 + padding + 3 bytes: 62 or 124, so exactly 1 or 2
          // whole 64-byte packets. No short packet ends it, so USB hands it over at the slice
          // timeout.
          final fake = FakeAutoCalDevice(model: concat([ascii('ACV2'), filled(padding, ' ')]));
          final (transport, client, link, clock) = stack(fake);
          linkToFake(link, fake);
          await transport.open();
          final info = await client.info();
          expect(info.modelCode, 'ACV2');
          expect(info.firmwareVersion.major, 2);
          expect(clock.nowMs, slice); // delivered after one 250 ms slice, well inside the timeout
          expect(link.control.length, 3); // only the open sequence: never mistaken for a timeout
          expect(link.readTimeouts.reduce((a, b) => a > b ? a : b), slice);
        },
      );
    }

    test('replies that start late are read correctly', () async {
      // Every reply starts 700 ms after its request: later than one slice, inside the timeout.
      final fake = FakeAutoCalDevice();
      final (transport, client, link, clock) = stack(fake);
      linkToFake(link, fake, delayMs: 700);
      fake.data
        ..addFolder(r'\EFILive\Scan')
        ..addFile(r'\EFILive\Scan', FakeEntry('SMALL.efi', data: smallData));
      await transport.open();
      expect((await client.info()).modelCode, 'ACV2');
      final result = await client.downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(link.control.length, 3); // no purge after the open sequence
      // every reply arrived 700 ms after its request
      expect(clock.nowMs, fake.received.length * 700);
    });

    test('replies in many small pieces are read correctly', () async {
      final fake = FakeAutoCalDevice();
      final (transport, client, link, _) = stack(fake, readBlockSize: 1024);
      linkToFake(link, fake, delayMs: 100, pieces: null); // one packet per transfer, 100 ms apart
      fake.data
        ..addFolder(r'\EFILive\Scan')
        ..addFile(r'\EFILive\Scan', FakeEntry('LOG001.efi', data: bigData));
      await transport.open();
      final result = await client.downloadFile(r'\EFILive\Scan\LOG001.efi');
      expect(result.data, bigData);
      expect(link.control.length, 3);
    });

    test('a trickling device cannot hang the app', () async {
      // One packet every 4 s is inside the 5 s idle timeout, but the reply must still end.
      final fake = FakeAutoCalDevice(model: concat([ascii('ACV2'), filled(1000, ' ')]));
      final (transport, client, link, clock) = stack(fake);
      linkToFake(link, fake, delayMs: 4000, pieces: null);
      await transport.open();
      await expectLater(
        client.session.exchange(Command.getModel),
        throwsA(
          isA<TransportTimeoutException>().having(
            (e) => e.message,
            'message',
            contains('4 x 5000 ms'),
          ),
        ),
      );
      expect(clock.nowMs, 4 * 5000); // stopped at the overall limit, not after 17 x 4 s
    });
  });
}

/// Throws UsbLinkTimeoutException from the first bulkIn, then delegates.
class _TimeoutThenDataLink implements UsbLink {
  _TimeoutThenDataLink(this.inner, this.onTimeout);
  final MockUsbLink inner;
  final void Function() onTimeout;
  bool _thrown = false;

  @override
  Future<Uint8List> bulkIn(int length, int timeoutMs) async {
    if (!_thrown) {
      _thrown = true;
      onTimeout();
      inner.clock.advance(timeoutMs);
      throw UsbLinkTimeoutException('timeout');
    }
    return inner.bulkIn(length, timeoutMs);
  }

  @override
  Future<void> bulkOut(Uint8List data, int timeoutMs) => inner.bulkOut(data, timeoutMs);
  @override
  Future<void> close() => inner.close();
  @override
  Future<void> controlOut(int request, int value, int index) =>
      inner.controlOut(request, value, index);
  @override
  Map<String, String> describe() => inner.describe();
  @override
  int get maxPacketSize => inner.maxPacketSize;
  @override
  Future<void> open() => inner.open();
}
