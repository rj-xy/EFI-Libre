// Ports cli/tests/test_session.py: reply reading with resynchronisation,
// purge, and the header and string fallbacks.

import 'dart:typed_data';

import 'package:efilibre/src/core/errors.dart';
import 'package:efilibre/src/core/frame_log.dart';
import 'package:efilibre/src/core/protocol.dart';
import 'package:efilibre/src/core/session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_device.dart';

const String scanPattern = r'\EFILive\Scan/*.*';
const String scanPatternNul = '$scanPattern\x00';

Matcher throwsType<T>() => throwsA(isA<T>());

Matcher throwsWithMessage<T extends AutoCalException>(Pattern pattern) =>
    throwsA(isA<T>().having((e) => e.toString(), 'message', contains(pattern)));

void main() {
  group('Exchange', () {
    test('ping and model', () async {
      final (session, _) = makeSession();
      final ping = await session.ping();
      expect(ping.stateByte, 0x01);
      expect(ping.longHeader, isTrue);
      final reply = await session.exchange(Command.getModel);
      expect(reply.command, Command.getModel);
      expect(reply.payload, ascii('ACV2'));
    });

    test('every frame sent is well formed and allowed', () async {
      final (session, device) = makeSession();
      for (final command in [Command.pingSelf, Command.getModel, Command.getAppVer]) {
        await session.exchange(command);
      }
      await session.exchange(Command.volume, payload: bytes([2]));
      expect(device.commandsReceived(), [
        Command.pingSelf,
        Command.getModel,
        Command.getAppVer,
        Command.volume,
      ]);
      expect(allowedCommands.containsAll(device.commandsReceived()), isTrue);
      for (final frame in device.frames) {
        expect(frame.sublist(0, 2), [0x01, 0x54]);
        final crc = crc16Arc(frame.sublist(0, frame.length - 2));
        expect(frame.sublist(frame.length - 2), [crc & 0xFF, crc >> 8]);
        expect(frame.length, longHeaderLen + (frame[10] | (frame[11] << 8)) + 2);
      }
    });

    test('a disallowed command never reaches the transport', () async {
      final (session, device) = makeSession();
      for (final code in [0x8509, 0x8510, 0x8001, 0x8604, 0x8800, 0xFF00]) {
        await expectLater(session.exchange(code), throwsType<DisallowedCommandException>());
      }
      await expectLater(
        session.exchange(Command.open, payload: ascii(r'\EFILive\Scan\LOG001.efi:w+')),
        throwsType<DisallowedCommandException>(),
      );
      expect(device.received, isEmpty);
      expect(device.consumed, isEmpty);
      expect(session.inFlight, isFalse);
    });

    test('one request in flight', () async {
      final (session, device) = makeSession();
      await session.exchange(Command.pingSelf);
      final first = session.exchange(Command.getModel); // not awaited: still in flight
      expect(session.inFlight, isTrue);
      await expectLater(
        session.exchange(Command.getAppVer),
        throwsWithMessage<ProtocolException>('One request at a time'),
      );
      expect((await first).payload, ascii('ACV2'));
      expect(device.commandsReceived(), [Command.pingSelf, Command.getModel]);
      expect(session.inFlight, isFalse);
    });

    test('an error reply becomes an exception', () async {
      final (session, device) = makeSession();
      device.errorOverride[Command.findNext] = errNotFound;
      await expectLater(
        session.exchange(Command.findNext),
        throwsA(
          isA<DeviceReplyException>()
              .having((e) => e.errorCode, 'errorCode', errNotFound)
              .having((e) => e.failedCommand, 'failedCommand', Command.findNext)
              .having((e) => e.requestCommand, 'requestCommand', Command.findNext),
        ),
      );
      expect(device.purges, 0); // an error reply is a complete frame: nothing to purge
    });

    test('an error reply naming another command is still reported', () async {
      final (session, device) = makeSession();
      device.staleBeforeNextReply = Command.getAppVer;
      device.errorOverride[Command.getModel] = errEndOfFile;
      await expectLater(
        session.exchange(Command.getModel),
        throwsA(isA<DeviceReplyException>().having((e) => e.errorCode, 'code', errEndOfFile)),
      );
    });

    test('frames are logged', () async {
      final lines = <String>[];
      final logger = FrameLogger(onLine: lines.add);
      final (session, _) = makeSession(logger: logger);
      await session.exchange(Command.getModel);
      final text = logger.text;
      expect(text, contains('TX  GETMODEL'));
      expect(
        text,
        contains('01 54 01 82 07 00 00 00 00 00 00 00 81 77'),
      ); // the spec's worked example
      expect(text, contains('RX  GETMODEL'));
      expect(text, contains('41 43 56 32')); // "ACV2"
      expect(lines, logger.lines);
    });

    test('a session without a logger logs nothing', () async {
      final (session, _) = makeSession();
      await session.exchange(Command.getModel);
      expect(session.logger.lines, isEmpty);
    });
  });

  group('Resynchronisation', () {
    test('garbage before the reply is skipped', () async {
      final logger = FrameLogger();
      final (session, device) = makeSession(logger: logger);
      device.garbageBeforeNextReply = bytes([0x00, 0xFF, 0xAA, 0x55, 0x52]);
      expect((await session.exchange(Command.getModel)).payload, ascii('ACV2'));
      expect(device.purges, 0);
      expect(logger.text, contains('discarded 5 byte(s)'));
    });

    test('a lone 01 in the garbage is not a frame start', () async {
      final (session, device) = makeSession();
      // "01 55" is not a start; the third byte (01) is followed by the reply's own "01 52".
      device.garbageBeforeNextReply = bytes([0x01, 0x55, 0x01]);
      expect((await session.exchange(Command.getModel)).payload, ascii('ACV2'));
    });

    test('more than 50 garbage bytes gives up and purges', () async {
      final (session, device) = makeSession();
      device.garbageBeforeNextReply = Uint8List(51)..fillRange(0, 51, 0x77);
      await expectLater(
        session.exchange(Command.getModel),
        throwsWithMessage<ProtocolException>('discarded without finding a reply'),
      );
      expect(device.purges, 1);
    });

    test('exactly 50 garbage bytes are tolerated', () async {
      final (session, device) = makeSession();
      device.garbageBeforeNextReply = Uint8List(50)..fillRange(0, 50, 0x77);
      expect((await session.exchange(Command.getModel)).payload, ascii('ACV2'));
    });

    test('an unsolicited frame is read and discarded', () async {
      final (session, device) = makeSession();
      device.staleBeforeNextReply = Command.getAppVer; // a stale reply to another command
      expect((await session.exchange(Command.getModel)).payload, ascii('ACV2'));
      expect(device.purges, 0);
    });

    test('a corrupted CRC throws and purges', () async {
      final (session, device) = makeSession();
      device.corruptCrcOfNextReply = true;
      await expectLater(session.exchange(Command.getModel), throwsType<CrcException>());
      expect(device.purges, 1);
      // the next request is fine
      expect((await session.exchange(Command.getModel)).payload, ascii('ACV2'));
    });

    test('a timeout purges both FIFOs', () async {
      final (session, device) = makeSession();
      device.mute.add(Command.pingSelf);
      await expectLater(
        session.exchange(Command.pingSelf),
        throwsType<TransportTimeoutException>(),
      );
      expect(device.purges, 1);
      device.mute.clear();
      expect((await session.exchange(Command.getModel)).payload, ascii('ACV2'));
    });

    test('a reply arriving one byte at a time', () async {
      final (session, _) = makeSession(device: makeDevice(dribble: 1));
      expect((await session.exchange(Command.getModel)).payload, ascii('ACV2'));
    });

    test('a reply arriving in random pieces', () async {
      final (session, _) = makeSession(device: makeDevice(dribble: 7));
      for (final command in [Command.pingSelf, Command.getModel, Command.getAppVer]) {
        expect((await session.exchange(command)).command, command);
      }
    });
  });

  group('Header fallback', () {
    test('falls back to the short header when the long one gets silence', () async {
      final (session, device) = makeSession(
        device: makeDevice(longHeader: false, mismatch: 'silence'),
      );
      final ping = await session.ping();
      expect(ping.longHeader, isFalse);
      expect(ping.stateByte, 0x01);
      expect(session.longHeader, isFalse);
      await session.exchange(Command.getModel);
      // Two PING_SELF frames were written (long, then short); only the short one was valid.
      expect(device.commandsReceived(), [Command.pingSelf, Command.getModel]);
      expect(device.frames[0].length, shortHeaderLen + 2);
      expect(device.purges, 1);
    });

    test('falls back when the long header gets a link error reply', () async {
      final (session, device) = makeSession(
        device: makeDevice(longHeader: false, mismatch: 'error'),
      );
      expect((await session.ping()).longHeader, isFalse);
      expect(device.commandsReceived()[0], Command.pingSelf);
    });

    test('a forced long header does not fall back', () async {
      final (session, device) = makeSession(
        device: makeDevice(longHeader: false, mismatch: 'silence'),
        headerMode: HeaderMode.long,
      );
      await expectLater(session.ping(), throwsType<TransportTimeoutException>());
      expect(session.longHeader, isTrue);
      expect(device.commandsReceived(), isEmpty); // the long frame was never valid for the device
    });

    test('a forced short header is used from the start', () async {
      final (session, device) = makeSession(
        device: makeDevice(longHeader: false),
        headerMode: HeaderMode.short,
      );
      expect((await session.ping()).longHeader, isFalse);
      expect(device.frames[0].length, shortHeaderLen + 2);
    });

    test('short header error reply', () async {
      final (session, _) = makeSession(
        device: makeDevice(longHeader: false, requireNul: true),
        headerMode: HeaderMode.short,
      );
      await expectLater(
        session.pathCommand(Command.findFirst, scanPattern, volumeData, allowNulRetry: false),
        throwsA(
          isA<DeviceReplyException>()
              .having((e) => e.errorCode, 'errorCode', errInvalidName)
              .having((e) => e.failedCommand, 'failedCommand', isNull),
        ),
      );
    });

    test('no fallback when the device answers with a real error', () async {
      final (session, device) = makeSession();
      device.errorOverride[Command.pingSelf] = 0x010C; // device busy
      await expectLater(
        session.ping(),
        throwsA(isA<DeviceReplyException>().having((e) => e.errorCode, 'code', 0x010C)),
      );
      expect(session.longHeader, isTrue);
      expect(device.commandsReceived(), [Command.pingSelf]);
    });

    test('neither header answered', () async {
      final (session, device) = makeSession();
      device.mute.add(Command.pingSelf);
      await expectLater(
        session.ping(),
        throwsA(
          isA<DeviceUnresponsiveException>().having(
            (e) => e.message,
            'message',
            matches(RegExp('long header .* short header')),
          ),
        ),
      );
      expect(session.longHeader, isTrue); // left as configured
      expect(device.consumed.length, 2); // long PING_SELF, then short PING_SELF
      expect(device.purges, 2);
    });
  });

  group('String terminator', () {
    test('auto tries without 00, then retries with it and keeps it', () async {
      final (session, device) = makeSession(device: makeDevice(requireNul: true));
      expect(session.nulTerminated, isFalse);
      final reply = await session.pathCommand(
        Command.findFirst,
        scanPattern,
        volumeData,
        allowNulRetry: true,
      );
      expect(reply.payload.length, 124);
      expect(session.nulTerminated, isTrue);
      expect(device.receivedText(), [
        (Command.volume, '\x02'),
        (Command.findFirst, scanPattern),
        (Command.volume, '\x02'), // VOLUME again before the retried path command
        (Command.findFirst, scanPatternNul),
      ]);
    });

    test('a device that takes both forms needs no retry', () async {
      final (session, device) = makeSession();
      await session.pathCommand(Command.findFirst, scanPattern, volumeData, allowNulRetry: true);
      expect(session.nulTerminated, isFalse);
      expect(device.receivedText(), [(Command.volume, '\x02'), (Command.findFirst, scanPattern)]);
    });

    test('forced nul mode sends 00 first', () async {
      final (session, device) = makeSession(stringMode: StringMode.nul);
      await session.pathCommand(Command.findFirst, scanPattern, volumeData, allowNulRetry: false);
      expect(device.receivedText().last, (Command.findFirst, scanPatternNul));
    });

    test('forced none mode does not retry', () async {
      final (session, device) = makeSession(
        device: makeDevice(requireNul: true),
        stringMode: StringMode.none,
      );
      await expectLater(
        session.pathCommand(Command.findFirst, scanPattern, volumeData, allowNulRetry: true),
        throwsA(isA<DeviceReplyException>().having((e) => e.errorCode, 'code', errInvalidName)),
      );
      expect(device.commandsReceived().where((c) => c == Command.findFirst).length, 1);
    });

    test('a missing folder fails both forms', () async {
      final (session, device) = makeSession();
      await expectLater(
        session.pathCommand(
          Command.findFirst,
          r'\EFILive\Nope/*.*',
          volumeData,
          allowNulRetry: true,
        ),
        throwsA(isA<DeviceReplyException>().having((e) => e.errorCode, 'code', 0x0183)),
      );
      expect(device.payloadsOf(Command.findFirst), [
        r'\EFILive\Nope/*.*',
        '\\EFILive\\Nope/*.*\x00',
      ]);
    });

    test('SIZE uses the form the session settled on', () async {
      final (session, device) = makeSession(device: makeDevice(requireNul: true));
      await session.pathCommand(Command.findFirst, scanPattern, volumeData, allowNulRetry: true);
      final reply = await session.pathCommand(
        Command.size,
        r'\EFILive\Scan\SMALL.efi',
        volumeData,
        allowNulRetry: false,
      );
      expect(parseSizeReply(reply.payload), 17);
      expect(device.receivedText().last, (Command.size, '\\EFILive\\Scan\\SMALL.efi\x00'));
    });
  });

  group('Close', () {
    test('a CLOSE error is ignored', () async {
      final (session, _) = makeSession(); // nothing is open: the fake answers 0x0188
      expect(await session.closeQuietly('test'), isTrue);
    });

    test('a CLOSE with no reply is reported, not thrown', () async {
      final (session, device) = makeSession();
      device.mute.add(Command.close);
      expect(await session.closeQuietly('test'), isFalse);
      expect(device.purges, 1);
    });

    test('a CLOSE with a bad CRC is reported, not thrown', () async {
      // Differs from the CLI on purpose: a garbled CLOSE reply must not hide a download's result.
      final (session, device) = makeSession();
      device.corruptCrcOfNextReply = true;
      expect(await session.closeQuietly('test'), isFalse);
    });

    test('CLOSE after OPEN is a normal reply', () async {
      final (session, device) = makeSession();
      await session.pathCommand(
        Command.open,
        r'\EFILive\Scan\SMALL.efi:r',
        volumeData,
        allowNulRetry: false,
      );
      expect(device.openData, isNotNull);
      expect(await session.closeQuietly('test'), isTrue);
      expect(device.openData, isNull);
    });
  });

  group('Construction', () {
    test('bad settings are refused', () {
      // Header and string modes are enums in Dart, so only the numbers can be wrong.
      expect(() => FrameSession(makeDevice(), slot: -1), throwsType<RangeError>());
      expect(() => FrameSession(makeDevice(), slot: 256), throwsType<RangeError>());
      expect(() => FrameSession(makeDevice(), replyTimeoutFactor: 0), throwsType<ArgumentError>());
    });

    test('a timeout override reaches the transport wait', () async {
      final device = makeDevice()..isOpen = true;
      final session = FrameSession(device, timeoutOverrideMs: 1234);
      device.mute.add(Command.getModel);
      await expectLater(
        session.exchange(Command.getModel),
        throwsWithMessage<TransportTimeoutException>('1234 ms'),
      );
    });
  });
}
