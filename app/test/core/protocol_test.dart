// Ports cli/tests/test_protocol.py: CRC, framing, reply parsing, records and
// the read-only allow-list.

import 'dart:math';
import 'dart:typed_data';

import 'package:efilibre/src/core/errors.dart';
import 'package:efilibre/src/core/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_device.dart';

/// Every code on the spec's never-send list, plus read-only commands the tool has no use for.
const List<int> neverSend = [
  0x8001, 0x8002, 0x8003, 0x8010, 0x8040, 0x8084, // group 0x80: erase, flash, reboot, boot block
  0x8502, 0x8503, 0x8504, 0x8505, 0x8509, 0x850E, // MKDIR RMDIR RM MV WRITE FLUSH
  0x8510, 0x8512, 0x8514, 0x8519, 0x851A, 0x851B, // FORMAT SETDATETIME SETSETTINGS
  0x8589, // WRITE_OFF
  0x8300, 0x8301, 0x8400, 0x8401, 0x84FF, // licensing, security, crypto, settings
  0x8604, // SETBCMODE: HAPI's connect probe, not sent until a capture shows it is needed
  0x8800, // PTM_PROTOCOL: same
  0x8511, 0x8515, 0x8516, // SPACE, GETSETTINGS, DATAMEDIA
  0x8500, 0x8501, 0x850A, 0x8588, // PWD, CHDIR, SEEK, READ_OFF
];

Uint8List hexBytes(String hex) => Uint8List.fromList(
  hex.split(' ').where((s) => s.isNotEmpty).map((s) => int.parse(s, radix: 16)).toList(),
);

Matcher throwsType<T>() => throwsA(isA<T>());

int u16At(Uint8List data, int offset) => data[offset] | (data[offset + 1] << 8);

void main() {
  group('CRC', () {
    test('table values named in the spec', () {
      expect(crc16ArcTable.length, 256);
      expect(crc16ArcTable[1], 0xC0C1);
      expect(crc16ArcTable[128], 0xA001);
    });

    test('check value', () => expect(crc16Arc(ascii('123456789')), 0xBB3D));

    test('empty input', () => expect(crc16Arc(Uint8List(0)), 0x0000));

    test('spec worked example', () {
      // "GETMODEL for slot 7 is 01 54 ... 81 77. The CRC over the first 12 bytes is 0x7781
      // and goes on the wire low byte first."
      final frame = hexBytes('01 54 01 82 07 00 00 00 00 00 00 00 81 77');
      expect(crc16Arc(frame.sublist(0, 12)), 0x7781);
      expect(buildRequest(Command.getModel, slot: 7), frame);
    });

    test('table-driven CRC matches a bitwise reference', () {
      int reference(List<int> data) {
        var crc = 0;
        for (final byte in data) {
          crc ^= byte;
          for (var i = 0; i < 8; i++) {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1;
          }
        }
        return crc;
      }

      final rng = Random(20261213);
      for (var n = 0; n < 300; n++) {
        final data = List<int>.generate(rng.nextInt(400), (_) => rng.nextInt(256));
        expect(crc16Arc(data), reference(data));
      }
    });
  });

  group('Request frames', () {
    test('long header layout', () {
      final frame = buildRequest(Command.volume, payload: bytes([2]), slot: 7);
      expect(frame.sublist(0, 12), hexBytes('01 54 0f 85 07 00 00 00 00 00 01 00'));
      expect(frame[12], 2);
      expect(frame.sublist(0, 4), hexBytes('01 54 0f 85')); // command 0x850F little-endian
      expect(frame[4], 7); // slot
      expect(ByteData.sublistView(frame).getUint32(6, Endian.little), 0); // 32-bit argument is 0
      expect(u16At(frame, 10), 1); // payload length
      expect(u16At(frame, frame.length - 2), crc16Arc(frame.sublist(0, frame.length - 2)));
    });

    test('short header layout', () {
      final frame = buildRequest(Command.findNext, slot: 11, longHeader: false);
      expect(frame.length, 10);
      expect(frame.sublist(0, 8), hexBytes('01 54 0c 85 0b 00 00 00'));
      expect(u16At(frame, 8), crc16Arc(frame.sublist(0, 8)));
    });

    test('string payload is ASCII', () {
      final frame = buildRequest(
        Command.findFirst,
        payload: encodeAsciiString(r'\EFILive\Scan/*.*'),
      );
      expect(String.fromCharCodes(frame.sublist(12, frame.length - 2)), r'\EFILive\Scan/*.*');
      expect(u16At(frame, 10), 17);
    });

    test('READ count is u16 little-endian', () {
      final frame = buildRequest(Command.read, payload: u16le(16384));
      expect(frame.sublist(12, 14), hexBytes('00 40'));
    });

    for (final slot in [-1, 256, 1000]) {
      test('slot $slot must fit a byte', () {
        expect(() => buildRequest(Command.pingSelf, slot: slot), throwsType<RangeError>());
      });
    }

    test('header argument must fit 32 bits', () {
      expect(() => buildRequest(Command.pingSelf, arg: -1), throwsType<RangeError>());
      expect(() => buildRequest(Command.pingSelf, arg: 0x100000000), throwsType<RangeError>());
      final frame = buildRequest(Command.pingSelf, arg: 0xFFFFFFFF);
      expect(frame.sublist(6, 10), hexBytes('ff ff ff ff'));
    });

    test('payload over limit is refused', () {
      expect(
        () => buildRequest(
          Command.size,
          payload: Uint8List(maxPayloadLen + 1)..fillRange(0, maxPayloadLen + 1, 0x61),
        ),
        throwsType<ProtocolException>(),
      );
    });
  });

  group('Reply parsing', () {
    for (final longHeader in [true, false]) {
      test('round trip, long header $longHeader', () {
        final raw = buildReplyFrame(
          Command.getModel,
          payload: ascii('ACV2'),
          slot: 7,
          longHeader: longHeader,
          trailingByte: 0x5A,
        );
        final frame = verifyReplyCrc(raw, longHeader: longHeader);
        expect(frame.command, Command.getModel);
        expect(frame.slot, 7);
        expect(frame.payload, ascii('ACV2'));
        expect(frame.trailingByte, 0x5A); // read and ignored
        expect(frame.raw, raw);
        expect(frame.longHeader, longHeader);
      });
    }

    test('empty payload reply', () {
      final frame = verifyReplyCrc(buildReplyFrame(Command.read), longHeader: true);
      expect(frame.payload, isEmpty);
    });

    test('corrupted CRC', () {
      final raw = buildReplyFrame(Command.pingSelf, payload: bytes([1]));
      raw[4] ^= 0xFF;
      expect(() => verifyReplyCrc(raw, longHeader: true), throwsType<CrcException>());
    });

    test('wrong length', () {
      final raw = buildReplyFrame(Command.pingSelf, payload: bytes([1]));
      expect(
        () => verifyReplyCrc(raw.sublist(0, raw.length - 1), longHeader: true),
        throwsType<ProtocolException>(),
      );
    });

    test('a frame shorter than a header is a protocol error', () {
      expect(
        () => verifyReplyCrc(bytes([1, 0x52, 0]), longHeader: true),
        throwsType<ProtocolException>(),
      );
    });

    test('payload length over limit', () {
      final header = Uint8List(12);
      final view = ByteData.sublistView(header);
      header[0] = 0x01;
      header[1] = 0x52;
      view.setUint16(2, 0x8508, Endian.little);
      header[4] = 7;
      view.setUint16(10, maxPayloadLen + 1, Endian.little);
      expect(
        () => parseReplyHeader(header, longHeader: true),
        throwsA(
          isA<ProtocolException>().having((e) => e.message, 'message', contains('protocol limit')),
        ),
      );
    });

    test('wrong start bytes', () {
      final raw = buildReplyFrame(Command.pingSelf, payload: bytes([1]));
      raw[1] = 0x54;
      expect(
        () => parseReplyHeader(raw.sublist(0, 12), longHeader: true),
        throwsA(
          isA<ProtocolException>().having((e) => e.message, 'message', contains('expected 01 52')),
        ),
      );
    });

    test('truncated header', () {
      expect(
        () => parseReplyHeader(bytes([0x01, 0x52, 0x00, 0x81]), longHeader: true),
        throwsType<ProtocolException>(),
      );
    });
  });

  group('Error replies', () {
    test('long header carries failed command and error', () {
      final raw = buildErrorReplyFrame(Command.open, 0x0185, longHeader: true);
      final frame = verifyReplyCrc(raw, longHeader: true);
      expect(frame.command, 0xFF00);
      final error = parseErrorPayload(frame.payload, longHeader: true);
      expect(error.failedCommand, Command.open);
      expect(error.errorCode, 0x0185);
      expect(describeDeviceError(error.errorCode), 'file or folder not found');
    });

    test('short header carries error only', () {
      final frame = verifyReplyCrc(
        buildErrorReplyFrame(Command.read, 0x0189, longHeader: false),
        longHeader: false,
      );
      final error = parseErrorPayload(frame.payload, longHeader: false);
      expect(error.failedCommand, isNull);
      expect(error.errorCode, 0x0189);
    });

    test('truncated payload', () {
      expect(
        () => parseErrorPayload(bytes([0x06, 0x85, 0x85]), longHeader: true),
        throwsType<ProtocolException>(),
      );
      expect(
        () => parseErrorPayload(bytes([0x00]), longHeader: false),
        throwsType<ProtocolException>(),
      );
    });

    test('unknown code falls back to its range', () {
      expect(describeDeviceError(0x0199), 'file system error');
      expect(describeDeviceError(0x0401), 'SD card hardware error');
      expect(describeDeviceError(0x7777), 'unknown device error');
    });

    test('DeviceReplyException message', () {
      final error = DeviceReplyException(0x0185, failedCommand: Command.open);
      expect(error.toString(), 'Device error 0x0185 (file or folder not found)');
      expect(error.description, 'file or folder not found');
    });
  });

  group('Directory record', () {
    Uint8List header(int size, int raw, int extra, int attributes) {
      final record = Uint8List(14);
      final view = ByteData.sublistView(record);
      view.setUint32(0, size, Endian.little);
      view.setUint32(4, raw, Endian.little);
      view.setUint32(8, extra, Endian.little);
      record[12] = attributes;
      return record;
    }

    test('full record', () {
      final record = Uint8List(dirRecordLen)..setRange(0, 14, header(33089, 0x598D6000, 7, 0x20));
      record.setRange(0x0E, 0x0E + 11, ascii('LOG001.efi\x00'));
      record.setRange(0x4E, 0x4E + 18, ascii('1G1YY22G965100001\x00'));
      record.setRange(0x60, 0x60 + 4, ascii('LS3\x00'));
      record.setRange(0x6C, 0x6C + 4, ascii('E38\x00'));
      final entry = parseDirectoryRecord(record);
      expect((entry.name, entry.size, entry.attributes), ('LOG001.efi', 33089, 0x20));
      expect((entry.rawDatetime, entry.extraU32), (0x598D6000, 7));
      expect((entry.col1, entry.col2, entry.col3), ('1G1YY22G965100001', 'LS3', 'E38'));
      expect(entry.attrFlags, '-');
      expect(entry.isDir, isFalse);
    });

    test('short record is zero-filled', () {
      final entry = parseDirectoryRecord(
        bytes([...header(4096, 0, 0, attrDirectory), ...ascii('Scan\x00')]),
      );
      expect(entry.name, 'Scan');
      expect(entry.isDir, isTrue);
      expect(entry.attrFlags, 'D');
    });

    test('long record is cut at 124', () {
      final record = bytes([
        ...header(1, 0, 0, 0),
        ...List.filled(63, 0x58),
        0,
        for (var i = 0; i < 40; i++) ...ascii('junk'),
      ]);
      final entry = parseDirectoryRecord(record);
      expect(entry.name, 'X' * 63);
      expect(entry, parseDirectoryRecord(record.sublist(0, 124))); // only the first 124 bytes count
    });

    test('empty reply is an empty record', () {
      final entry = parseDirectoryRecord(Uint8List(0));
      expect((entry.name, entry.size, entry.attributes), ('', 0, 0));
    });

    test('flags', () {
      final hidden = parseDirectoryRecord(header(0, 0, 0, attrHidden));
      final system = parseDirectoryRecord(header(0, 0, 0, attrSystem));
      final both = parseDirectoryRecord(
        bytes([...header(0, 0, 0, attrDirectory | attrHidden | attrSystem), ...ascii('..\x00')]),
      );
      expect(hidden.attrFlags, 'H');
      expect(hidden.isHidden, isTrue);
      expect(system.attrFlags, 'S');
      expect(system.isSystem, isTrue);
      expect(both.attrFlags, 'DHS');
      expect(both.isDotEntry, isTrue);
    });
  });

  group('Allow-list', () {
    for (final code in neverSend) {
      test('never-send code ${hex4(code)} is rejected by the frame builder', () {
        expect(() => buildRequest(code), throwsType<DisallowedCommandException>());
        expect(
          () => buildRequest(code, payload: bytes([0]), longHeader: false),
          throwsType<DisallowedCommandException>(),
        );
      });
    }

    final payloads = <List<int>>[
      [],
      [0x00],
      [0x01, 0x00],
      [0x01],
      [0x02],
      [0x00, 0x00],
    ];
    for (final payload in payloads) {
      test('whole command space with payload $payload: nothing outside the allow-list builds', () {
        final p = bytes(payload);
        for (var code = 0; code < 0x10000; code++) {
          for (final longHeader in [true, false]) {
            try {
              buildRequest(code, payload: p, longHeader: longHeader);
            } on DisallowedCommandException {
              continue;
            } on ProtocolException {
              continue;
            }
            expect(
              allowedCommands,
              contains(code),
              reason: 'built ${hex4(code)} with payload $payload',
            );
          }
        }
      });
    }

    test('allow-list is exactly the ten read-only commands', () {
      expect(allowedCommands.toList()..sort(), [
        0x8100, 0x8201, 0x8205, 0x8506, 0x8507, 0x8508, 0x850B, 0x850C, 0x850D, 0x850F, //
      ]);
    });

    test('only frame-rejection errors trigger the header fallback', () {
      expect(frameRejectedErrorCodes, {0x0103, 0x0104, 0x0105, 0x0107, 0x0108});
    });

    const badOpens = [
      r'\EFILive\Scan\LOG001.efi:w+',
      r'\EFILive\Scan\LOG001.efi:w',
      r'\EFILive\Scan\LOG001.efi:r+',
      r'\EFILive\Scan\LOG001.efi:a',
      r'\EFILive\Scan\LOG001.efi:rb',
      r'\EFILive\Scan\LOG001.efi',
      ':r',
      '\x00:r',
      '',
      '\x00',
      r'\EFILive\Scan\LOG001.efi:R',
      r'\EFILive\Scan\LOG001.efi:r ',
    ];
    for (final bad in badOpens) {
      test('OPEN only in read mode: ${bad.codeUnits}', () {
        expect(
          () => buildRequest(Command.open, payload: ascii(bad)),
          throwsType<DisallowedCommandException>(),
        );
      });
    }

    test('OPEN only in read mode: double trailing NUL', () {
      expect(
        () => buildRequest(
          Command.open,
          payload: bytes([...ascii(r'\EFILive\Scan\LOG001.efi:r'), 0, 0]),
        ),
        throwsType<DisallowedCommandException>(),
      );
    });

    test('OPEN in read mode with and without terminator', () {
      buildRequest(Command.open, payload: ascii(r'\EFILive\Scan\LOG001.efi:r'));
      buildRequest(Command.open, payload: bytes([...ascii(r'\EFILive\Scan\LOG001.efi:r'), 0]));
    });

    for (final bad in <List<int>>[
      [],
      [0x00],
      [0x03],
      [0x01, 0x02],
      [0x02, 0x00],
    ]) {
      test('VOLUME only 1 or 2, not $bad', () {
        expect(
          () => buildRequest(Command.volume, payload: bytes(bad)),
          throwsType<DisallowedCommandException>(),
        );
      });
    }

    test('VOLUME values', () {
      buildRequest(Command.volume, payload: bytes([volumeConfig]));
      buildRequest(Command.volume, payload: bytes([volumeData]));
    });

    for (final bad in <List<int>>[
      [],
      [0x00],
      [0x00, 0x00],
      [0x01, 0xC1],
      [0xFF, 0xFF, 0xFF],
      [0xFF, 0xFF],
    ]) {
      test('READ count is bounded: $bad', () {
        expect(
          () => buildRequest(Command.read, payload: bytes(bad)),
          throwsType<ProtocolException>(),
        );
      });
    }

    test('READ count bounds', () {
      buildRequest(Command.read, payload: bytes([0x01, 0x00]));
      buildRequest(Command.read, payload: bytes([0x00, 0xC0]));
    });

    test('no-payload commands refuse one', () {
      for (final command in [
        Command.pingSelf,
        Command.getModel,
        Command.getAppVer,
        Command.findNext,
        Command.close,
      ]) {
        expect(() => buildRequest(command, payload: bytes([0])), throwsType<ProtocolException>());
      }
    });

    test('control characters never reach the wire', () {
      expect(
        () => buildRequest(Command.size, payload: bytes([...ascii(r'\EFILive'), 0x01])),
        throwsType<DisallowedCommandException>(),
      );
      expect(
        () => buildRequest(Command.findFirst, payload: bytes([...ascii(r'\EFI'), 0x80])),
        throwsType<DisallowedCommandException>(),
      );
      expect(
        () => buildRequest(Command.size, payload: encodeAsciiString('café')),
        throwsType<InvalidPathException>(),
      );
    });
  });

  group('Helpers', () {
    test('volume from path prefix', () {
      expect(volumeForPath(r'\EFILive\Config'), volumeConfig);
      expect(volumeForPath(r'\efilive\config\Options.txt'), volumeConfig);
      expect(volumeForPath(r'\EFILive\Scan'), volumeData);
      expect(volumeForPath(r'\EFILive\Tune\stock.ctz'), volumeData);
      expect(volumeForPath(r'\EFILive\Trace\run.xalm'), volumeData);
      // a prefix is not a folder
      expect(() => volumeForPath(r'\EFILive\ConfigPlus\x'), throwsType<InvalidPathException>());
      expect(() => volumeForPath(r'\Other\Folder'), throwsType<InvalidPathException>());
    });

    test('FINDFIRST pattern', () {
      expect(buildFindfirstPattern(r'\EFILive\Scan'), r'\EFILive\Scan/*.*');
      expect(buildFindfirstPattern('/EFILive/Scan/'), r'\EFILive\Scan/*.*');
      expect(buildFindfirstPattern(r'\EFILive\Trace\*.xalm'), r'\EFILive\Trace\*.xalm');
      expect(buildFindfirstPattern('/'), r'\*.*');
    });

    test('normalize path', () {
      expect(normalizeRemotePath('/EFILive/Scan/LOG001.efi'), r'\EFILive\Scan\LOG001.efi');
      expect(normalizeRemotePath(r'\EFILive\Scan\\'), r'\EFILive\Scan');
      expect(normalizeRemotePath(r'\'), r'\');
      expect(normalizeRemotePath('EFILive'), r'\EFILive');
      expect(() => normalizeRemotePath(''), throwsType<InvalidPathException>());
    });

    test('model reply is trimmed', () {
      expect(parseModelReply(ascii('  ACV2\r\n')), ('ACV2', 'EFILive AutoCal V2'));
      expect(parseModelReply(ascii('FSV2\x00padding')), ('FSV2', 'EFILive FlashScan V2'));
      expect(parseModelReply(ascii('XYZ')), ('XYZ', 'unknown model'));
    });

    test('firmware version layout', () {
      // 2.08.222 is xx 02 08 DE
      final version = parseAppVersionReply(bytes([0xAB, 0x02, 0x08, 0xDE]));
      expect(version.toString(), '2.08.222');
      expect(
        () => parseAppVersionReply(bytes([0x00, 0x02, 0x08])),
        throwsType<ProtocolException>(),
      );
    });

    test('SIZE reply', () {
      expect(parseSizeReply(u32le(33089)), 33089);
      expect(parseSizeReply(u32le(0)), 0);
      // Non-4-byte replies return null because SIZE's reply layout is TBD.
      expect(parseSizeReply(Uint8List(0)), isNull);
      expect(parseSizeReply(bytes([1, 2])), isNull);
      expect(parseSizeReply(Uint8List(5)), isNull);
    });

    test('command names', () {
      expect(commandName(0x850B), 'FINDFIRST');
      expect(commandName(0xFF00), 'ERROR');
      expect(commandName(0x1234), '0x1234');
    });

    test('timeouts', () {
      expect(commandTimeoutMs(Command.pingSelf), 5000);
      expect(commandTimeoutMs(Command.getAppVer), 5000); // spec says 100 ms, floor is 5000
      expect(commandTimeoutMs(Command.findFirst), 5000); // spec says 2500
      expect(commandTimeoutMs(Command.volume), 10000);
      expect(commandTimeoutMs(Command.size), 12500);
      expect(commandTimeoutMs(Command.read, overrideMs: 100), 250); // clamped like HAPI
      expect(commandTimeoutMs(Command.read, overrideMs: 999999), 65535);
      expect(commandTimeoutMs(Command.read, overrideMs: 1234), 1234);
    });

    test('hex and thousands formatting', () {
      expect(formatHex(bytes([0x01, 0x54, 0xAB])), '01 54 ab');
      expect(groupThousands(1234567), '1,234,567');
      expect(groupThousands(999), '999');
    });
  });
}
