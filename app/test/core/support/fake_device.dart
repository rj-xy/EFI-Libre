// Ports cli/tests/fake_device.py and the fixtures in cli/tests/conftest.py:
// an in-process fake AutoCal V2 that implements the wire protocol as the spec
// describes, plus the reply-frame builders the device side needs.
//
// The reply builders live here, not in lib/: the app itself never builds any
// frame except through buildRequest() and its allow-list.

import 'dart:typed_data';

import 'package:efilibre/src/core/errors.dart';
import 'package:efilibre/src/core/frame_log.dart';
import 'package:efilibre/src/core/protocol.dart';
import 'package:efilibre/src/core/session.dart';
import 'package:efilibre/src/core/transport.dart';

const int errParameterRange = 0x0106;
const int errUnknownAction = 0x010A;

const int block = 16384;
const int bigSize = block * 2 + 321; // two full blocks and a short final block

/// Deterministic test data.
Uint8List payloadData(int size) =>
    Uint8List.fromList(List<int>.generate(size, (i) => (i * 37 + (i >> 8)) & 0xFF));

final Uint8List bigData = payloadData(bigSize);
final Uint8List smallData = payloadData(17);

Uint8List bytes(List<int> values) => Uint8List.fromList(values);
Uint8List ascii(String text) => Uint8List.fromList(text.codeUnits);
Uint8List u16le(int value) => bytes([value & 0xFF, value >> 8]);
Uint8List u32le(int value) => Uint8List(4)..buffer.asByteData().setUint32(0, value, Endian.little);

/// A test-only clock in milliseconds that only moves when something advances it.
class FakeClock {
  int nowMs = 0;
  int now() => nowMs;
  void advance(int ms) {
    if (ms > 0) nowMs += ms;
  }
}

/// Build a reply frame the way the device does.
Uint8List buildReplyFrame(
  int cmd, {
  Uint8List? payload,
  int slot = defaultSlot,
  bool longHeader = true,
  int trailingByte = 0x00,
}) {
  payload ??= Uint8List(0);
  final headerLen = longHeader ? longHeaderLen : shortHeaderLen;
  final frame = Uint8List(headerLen + payload.length + 3);
  final view = ByteData.sublistView(frame);
  frame[0] = frameSof;
  frame[1] = dirReply;
  view.setUint16(2, cmd, Endian.little);
  frame[4] = slot;
  view.setUint16(headerLen - 2, payload.length, Endian.little);
  frame.setRange(headerLen, headerLen + payload.length, payload);
  final bodyLen = headerLen + payload.length;
  view.setUint16(bodyLen, crc16Arc(Uint8List.sublistView(frame, 0, bodyLen)), Endian.little);
  frame[bodyLen + 2] = trailingByte;
  return frame;
}

/// Build a 0xFF00 error reply: the long header carries (failed command, error code).
Uint8List buildErrorReplyFrame(
  int failedCmd,
  int errorCode, {
  int slot = defaultSlot,
  bool longHeader = true,
}) {
  final payload = longHeader ? bytes([...u16le(failedCmd), ...u16le(errorCode)]) : u16le(errorCode);
  return buildReplyFrame(errorReplyCmd, payload: payload, slot: slot, longHeader: longHeader);
}

class FakeEntry {
  FakeEntry(
    this.name, {
    Uint8List? data,
    this.attributes = 0,
    this.rawDatetime = 0,
    this.extraU32 = 0,
    this.col1 = '',
    this.col2 = '',
    this.col3 = '',
  }) : data = data ?? Uint8List(0);

  final String name;
  final Uint8List data;
  final int attributes;
  final int rawDatetime;
  final int extraU32;
  final String col1;
  final String col2;
  final String col3;
}

/// Folder key: upper-case, backslashes, no trailing separator.
String _key(String folder) {
  var key = folder.replaceAll('/', r'\');
  while (key.endsWith(r'\')) {
    key = key.substring(0, key.length - 1);
  }
  return key.toUpperCase();
}

/// Split at the last backslash, like Python's rpartition.
(String, String) _splitPath(String path) {
  final normal = path.replaceAll('/', r'\');
  final index = normal.lastIndexOf(r'\');
  if (index < 0) return ('', normal);
  return (normal.substring(0, index), normal.substring(index + 1));
}

class FakeVolume {
  final Map<String, List<FakeEntry>> folders = {};

  void addFolder(String folder) => folders.putIfAbsent(_key(folder), () => []);

  FakeEntry addFile(String folder, FakeEntry entry) {
    folders.putIfAbsent(_key(folder), () => []).add(entry);
    return entry;
  }

  void addSubdir(String folder, String name) {
    addFile(folder, FakeEntry(name, attributes: attrDirectory));
    addFolder('$folder\\$name');
  }

  /// Classify a path: "file", "dir", "no-file" or "no-folder".
  String lookup(String path) {
    final (folder, name) = _splitPath(path);
    final entries = folders[_key(folder)];
    if (entries == null) return 'no-folder';
    for (final entry in entries) {
      if (entry.name.toLowerCase() == name.toLowerCase()) {
        return entry.attributes & attrDirectory != 0 ? 'dir' : 'file';
      }
    }
    return 'no-file';
  }

  FakeEntry entry(String path) {
    final (folder, name) = _splitPath(path);
    return folders[_key(folder)]!.firstWhere((e) => e.name.toLowerCase() == name.toLowerCase());
  }
}

/// A 124-byte directory record in the spec's layout.
Uint8List encodeDirRecord(FakeEntry entry) {
  final record = Uint8List(dirRecordLen);
  final view = ByteData.sublistView(record);
  view.setUint32(0, entry.data.length, Endian.little);
  view.setUint32(4, entry.rawDatetime, Endian.little);
  view.setUint32(8, entry.extraU32, Endian.little);
  record[12] = entry.attributes;
  for (final (offset, width, text) in [
    (0x0E, 64, entry.name),
    (0x4E, 18, entry.col1),
    (0x60, 12, entry.col2),
    (0x6C, 13, entry.col3),
  ]) {
    final raw = text.codeUnits.take(width - 1).toList();
    record.setRange(offset, offset + raw.length, raw);
  }
  return record;
}

/// fnmatch for the two wildcards the tests use.
bool _globMatch(String name, String pattern) {
  final regex = StringBuffer('^');
  for (final ch in pattern.split('')) {
    regex.write(switch (ch) {
      '*' => '.*',
      '?' => '.',
      _ => RegExp.escape(ch),
    });
  }
  regex.write(r'$');
  return RegExp(regex.toString()).hasMatch(name);
}

/// One valid request the device received.
class FakeRequest {
  FakeRequest(this.command, this.payload);
  final int command;
  final Uint8List payload;

  /// (command, payload as latin-1 text): comparable with `equals`.
  (int, String) get asText => (command, String.fromCharCodes(payload));
}

/// Device side of the byte stream. Use it as the transport of a FrameSession,
/// or behind a fake USB link through [deviceWrite] and [takeToHost].
class FakeAutoCalDevice implements Transport {
  FakeAutoCalDevice({
    this.longHeader = true,
    this.mismatch = 'silence',
    this.requireNul = false,
    this.eofMode = 'zero',
    Uint8List? model,
    this.firmware = const [0x00, 2, 8, 222],
    this.pingState = 0x01,
    this.reportedSize,
    this.sizeReply,
    this.listingEndError = errNotFound,
    this.readErrorAfter,
    this.readErrorCode = 0x0193,
    this.dribble = 0,
  }) : model = model ?? ascii('ACV2');

  /// Header form this firmware speaks.
  final bool longHeader;

  /// Answer to a frame in the other header form: "silence" or "error".
  final String mismatch;

  /// Reject path strings without a trailing 00.
  final bool requireNul;

  /// READ at end of file: "zero" (0-byte reply) or "error" (0x0189).
  final String eofMode;
  final Uint8List model;
  final List<int> firmware;
  final int pingState;

  /// Make SIZE report something other than the real length.
  final int? reportedSize;

  /// Answer SIZE with this payload instead of a 4-byte count.
  final Uint8List? sizeReply;

  /// What FINDNEXT answers at the end of a listing.
  final int listingEndError;

  /// After this many file bytes, READ answers [readErrorCode].
  final int? readErrorAfter;
  final int readErrorCode;

  /// If set, read() returns at most this many bytes per call.
  final int dribble;

  final Map<int, FakeVolume> volumes = {volumeConfig: FakeVolume(), volumeData: FakeVolume()};
  FakeVolume? activeVolume;
  List<Uint8List> matches = [];
  Uint8List? openData;
  int readPos = 0;

  final List<int> _toHost = [];
  final List<int> _fromHost = [];
  bool isOpen = false;
  int purges = 0;

  /// Every valid request, in order.
  final List<FakeRequest> received = [];

  /// Every frame consumed, in either header form.
  final List<Uint8List> consumed = [];

  /// Raw bytes of every valid request frame.
  final List<Uint8List> frames = [];

  // Fault injection
  final Set<int> mute = {}; // commands that get no reply at all
  final Map<int, int> errorOverride = {}; // command -> error code to answer with
  Uint8List garbageBeforeNextReply = Uint8List(0);
  Uint8List? garbageBeforeEveryReply;
  int? staleBeforeNextReply; // command code of an unsolicited frame
  bool corruptCrcOfNextReply = false;

  /// Called after each valid request has been handled.
  void Function(FakeRequest request)? onRequest;

  FakeVolume get config => volumes[volumeConfig]!;
  FakeVolume get data => volumes[volumeData]!;

  List<int> commandsReceived() => [for (final r in received) r.command];
  List<(int, String)> receivedText() => [for (final r in received) r.asText];
  List<String> payloadsOf(int command) => [
    for (final r in received)
      if (r.command == command) String.fromCharCodes(r.payload),
  ];

  // ----- transport side -------------------------------------------------

  @override
  Future<void> open() async => isOpen = true;

  @override
  Future<void> close() async => isOpen = false;

  @override
  Future<void> purge() async {
    purges += 1;
    _toHost.clear();
    _fromHost.clear();
  }

  @override
  Future<Map<String, String>> describe() async => {'usbId': 'fake:fake', 'mode': 'fake device'};

  @override
  Future<Uint8List> read(int count, int timeoutMs) async =>
      takeToHost(dribble > 0 && dribble < count ? dribble : count);

  @override
  Future<void> write(Uint8List data, int timeoutMs) async => deviceWrite(data);

  /// Bytes the device has queued for the host, at most [max].
  Uint8List takeToHost([int? max]) {
    final n = max == null || max > _toHost.length ? _toHost.length : max;
    final out = Uint8List.fromList(_toHost.sublist(0, n));
    _toHost.removeRange(0, n);
    return out;
  }

  /// Bytes from the host arrive at the device.
  void deviceWrite(Uint8List data) {
    _fromHost.addAll(data);
    while (_consumeOneFrame()) {}
  }

  // ----- device side ------------------------------------------------------

  static int? _frameLen(List<int> buf, bool long) {
    final headerLen = long ? longHeaderLen : shortHeaderLen;
    if (buf.length < headerLen + 2) return null;
    final payloadLen = buf[headerLen - 2] | (buf[headerLen - 1] << 8);
    return headerLen + payloadLen + 2;
  }

  static bool _crcOk(List<int> buf, int frameLen) =>
      (buf[frameLen - 2] | (buf[frameLen - 1] << 8)) == crc16Arc(buf.sublist(0, frameLen - 2));

  bool _consumeOneFrame() {
    final buf = _fromHost;
    if (buf.length < 2) return false;
    if (buf[0] != 0x01 || buf[1] != 0x54) {
      buf.clear(); // garbage: the device drops it
      return false;
    }

    final command = buf.length >= 4 ? buf[2] | (buf[3] << 8) : 0;
    final ownLen = _frameLen(buf, longHeader);
    final otherLen = _frameLen(buf, !longHeader);

    if (ownLen != null && buf.length >= ownLen && _crcOk(buf, ownLen)) {
      final frame = Uint8List.fromList(buf.sublist(0, ownLen));
      buf.removeRange(0, ownLen);
      consumed.add(frame);
      _handle(frame);
      return true;
    }
    if (otherLen != null && buf.length >= otherLen && _crcOk(buf, otherLen)) {
      // A valid frame in the header form this firmware does not speak.
      consumed.add(Uint8List.fromList(buf.sublist(0, otherLen)));
      buf.removeRange(0, otherLen);
      if (mismatch == 'error') _replyError(command, errBadCrc);
      return true;
    }
    if (ownLen == null || buf.length < ownLen) return false; // wait for the rest
    buf.removeRange(0, ownLen); // a complete frame in our own form with a bad CRC
    _replyError(command, errBadCrc);
    return true;
  }

  void _replyError(int command, int errorCode) =>
      send(buildErrorReplyFrame(command, errorCode, longHeader: longHeader));

  /// Queue one reply frame for the host, applying any injected faults.
  void send(Uint8List reply) {
    if (corruptCrcOfNextReply) {
      reply = Uint8List.fromList(reply);
      reply[reply.length - 3] ^= 0xFF; // first CRC byte
      corruptCrcOfNextReply = false;
    }
    final every = garbageBeforeEveryReply;
    if (every != null) _toHost.addAll(every);
    if (garbageBeforeNextReply.isNotEmpty) {
      _toHost.addAll(garbageBeforeNextReply);
      garbageBeforeNextReply = Uint8List(0);
    }
    final stale = staleBeforeNextReply;
    if (stale != null) {
      staleBeforeNextReply = null;
      _toHost.addAll(buildReplyFrame(stale, payload: bytes([0]), longHeader: longHeader));
    }
    _toHost.addAll(reply);
  }

  void _handle(Uint8List frame) {
    final headerLen = longHeader ? longHeaderLen : shortHeaderLen;
    final command = frame[2] | (frame[3] << 8);
    final payload = Uint8List.fromList(frame.sublist(headerLen, frame.length - 2));
    final request = FakeRequest(command, payload);
    received.add(request);
    frames.add(frame);

    if (mute.contains(command)) {
      // no reply at all
    } else if (errorOverride.containsKey(command)) {
      _replyError(command, errorOverride[command]!);
    } else {
      final (replyPayload, errorCode) = _execute(command, payload);
      if (errorCode == null) {
        send(buildReplyFrame(command, payload: replyPayload, longHeader: longHeader));
      } else {
        _replyError(command, errorCode);
      }
    }
    onRequest?.call(request);
  }

  /// Decode a path string; null when this firmware insists on a trailing 00.
  String? _string(Uint8List payload) {
    if (requireNul && (payload.isEmpty || payload.last != 0)) return null;
    var end = payload.length;
    while (end > 0 && payload[end - 1] == 0) {
      end--;
    }
    return String.fromCharCodes(payload.sublist(0, end));
  }

  String _lookup(String path) => activeVolume?.lookup(path) ?? 'no-folder';

  (Uint8List, int?) _execute(int command, Uint8List payload) {
    final none = Uint8List(0);
    switch (command) {
      case Command.pingSelf:
        return (bytes([pingState]), null);
      case Command.getModel:
        return (model, null);
      case Command.getAppVer:
        return (bytes(firmware), null);
      case Command.volume:
        if (payload.length != 1 || (payload[0] != 1 && payload[0] != 2)) {
          return (none, errParameterRange);
        }
        activeVolume = volumes[payload[0]];
        return (none, null);
      case Command.findNext:
        if (matches.isEmpty) return (none, listingEndError); // end of a listing is an error reply
        return (matches.removeAt(0), null);
      case Command.close:
        final wasOpen = openData != null;
        openData = null;
        readPos = 0;
        // The spec does not know yet whether CLOSE with nothing open is an error.
        return (none, wasOpen ? null : errFileNotOpen);
      case Command.read:
        final data = openData;
        if (data == null) return (none, errFileNotOpen);
        final count = payload[0] | (payload[1] << 8);
        if (readErrorAfter != null && readPos >= readErrorAfter!) {
          return (none, readErrorCode); // cut the copy short with another error
        }
        final end = readPos + count < data.length ? readPos + count : data.length;
        final chunk = Uint8List.fromList(data.sublist(readPos, end));
        readPos = end;
        if (chunk.isEmpty && eofMode == 'error') return (none, errEndOfFile);
        return (chunk, null);
    }

    // The remaining commands carry a path string.
    final text = _string(payload);
    if (text == null) return (none, errInvalidName);
    switch (command) {
      case Command.findFirst:
        return _findFirst(text);
      case Command.open:
        return _open(text);
      case Command.size:
        return _size(text);
    }
    return (none, errUnknownAction);
  }

  static const Map<String, int> _lookupErrors = {
    'no-folder': errInvalidFolder,
    'no-file': errNotFound,
    'dir': errInvalidName,
  };

  (Uint8List, int?) _findFirst(String text) {
    final (folder, pattern) = _splitPath(text);
    final volume = activeVolume;
    if (volume == null || !volume.folders.containsKey(_key(folder))) {
      return (Uint8List(0), errInvalidFolder);
    }
    // "*.*" lists everything, as it does on Windows: a folder name needs no dot.
    final everything = pattern == '*.*';
    matches = [
      for (final entry in volume.folders[_key(folder)]!)
        if (everything || _globMatch(entry.name.toLowerCase(), pattern.toLowerCase()))
          encodeDirRecord(entry),
    ];
    if (matches.isEmpty) return (Uint8List(0), errNotFound);
    return (matches.removeAt(0), null);
  }

  (Uint8List, int?) _open(String text) {
    final sep = text.lastIndexOf(':');
    final path = sep < 0 ? '' : text.substring(0, sep);
    final mode = sep < 0 ? text : text.substring(sep + 1);
    if (path.isEmpty || mode != 'r') return (Uint8List(0), errAccessDenied);
    final kind = _lookup(path);
    final error = _lookupErrors[kind];
    if (error != null) return (Uint8List(0), error);
    openData = activeVolume!.entry(path).data;
    readPos = 0;
    return (Uint8List(0), null);
  }

  (Uint8List, int?) _size(String text) {
    final kind = _lookup(text);
    final error = _lookupErrors[kind];
    if (error != null) return (Uint8List(0), error);
    if (sizeReply != null) return (sizeReply!, null);
    return (u32le(reportedSize ?? activeVolume!.entry(text).data.length), null);
  }
}

/// The conftest.py file system: a few folders and files on both volumes.
FakeAutoCalDevice makeDevice({
  bool longHeader = true,
  String mismatch = 'silence',
  bool requireNul = false,
  String eofMode = 'zero',
  Uint8List? model,
  int? reportedSize,
  Uint8List? sizeReply,
  int listingEndError = errNotFound,
  int? readErrorAfter,
  int readErrorCode = 0x0193,
  int dribble = 0,
}) {
  final device = FakeAutoCalDevice(
    longHeader: longHeader,
    mismatch: mismatch,
    requireNul: requireNul,
    eofMode: eofMode,
    model: model,
    reportedSize: reportedSize,
    sizeReply: sizeReply,
    listingEndError: listingEndError,
    readErrorAfter: readErrorAfter,
    readErrorCode: readErrorCode,
    dribble: dribble,
  );
  const scanPath = r'\EFILive\Scan';
  final scan = device.data
    ..addFolder(scanPath)
    ..addSubdir(scanPath, '.')
    ..addSubdir(scanPath, '..')
    ..addSubdir(scanPath, 'Archive')
    ..addSubdir(scanPath, 'Empty');
  scan
    ..addFile(scanPath, FakeEntry('HIDDEN.dat', data: ascii('secret'), attributes: 0x02))
    ..addFile(scanPath, FakeEntry('SYS.dat', data: ascii('sys'), attributes: 0x04))
    ..addFile(
      scanPath,
      FakeEntry(
        'LOG001.efi',
        data: bigData,
        rawDatetime: 0x598D6000,
        extraU32: 7,
        col1: '1G1YY22G965100001',
        col2: 'LS3',
        col3: 'E38',
      ),
    )
    ..addFile(scanPath, FakeEntry('SMALL.efi', data: smallData))
    ..addFile(scanPath, FakeEntry('EMPTY.efi'))
    ..addFile(r'\EFILive\Scan\Archive', FakeEntry('OLD.ctz', data: payloadData(300)))
    ..addFolder(r'\EFILive\Tune')
    ..addFile(r'\EFILive\Tune', FakeEntry('stock.ctz', data: payloadData(5000)))
    ..addFolder(r'\EFILive\Trace')
    ..addFile(r'\EFILive\Trace', FakeEntry('run.xalm', data: payloadData(200)));

  device.config
    ..addFolder(r'\EFILive\Config')
    ..addFile(r'\EFILive\Config', FakeEntry('Options.txt', data: ascii('option=1\r\n')));
  return device;
}

/// A FrameSession over an opened fake device, plus the device for inspection.
(FrameSession, FakeAutoCalDevice) makeSession({
  FakeAutoCalDevice? device,
  HeaderMode headerMode = HeaderMode.auto,
  StringMode stringMode = StringMode.auto,
  FrameLogger? logger,
}) {
  final dev = device ?? makeDevice();
  dev.isOpen = true;
  return (FrameSession(dev, headerMode: headerMode, stringMode: stringMode, logger: logger), dev);
}
