// Ports cli/tests/test_client.py: info, ls and get against the in-process
// fake device. Downloads go to memory here, so the CLI's file-handling tests
// (.part file, --force, write_file=False) become checks on the bytes returned
// or carried by DownloadIncompleteException.

import 'package:efilibre/src/core/client.dart';
import 'package:efilibre/src/core/errors.dart';
import 'package:efilibre/src/core/frame_log.dart';
import 'package:efilibre/src/core/protocol.dart';
import 'package:efilibre/src/core/session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_device.dart';

const String scan = r'\EFILive\Scan';
const List<String> scanEntries = [
  '.', '..', 'Archive', 'Empty', 'HIDDEN.dat', 'SYS.dat', 'LOG001.efi', 'SMALL.efi', 'EMPTY.efi', //
];

AutoCalClient makeClient(
  FakeAutoCalDevice device, {
  int readBlockSize = defaultReadBlockSize,
  int? volumeOverride,
  FrameLogger? logger,
}) {
  device.isOpen = true;
  return AutoCalClient(
    FrameSession(device, logger: logger),
    readBlockSize: readBlockSize,
    volumeOverride: volumeOverride,
  );
}

Matcher deviceError(int code) =>
    throwsA(isA<DeviceReplyException>().having((e) => e.errorCode, 'errorCode', code));

List<String> names(ListResult result) => [for (final e in result.entries) e.name];

void main() {
  group('Info', () {
    test('info with the long header', () async {
      final device = makeDevice();
      final info = await makeClient(device).info();
      expect(info.longHeader, isTrue);
      expect(info.pingState, 0x01);
      expect((info.modelCode, info.modelName), ('ACV2', 'EFILive AutoCal V2'));
      expect(info.firmwareVersion.toString(), '2.08.222'); // xx 02 08 DE
      expect(device.commandsReceived(), [Command.pingSelf, Command.getModel, Command.getAppVer]);
    });

    test('info after the header fallback', () async {
      final info = await makeClient(makeDevice(longHeader: false)).info();
      expect(info.longHeader, isFalse);
      expect(info.firmwareVersion.toString(), '2.08.222');
    });

    test('another model is reported as is', () async {
      final client = makeClient(makeDevice(model: ascii('FSV2')));
      final connect = await client.connect();
      expect(connect.modelCode, 'FSV2');
      expect(connect.isAutocalV2, isFalse);
      expect(client.lastConnect, same(connect));
      expect((await client.info()).modelName, 'EFILive FlashScan V2');
    });
  });

  group('List folder', () {
    test('every entry with size, attributes and folder marks', () async {
      final result = await makeClient(makeDevice()).listDir(scan);
      expect(names(result), scanEntries);
      expect(result.endErrorCode, errNotFound);
      expect(result.endedNormally, isTrue);
      final byName = {for (final e in result.entries) e.name: e};
      expect(byName['.']!.isDir && byName['Archive']!.isDir && byName['..']!.isDir, isTrue);
      expect(byName['HIDDEN.dat']!.isHidden && byName['SYS.dat']!.isSystem, isTrue);
      final log = byName['LOG001.efi']!;
      expect((log.size, log.isDir, log.attrFlags), (bigSize, false, '-'));
      expect((log.col1, log.col2, log.col3, log.extraU32), ('1G1YY22G965100001', 'LS3', 'E38', 7));
    });

    test('a listing ending with another error code is recorded', () async {
      final result = await makeClient(makeDevice(listingEndError: 0x0193)).listDir(scan);
      expect(names(result), scanEntries);
      expect(result.endErrorCode, 0x0193);
      expect(result.endErrorDescription, 'read failure');
      expect(result.endedNormally, isFalse);
    });

    test('command order: VOLUME first, listing ends with an error reply', () async {
      final device = makeDevice();
      final result = await makeClient(device).listDir(scan);
      expect(result.entries.length, scanEntries.length);
      expect(device.commandsReceived(), [
        Command.pingSelf, Command.getModel, Command.volume, Command.findFirst,
        // one per remaining entry, then the end
        for (var i = 0; i < scanEntries.length; i++) Command.findNext,
      ]);
      // VOLUME 02 went before FINDFIRST; FINDNEXT needed no volume.
      expect(device.payloadsOf(Command.volume), ['\x02']);
      expect(device.receivedText()[3], (Command.findFirst, r'\EFILive\Scan/*.*'));
      expect(device.matches, isEmpty); // the listing ran to its end
    });

    test('the Config folder selects volume 01', () async {
      final device = makeDevice();
      final result = await makeClient(device).listDir(r'\EFILive\Config');
      expect(names(result), ['Options.txt']);
      expect(device.receivedText()[2], (Command.volume, '\x01'));
    });

    test('subfolder and other data folders', () async {
      final client = makeClient(makeDevice());
      expect(names(await client.listDir(r'\EFILive\Scan\Archive')), ['OLD.ctz']);
      expect(names(await client.listDir(r'\EFILive\Tune')), ['stock.ctz']);
      expect(names(await client.listDir(r'\EFILive\Trace')), ['run.xalm']);
    });

    test('forward slashes are accepted', () async {
      expect(names(await makeClient(makeDevice()).listDir('/EFILive/Tune')), ['stock.ctz']);
    });

    test('unknown folder', () async {
      await expectLater(
        makeClient(makeDevice()).listDir(r'\EFILive\Scan\Nope'),
        throwsA(
          isA<DeviceReplyException>()
              .having((e) => e.errorCode, 'errorCode', errInvalidFolder)
              .having((e) => e.requestCommand, 'requestCommand', Command.findFirst),
        ),
      );
    });

    test('an empty folder is indistinguishable from a missing one', () async {
      // The spec does not say how an empty folder answers; no match is 0x0185 here.
      await expectLater(
        makeClient(makeDevice()).listDir(r'\EFILive\Scan\Empty'),
        deviceError(errNotFound),
      );
    });

    test('the string form is tried both ways for a missing folder', () async {
      final device = makeDevice();
      await expectLater(
        makeClient(device).listDir(r'\EFILive\Scan\Nope'),
        throwsA(isA<DeviceReplyException>()),
      );
      expect(device.payloadsOf(Command.findFirst), [
        r'\EFILive\Scan\Nope/*.*',
        '\\EFILive\\Scan\\Nope/*.*\x00',
      ]);
      expect(device.payloadsOf(Command.volume), ['\x02', '\x02']);
    });

    test('volume override', () async {
      final client = makeClient(makeDevice(), volumeOverride: 2);
      expect(names(await client.listDir(r'\EFILive\Trace')), ['run.xalm']);
      // unknown prefix, volume given explicitly
      await expectLater(client.listDir(r'\EFILive\Nope'), deviceError(errInvalidFolder));
    });

    test('an unknown prefix without override fails before the device is used', () async {
      final device = makeDevice();
      await expectLater(
        makeClient(device).listDir(r'\Other\Folder'),
        throwsA(
          isA<InvalidPathException>().having(
            (e) => e.message,
            'message',
            contains('volume 1 or volume 2'),
          ),
        ),
      );
      expect(device.received, isEmpty);
    });
  });

  group('Download', () {
    for (final eofMode in ['zero', 'error']) {
      test('a multi-block file is byte-exact (end of file: $eofMode)', () async {
        final device = makeDevice(eofMode: eofMode);
        final result = await makeClient(device).downloadFile(r'\EFILive\Scan\LOG001.efi');

        expect(result.data, bigData);
        expect(result.remotePath, r'\EFILive\Scan\LOG001.efi');
        expect(result.size.reported, bigSize);
        expect(result.blocksRead, 3); // 16384 + 16384 + a short final block of 321 bytes
        expect(result.eofErrorCode, eofMode == 'error' ? errEndOfFile : null);
        expect(result.closeOk, isTrue);

        final commands = device.commandsReceived();
        expect(commands.sublist(0, 7), [
          Command.pingSelf, Command.getModel,
          Command.close, // Explorer always closes first
          Command.volume, Command.open,
          Command.volume, Command.size,
        ]);
        // 3 blocks, end of file, then CLOSE
        expect(commands.sublist(7), [...List.filled(4, Command.read), Command.close]);
        expect(device.payloadsOf(Command.open), [r'\EFILive\Scan\LOG001.efi:r']);
        expect(device.payloadsOf(Command.size), [r'\EFILive\Scan\LOG001.efi']);
        expect(device.payloadsOf(Command.read), List.filled(4, '\x00\x40'));
        expect(device.payloadsOf(Command.volume), ['\x02', '\x02']);
      });
    }

    test('small blocks', () async {
      final result = await makeClient(
        makeDevice(),
        readBlockSize: 100,
      ).downloadFile(r'\EFILive\Scan\LOG001.efi');
      expect(result.data, bigData);
    });

    test('replies arriving in small pieces', () async {
      final result = await makeClient(makeDevice(dribble: 13))
          .downloadFile(r'\EFILive\Scan\LOG001.efi');
      expect(result.data, bigData);
    });

    test('garbage before every reply', () async {
      final device = makeDevice()..garbageBeforeEveryReply = bytes([0xFF, 0x01, 0x7F]);
      final result = await makeClient(device).downloadFile(r'\EFILive\Scan\LOG001.efi');
      expect(result.data, bigData);
    });

    test('an empty file', () async {
      final result = await makeClient(makeDevice()).downloadFile(r'\EFILive\Scan\EMPTY.efi');
      expect(result.data, isEmpty);
      expect(result.blocksRead, 0);
    });

    test('a short final block is not the end signal', () async {
      // A block smaller than requested does not end the copy: only 0 bytes or 0x0189 does.
      final device = makeDevice();
      final result = await makeClient(
        device,
        readBlockSize: 8,
      ).downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(
        device.commandsReceived().where((c) => c == Command.read).length,
        4,
      ); // 8 + 8 + 1, then EOF
    });

    test('a missing file', () async {
      final device = makeDevice();
      await expectLater(
        makeClient(device).downloadFile(r'\EFILive\Scan\MISSING.efi'),
        deviceError(errNotFound),
      );
      expect(device.commandsReceived().last, Command.close); // CLOSE even after a failure
      expect(device.openData, isNull);
    });

    test('a file in a missing folder', () async {
      await expectLater(
        makeClient(makeDevice()).downloadFile(r'\EFILive\Scan\Nope\x.efi'),
        deviceError(errInvalidFolder),
      );
    });

    test('opening a folder is refused by the device', () async {
      await expectLater(
        makeClient(makeDevice()).downloadFile(r'\EFILive\Scan\Archive'),
        deviceError(0x0184),
      );
    });

    for (final reported in [100, bigSize + 1, bigSize * 2, 0]) {
      test('an advisory SIZE of $reported never discards or aborts', () async {
        // SIZE's reply layout is TBD: a mismatch never aborts READ or drops a completed copy.
        final device = makeDevice(reportedSize: reported);
        final result = await makeClient(device).downloadFile(r'\EFILive\Scan\LOG001.efi');
        expect(result.data, bigData);
        expect(result.size.reported, reported);
        expect(device.commandsReceived().last, Command.close);
      });
    }

    for (final sizePayload in [
      <int>[],
      [1, 2],
      List.filled(8, 0),
    ]) {
      test('an unexpected SIZE reply length ($sizePayload) keeps the copy', () async {
        final device = makeDevice(sizeReply: bytes(sizePayload));
        final result = await makeClient(device).downloadFile(r'\EFILive\Scan\LOG001.efi');
        expect(result.data, bigData);
        expect(result.size.reported, isNull);
        expect(result.size.replyLen, sizePayload.length);
        expect(result.size.problem, isNotNull);
      });
    }

    test('a SIZE error reply does not abort the download', () async {
      final device = makeDevice();
      device.errorOverride[Command.size] = 0x010A;
      final result = await makeClient(device).downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(result.size.reported, isNull);
      expect(result.size.errorCode, 0x010A);
    });

    test('a SIZE timeout does not abort the download', () async {
      final device = makeDevice();
      device.mute.add(Command.size);
      final result = await makeClient(device).downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(result.size.problem, startsWith('SIZE failed'));
    });

    test('a READ error other than 0x0189 keeps the partial bytes and fails', () async {
      final device = makeDevice(readErrorAfter: 16384, readErrorCode: 0x0193);
      final client = makeClient(device);
      DownloadIncompleteException? caught;
      try {
        await client.downloadFile(r'\EFILive\Scan\LOG001.efi');
      } on DownloadIncompleteException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      expect(caught!.errorCode, 0x0193);
      expect(caught.bytesReceived, 16384);
      expect(caught.blocksRead, 1);
      expect(caught.partialData, bigData.sublist(0, 16384));
      expect(caught.toString(), contains('0x0193 (read failure)'));
      expect(caught.toString(), contains('16,384 byte(s)'));
      expect(device.commandsReceived().last, Command.close);
    });

    test('a READ error before any bytes', () async {
      final device = makeDevice(readErrorAfter: 0, readErrorCode: 0x0190);
      await expectLater(
        makeClient(device).downloadFile(r'\EFILive\Scan\LOG001.efi'),
        throwsA(
          isA<DownloadIncompleteException>()
              .having((e) => e.errorCode, 'errorCode', 0x0190)
              .having((e) => e.partialData, 'partialData', isEmpty),
        ),
      );
      expect(device.commandsReceived().last, Command.close);
    });

    test('a READ timeout is an incomplete download carrying the cause', () async {
      final device = makeDevice();
      var reads = 0;
      device.onRequest = (request) {
        if (request.command == Command.read && ++reads == 1) device.mute.add(Command.read);
      };
      // The first READ is answered, then READ goes silent.
      await expectLater(
        makeClient(device).downloadFile(r'\EFILive\Scan\LOG001.efi'),
        throwsA(
          isA<DownloadIncompleteException>()
              .having((e) => e.errorCode, 'errorCode', isNull)
              .having((e) => e.cause, 'cause', isA<TransportTimeoutException>())
              .having((e) => e.partialData, 'partialData', bigData.sublist(0, 16384)),
        ),
      );
      expect(device.commandsReceived().last, Command.close);
    });

    test('the string form fallback during a download', () async {
      final device = makeDevice(requireNul: true);
      final result = await makeClient(device).downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(device.payloadsOf(Command.open), [
        r'\EFILive\Scan\SMALL.efi:r',
        '\\EFILive\\Scan\\SMALL.efi:r\x00',
      ]);
      expect(device.payloadsOf(Command.size), ['\\EFILive\\Scan\\SMALL.efi\x00']);
    });

    test('old firmware with the short header', () async {
      final result = await makeClient(makeDevice(longHeader: false))
          .downloadFile(r'\EFILive\Scan\LOG001.efi');
      expect(result.data, bigData);
    });

    test('progress callback', () async {
      final calls = <(int, int?)>[];
      await makeClient(makeDevice()).downloadFile(
        r'\EFILive\Scan\LOG001.efi',
        onProgress: (received, total) => calls.add((received, total)),
      );
      expect(calls, [(16384, bigSize), (32768, bigSize), (bigSize, bigSize)]);
    });

    test('the initial CLOSE error is ignored', () async {
      // Nothing is open at the start, so the fake answers the first CLOSE with 0x0188.
      final result = await makeClient(makeDevice()).downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(result.closeOk, isTrue);
    });

    test('a CLOSE that gets no reply is reported, not thrown', () async {
      final device = makeDevice();
      device.onRequest = (request) {
        if (request.command == Command.size) device.mute.add(Command.close);
      };
      final result = await makeClient(device).downloadFile(r'\EFILive\Scan\SMALL.efi');
      expect(result.data, smallData);
      expect(result.closeOk, isFalse);
    });
  });

  group('Concurrency', () {
    test('calls made at once run one after the other', () async {
      final device = makeDevice();
      final client = makeClient(device);
      final results = await Future.wait([
        client.listDir(r'\EFILive\Tune'),
        client.downloadFile(r'\EFILive\Scan\SMALL.efi'),
        client.listDir(r'\EFILive\Trace'),
      ]);
      expect(names(results[0] as ListResult), ['stock.ctz']);
      expect((results[1] as DownloadResult).data, smallData);
      expect(names(results[2] as ListResult), ['run.xalm']);
    });

    test('a failed call does not block the next one', () async {
      final client = makeClient(makeDevice());
      final failing = client.listDir(r'\EFILive\Scan\Nope');
      final next = client.listDir(r'\EFILive\Tune');
      await expectLater(failing, throwsA(isA<DeviceReplyException>()));
      expect(names(await next), ['stock.ctz']);
    });
  });

  group('Read-only', () {
    test('only allow-listed commands ever reach the device', () async {
      final device = makeDevice();
      final client = makeClient(device);
      await client.info();
      await client.listDir(scan);
      await client.downloadFile(r'\EFILive\Scan\SMALL.efi');
      await client.listDir(r'\EFILive\Config');
      expect(allowedCommands.containsAll(device.commandsReceived()), isTrue);
      for (final (command, payload) in device.receivedText()) {
        if (command == Command.open) {
          expect(payload.replaceAll('\x00', ''), endsWith(':r'));
        }
        if (command == Command.volume) expect(payload, anyOf('\x01', '\x02'));
      }
    });

    test('nothing is written to the volumes', () async {
      final device = makeDevice();
      List<Object> snapshot() => [
        for (final volume in device.volumes.values)
          for (final entries in volume.folders.values)
            for (final e in entries) (e.name, e.data.toList().join(','), e.attributes),
      ];
      final before = snapshot();
      await makeClient(device).downloadFile(r'\EFILive\Scan\LOG001.efi');
      expect(snapshot(), before);
    });

    test('the constructor refuses bad settings', () {
      expect(
        () => AutoCalClient(FrameSession(makeDevice()), readBlockSize: 0),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => AutoCalClient(FrameSession(makeDevice()), readBlockSize: 49153),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => AutoCalClient(FrameSession(makeDevice()), volumeOverride: 3),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('Logging', () {
    test('the frame log contains every exchange', () async {
      final logger = FrameLogger();
      await makeClient(makeDevice(), logger: logger).downloadFile(r'\EFILive\Scan\SMALL.efi');
      final tx = logger.lines.where((line) => line.contains(' TX '));
      expect(tx.map((line) => line.split(' TX ')[1].trim().split(' ')[0]), [
        'PING_SELF',
        'GETMODEL',
        'CLOSE',
        'VOLUME',
        'OPEN',
        'VOLUME',
        'SIZE',
        'READ',
        'READ',
        'CLOSE', //
      ]);
      expect(logger.text, contains('CLOSE (before opening) answered 0x0188'));
    });

    test('line format matches the CLI log file', () {
      final logger = FrameLogger(now: () => DateTime(2026, 12, 13, 15, 13, 1, 123));
      logger.logFrame('TX', Command.getModel, buildRequest(Command.getModel));
      logger.logNote('hello');
      final stamp = localTimestamp(DateTime(2026, 12, 13, 15, 13, 1, 123));
      expect(stamp, startsWith('2026-12-13T15:13:01.123'));
      expect(stamp, matches(RegExp(r'[+-]\d\d:\d\d$')));
      expect(logger.lines, [
        '$stamp  TX  GETMODEL         14  01 54 01 82 07 00 00 00 00 00 00 00 81 77',
        '# $stamp  NOTE  hello',
      ]);
    });

    test('maxLines keeps the newest lines; disabled logs nothing', () {
      final seen = <String>[];
      final logger = FrameLogger(maxLines: 2, onLine: seen.add);
      for (var i = 0; i < 5; i++) {
        logger.logNote('note $i');
      }
      expect(logger.lines.length, 2);
      expect(logger.lines.last, endsWith('note 4'));
      expect(seen.length, 5);
      logger
        ..enabled = false
        ..logNote('ignored');
      expect(seen.length, 5);
      logger.clear();
      expect(logger.text, '');
    });
  });
}
