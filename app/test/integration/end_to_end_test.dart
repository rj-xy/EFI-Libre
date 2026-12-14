// End to end: AutoCalClient -> FrameSession -> FtdiTransport -> an FT245R-like
// UsbLink -> a fake AutoCal device. Ports the ideas of cli/tests/test_client.py
// and TestFullStackOverMockUsb in cli/tests/test_transport.py, with real FTDI
// packet framing and status-only packets when the chip is idle.

import 'package:efilibre/src/core/client.dart';
import 'package:efilibre/src/core/errors.dart';
import 'package:efilibre/src/core/frame_log.dart';
import 'package:efilibre/src/core/ftdi_transport.dart';
import 'package:efilibre/src/core/protocol.dart';
import 'package:efilibre/src/core/session.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/support/fake_device.dart';
import 'ft245r_link.dart';

class Stack {
  Stack(
    this.device, {
    int readBlockSize = defaultReadBlockSize,
    HeaderMode headerMode = HeaderMode.auto,
    StringMode stringMode = StringMode.auto,
    int replyDelayMs = 5,
    bool endWholePacketsWithStatus = true,
  }) {
    link = Ft245rLink(
      device,
      clock: clock,
      replyDelayMs: replyDelayMs,
      endWholePacketsWithStatus: endWholePacketsWithStatus,
    );
    transport = FtdiTransport(
      link,
      clock: clock.now,
      delay: (d) async => clock.advance(d.inMilliseconds),
    );
    session = FrameSession(
      transport,
      logger: logger,
      headerMode: headerMode,
      stringMode: stringMode,
      clock: clock.now,
    );
    client = AutoCalClient(session, readBlockSize: readBlockSize);
  }

  final FakeAutoCalDevice device;
  final FakeClock clock = FakeClock();
  final FrameLogger logger = FrameLogger();
  late final Ft245rLink link;
  late final FtdiTransport transport;
  late final FrameSession session;
  late final AutoCalClient client;

  Future<Stack> open() async {
    await transport.open();
    return this;
  }

  /// Wire lengths of every RX frame of [command] in the log.
  List<int> rxLengths(String command) => [
    for (final line in logger.lines)
      if (line.contains('  RX  $command '))
        int.parse(line.split('  RX  ')[1].substring(12).trim().split(' ').first),
  ];
}

const String log001 = r'\EFILive\Scan\LOG001.efi';

List<String> names(ListResult result) => [for (final e in result.entries) e.name];

void main() {
  group('Open', () {
    test('the open sequence sets the latency timer and purges, nothing else', () async {
      final stack = await Stack(makeDevice()).open();
      expect(stack.link.control, [(0x09, 2, 0), (0x00, 1, 0), (0x00, 2, 0)]);
      expect(stack.link.latencyMs, 2);
      expect(stack.clock.nowMs, 75); // the settle delay
      expect(await stack.transport.describe(), containsPair('serial', 'FAKE0001'));
    });
  });

  group('Info', () {
    test('model and firmware version with the long header', () async {
      final stack = await Stack(makeDevice()).open();
      final info = await stack.client.info();
      expect(info.modelCode, 'ACV2');
      expect(info.modelName, 'EFILive AutoCal V2');
      expect(info.firmwareVersion.toString(), '2.08.222');
      expect(info.longHeader, isTrue);
      expect(info.pingState, 0x01);
      expect(stack.device.commandsReceived(), [
        Command.pingSelf,
        Command.getModel,
        Command.getAppVer,
      ]);
      expect(stack.link.statusOnlyTransfers, greaterThan(0)); // the chip idled between replies
      expect(stack.link.rxPurges, 1); // only the open sequence
    });

    for (final (padding, wireBytes) in [(43, 64), (105, 128)]) {
      for (final endWithStatus in [true, false]) {
        test('a GETMODEL reply of exactly $wireBytes wire bytes '
            '(${endWithStatus ? 'status packet' : 'bulk IN timeout'} ends it)', () async {
          final device = makeDevice(model: ascii('ACV2${' ' * padding}'));
          final stack = await Stack(device, endWholePacketsWithStatus: endWithStatus).open();
          final info = await stack.client.info();
          expect(info.modelCode, 'ACV2');
          expect(stack.rxLengths('GETMODEL'), [12 + 4 + padding + 3]);
          expect((12 + 4 + padding + 3) % 62, 0); // whole packets on the wire
          expect(stack.link.rxPurges, 1);
        });
      }
    }
  });

  group('List folder', () {
    test('every entry of a DATA folder', () async {
      final stack = await Stack(makeDevice()).open();
      final result = await stack.client.listDir(r'\EFILive\Scan');
      expect(names(result), [
        '.', '..', 'Archive', 'Empty', 'HIDDEN.dat', 'SYS.dat', 'LOG001.efi', 'SMALL.efi', //
        'EMPTY.efi',
      ]);
      expect(result.endedNormally, isTrue);
      final log = result.entries.firstWhere((e) => e.name == 'LOG001.efi');
      expect(
        (log.size, log.col1, log.col2, log.col3),
        (bigSize, '1G1YY22G965100001', 'LS3', 'E38'),
      );
      expect(stack.rxLengths('FINDNEXT').first, 12 + 124 + 3);
    });

    test('the Config folder on volume 1', () async {
      final stack = await Stack(makeDevice()).open();
      expect(names(await stack.client.listDir('/EFILive/Config')), ['Options.txt']);
      expect(stack.device.payloadsOf(Command.volume), ['\x01']);
    });

    test('a missing folder is a device error', () async {
      final stack = await Stack(makeDevice()).open();
      await expectLater(
        stack.client.listDir(r'\EFILive\Scan\Nope'),
        throwsA(isA<DeviceReplyException>().having((e) => e.errorCode, 'code', errInvalidFolder)),
      );
    });
  });

  group('Download', () {
    test('a multi-block file is byte-exact', () async {
      final stack = await Stack(makeDevice()).open();
      final progress = <int>[];
      final result = await stack.client.downloadFile(
        log001,
        onProgress: (received, _) => progress.add(received),
      );
      expect(result.data, bigData);
      expect(result.blocksRead, 3);
      expect(result.size.reported, bigSize);
      expect(result.eofErrorCode, isNull); // ended on a zero-length READ reply
      expect(result.closeOk, isTrue);
      expect(progress, [16384, 32768, bigSize]);
      expect(stack.rxLengths('READ'), [16399, 16399, 321 + 15, 15]);
      expect(stack.link.rxPurges, 1);
    });

    for (final endWithStatus in [true, false]) {
      test('READ replies of exactly 17 whole packets '
          '(${endWithStatus ? 'status packet' : 'bulk IN timeout'} ends them)', () async {
        // 12 + 1039 + 3 = 1054 = 17 x 62 data bytes = 17 x 64 bytes on the wire.
        const blockSize = 1039;
        final data = payloadData(blockSize * 3 + 500);
        final device = makeDevice()
          ..data.addFile(r'\EFILive\Scan', FakeEntry('EXACT.efi', data: data));
        final stack = await Stack(
          device,
          readBlockSize: blockSize,
          endWholePacketsWithStatus: endWithStatus,
        ).open();
        final result = await stack.client.downloadFile(r'\EFILive\Scan\EXACT.efi');
        expect(result.data, data);
        expect(result.blocksRead, 4);
        expect(stack.rxLengths('READ'), [1054, 1054, 1054, 515, 15]);
        expect(1054 % 62, 0);
        expect(stack.link.rxPurges, 1); // never mistaken for a timeout
        final wholePacketTransfers = stack.link.transfers
            .where((t) => t.length == 17 * 64 || t.length == 17 * 64 + 2)
            .length;
        expect(wholePacketTransfers, greaterThanOrEqualTo(3));
      });
    }

    test('end of file on error 0x0189', () async {
      final stack = await Stack(makeDevice(eofMode: 'error')).open();
      final result = await stack.client.downloadFile(log001);
      expect(result.data, bigData);
      expect(result.eofErrorCode, errEndOfFile);
      expect(result.blocksRead, 3);
      expect(stack.logger.text, contains('the copy is complete'));
      expect(stack.device.commandsReceived().last, Command.close);
    });

    test('a READ error other than end of file is an incomplete download', () async {
      final stack = await Stack(makeDevice(readErrorAfter: 16384, readErrorCode: 0x0193)).open();
      await expectLater(
        stack.client.downloadFile(log001),
        throwsA(
          isA<DownloadIncompleteException>()
              .having((e) => e.errorCode, 'errorCode', 0x0193)
              .having((e) => e.blocksRead, 'blocksRead', 1)
              .having((e) => e.partialData, 'partialData', bigData.sublist(0, 16384)),
        ),
      );
      expect(stack.device.commandsReceived().last, Command.close);
      expect(stack.device.openData, isNull); // the final CLOSE closed the file
    });

    test('a device that stops answering READ is an incomplete download', () async {
      final device = makeDevice();
      var reads = 0;
      // The first READ is answered, then READ goes silent.
      device.onRequest = (request) {
        if (request.command == Command.read && ++reads == 1) device.mute.add(Command.read);
      };
      final stack = await Stack(device).open();
      final before = stack.clock.nowMs;
      await expectLater(
        stack.client.downloadFile(log001),
        throwsA(
          isA<DownloadIncompleteException>()
              .having((e) => e.errorCode, 'errorCode', isNull)
              .having((e) => e.cause, 'cause', isA<TransportTimeoutException>())
              .having((e) => e.partialData, 'partialData', bigData.sublist(0, 16384)),
        ),
      );
      expect(stack.link.rxPurges, 2); // open, then recovery after the timeout
      expect(stack.clock.nowMs - before, greaterThanOrEqualTo(5000));
      expect(stack.device.commandsReceived().last, Command.close);
    });

    test('garbage and a stale frame before replies are skipped through FTDI packets', () async {
      final device = makeDevice()
        ..garbageBeforeEveryReply = bytes([0xFF, 0x01, 0x7F])
        ..staleBeforeNextReply = Command.getAppVer;
      final stack = await Stack(device).open();
      final result = await stack.client.downloadFile(log001);
      expect(result.data, bigData);
      expect(stack.logger.text, contains('Resynchronised'));
      expect(stack.logger.text, contains('Discarded stale or unsolicited reply GETAPPVER'));
    });
  });

  group('Header fallback', () {
    for (final mismatch in ['silence', 'error']) {
      test('old firmware with the short header ($mismatch to a long one)', () async {
        final stack = await Stack(makeDevice(longHeader: false, mismatch: mismatch)).open();
        final info = await stack.client.info();
        expect(info.longHeader, isFalse);
        expect(info.firmwareVersion.toString(), '2.08.222');
        expect(stack.session.longHeader, isFalse);
        final result = await stack.client.downloadFile(log001);
        expect(result.data, bigData);
        expect(stack.logger.text, contains('retrying with the short header'));
        // Every frame after the first PING_SELF went out with the 8-byte header.
        for (final frame in stack.device.frames) {
          expect(frame.length, shortHeaderLen + (frame[6] | (frame[7] << 8)) + 2);
        }
        // The long PING_SELF got silence or a short-header reply it cannot parse: purge, then retry.
        expect(stack.link.rxPurges, 2);
      });
    }
  });

  group('String terminator', () {
    test('NUL retry on a device that wants a trailing 00, then kept', () async {
      final stack = await Stack(makeDevice(requireNul: true)).open();
      final listing = await stack.client.listDir(r'\EFILive\Tune');
      expect(names(listing), ['stock.ctz']);
      expect(stack.session.nulTerminated, isTrue);
      final result = await stack.client.downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(stack.device.payloadsOf(Command.findFirst), [
        r'\EFILive\Tune/*.*',
        '\\EFILive\\Tune/*.*\x00',
      ]);
      // Settled on the 00 form: OPEN and SIZE need no retry.
      expect(stack.device.payloadsOf(Command.open), ['\\EFILive\\Scan\\SMALL.efi:r\x00']);
      expect(stack.device.payloadsOf(Command.size), ['\\EFILive\\Scan\\SMALL.efi\x00']);
      expect(stack.logger.text, contains('retrying once with a trailing 00'));
    });
  });

  group('Read-only', () {
    test('only allow-listed commands and two kinds of control request', () async {
      final stack = await Stack(makeDevice()).open();
      await stack.client.info();
      await stack.client.listDir(r'\EFILive\Scan');
      await stack.client.downloadFile(r'\EFILive\Scan\SMALL.efi');
      await stack.client.listDir(r'\EFILive\Config');
      expect(allowedCommands.containsAll(stack.device.commandsReceived()), isTrue);
      for (final (request, value, index) in stack.link.control) {
        expect(index, 0);
        expect([(0x09, 2), (0x00, 1), (0x00, 2)], contains((request, value)));
      }
      for (final (command, payload) in stack.device.receivedText()) {
        if (command == Command.open) expect(payload.replaceAll('\x00', ''), endsWith(':r'));
      }
    });
  });
}
