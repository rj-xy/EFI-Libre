// Ports cli/src/efi/protocol.py: the wire protocol for EFILive AutoCal V2
// file transfer.
//
// CRC-16/ARC, request framing (12-byte long and 8-byte short headers), a strict
// read-only command allow-list, error-reply decoding and directory-record
// parsing, as described in docs/autocal-v2-file-transfer-spec.md. No USB or UI
// code in here.
//
// buildRequest() is the only function in the app that builds a frame for the
// device. Its allow-list (_validateRequestSafety) is the single safety gate.

import 'dart:typed_data';

import 'errors.dart';

const int frameSof = 0x01;
const int dirRequest = 0x54; // ASCII 'T'
const int dirReply = 0x52; // ASCII 'R'
const int errorReplyCmd = 0xFF00;

const int longHeaderLen = 12;
const int shortHeaderLen = 8;
const int replyTrailerLen = 3; // 2-byte CRC plus 1 trailing byte that the host ignores

const int maxPayloadLen = 0xC000; // 49,152: a reply length above this is a protocol error
const int defaultSlot = 7; // HAPI numbers AutoCal devices 7-11 (FlashScan 2-6)
const int defaultReadBlockSize = 16384; // what Explorer asks READ for

const int volumeConfig = 0x01; // \EFILive\Config
const int volumeData = 0x02; // \EFILive\Scan, \EFILive\Tune, \EFILive\Trace

const int dirRecordLen = 124;
const int attrHidden = 0x02;
const int attrSystem = 0x04;
const int attrDirectory = 0x10;

// HAPI clamps every FTDI read timeout to 250-65,535 ms and gives up writing after 1,000 ms.
const int minTimeoutMs = 250;
const int maxTimeoutMs = 65535;
const int recommendedTimeoutMs = 5000; // "5,000 ms per reply" recommended for the Linux tool
const int writeTimeoutMs = 1000;

const Map<String, String> modelNames = {
  'ACV2': 'EFILive AutoCal V2',
  'FSV2': 'EFILive FlashScan V2',
};
const String autocalModel = 'ACV2';

/// Link errors that mean "I could not parse the frame you sent": no CRC, bad
/// CRC, wrong parameter count, message too short, message too long. HAPI
/// treats "no valid reply" to the first PING_SELF as the signal to retry with
/// the short header; these are the error replies that amount to the same
/// thing. Busy (0x010C), locked (0x010B) and not-linked (0x010D) are real
/// answers and are not in the set.
const Set<int> frameRejectedErrorCodes = {0x0103, 0x0104, 0x0105, 0x0107, 0x0108};

/// Every command this tool may transmit. There is no way to add to it at run time.
abstract final class Command {
  static const int pingSelf = 0x8100;
  static const int getModel = 0x8201;
  static const int getAppVer = 0x8205;
  static const int open = 0x8506;
  static const int close = 0x8507;
  static const int read = 0x8508;
  static const int findFirst = 0x850B;
  static const int findNext = 0x850C;
  static const int size = 0x850D;
  static const int volume = 0x850F;
}

const Map<int, String> _commandNames = {
  Command.pingSelf: 'PING_SELF',
  Command.getModel: 'GETMODEL',
  Command.getAppVer: 'GETAPPVER',
  Command.open: 'OPEN',
  Command.close: 'CLOSE',
  Command.read: 'READ',
  Command.findFirst: 'FINDFIRST',
  Command.findNext: 'FINDNEXT',
  Command.size: 'SIZE',
  Command.volume: 'VOLUME',
};

/// The read-only allow-list: exactly the ten commands in [Command].
const Set<int> allowedCommands = {
  Command.pingSelf,
  Command.getModel,
  Command.getAppVer,
  Command.open,
  Command.close,
  Command.read,
  Command.findFirst,
  Command.findNext,
  Command.size,
  Command.volume,
};

const Set<int> _emptyPayloadCommands = {
  Command.pingSelf,
  Command.getModel,
  Command.getAppVer,
  Command.findNext,
  Command.close,
};
const Set<int> _stringCommands = {Command.findFirst, Command.size};

/// Per-command timeouts from the spec's command table, in milliseconds.
const Map<int, int> specTimeoutsMs = {
  Command.pingSelf: 5000,
  Command.getModel: 5000,
  Command.getAppVer: 100,
  Command.volume: 10000,
  Command.findFirst: 2500,
  Command.findNext: 2500,
  Command.open: 10000,
  Command.size: 12500,
  Command.read: 2500,
  Command.close: 10000,
};

/// Human-readable command name for logs and error messages.
String commandName(int cmd) {
  if (cmd == errorReplyCmd) return 'ERROR';
  return _commandNames[cmd] ?? hex4(cmd);
}

/// Clamp a timeout to HAPI's 250-65,535 ms range.
int clampTimeoutMs(int timeoutMs) => timeoutMs.clamp(minTimeoutMs, maxTimeoutMs);

/// Reply timeout for one command.
///
/// An explicit override wins. Otherwise the spec's per-command value is raised
/// to the recommended 5,000 ms floor, so a slow flash file system is not cut off.
int commandTimeoutMs(int cmd, {int? overrideMs}) {
  if (overrideMs != null) return clampTimeoutMs(overrideMs);
  final spec = specTimeoutsMs[cmd] ?? 0;
  return clampTimeoutMs(spec > recommendedTimeoutMs ? spec : recommendedTimeoutMs);
}

/// Reflected CRC-16 table for polynomial 0xA001 (0x8005 reflected).
final List<int> crc16ArcTable = List<int>.unmodifiable(
  List<int>.generate(256, (i) {
    var crc = i;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1;
    }
    return crc;
  }),
);

/// CRC-16/ARC: poly 0x8005 (reflected 0xA001), init 0x0000, refin/refout, no xorout.
int crc16Arc(List<int> data) {
  var crc = 0;
  final table = crc16ArcTable;
  for (final byte in data) {
    crc = (crc >> 8) ^ table[(crc ^ byte) & 0xFF];
  }
  return crc;
}

/// Bytes as lowercase hex separated by single spaces: `01 54 0f 85`.
String formatHex(List<int> data) => data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

/// Path strings must be printable ASCII with at most one trailing NUL.
void _rejectNonAsciiPayload(int cmd, Uint8List payload) {
  final body = payload.isNotEmpty && payload.last == 0
      ? payload.sublist(0, payload.length - 1)
      : payload;
  if (body.any((byte) => byte < 0x20 || byte > 0x7E)) {
    throw DisallowedCommandException(
      '${commandName(cmd)} payload must be printable ASCII: ${formatHex(payload)}',
    );
  }
}

/// Enforce the read-only allow-list and the safe payload for each command.
void _validateRequestSafety(int cmd, Uint8List payload) {
  if (!allowedCommands.contains(cmd)) {
    throw DisallowedCommandException(
      'Refusing to build a frame for command ${hex4(cmd)}: not on the read-only allow-list',
    );
  }
  if (payload.length > maxPayloadLen) {
    throw ProtocolException(
      'Request payload of ${payload.length} bytes exceeds the $maxPayloadLen byte limit',
    );
  }

  if (_emptyPayloadCommands.contains(cmd) && payload.isNotEmpty) {
    throw ProtocolException('${commandName(cmd)} takes no payload');
  }

  if (cmd == Command.volume) {
    if (payload.length != 1 || (payload[0] != volumeConfig && payload[0] != volumeData)) {
      throw DisallowedCommandException(
        'VOLUME payload must be 0x01 (CONFIG) or 0x02 (DATA), got ${formatHex(payload)}',
      );
    }
  } else if (cmd == Command.open) {
    _rejectNonAsciiPayload(cmd, payload);
    var text = String.fromCharCodes(payload);
    if (text.endsWith('\x00')) text = text.substring(0, text.length - 1);
    final sep = text.lastIndexOf(':');
    if (sep <= 0) {
      // No ':' at all, or nothing before it.
      throw DisallowedCommandException("OPEN payload must be '<path>:r'");
    }
    final mode = text.substring(sep + 1);
    if (mode != 'r') {
      throw DisallowedCommandException(
        "Refusing OPEN with mode '$mode': only read mode 'r' is allowed",
      );
    }
  } else if (_stringCommands.contains(cmd)) {
    _rejectNonAsciiPayload(cmd, payload);
  } else if (cmd == Command.read) {
    if (payload.length != 2) {
      throw ProtocolException('READ payload must be a 2-byte count, got ${payload.length} bytes');
    }
    final count = payload[0] | (payload[1] << 8);
    if (count < 1 || count > maxPayloadLen) {
      throw ProtocolException('READ byte count must be 1-$maxPayloadLen, got $count');
    }
  }
}

/// Build one complete request frame: header, payload, CRC-16/ARC (low byte first).
///
/// The only place in the app where a frame for the device is built. Throws
/// [DisallowedCommandException] for anything not on the read-only allow-list.
Uint8List buildRequest(
  int cmd, {
  Uint8List? payload,
  int slot = defaultSlot,
  bool longHeader = true,
  int arg = 0,
}) {
  payload ??= Uint8List(0);
  _validateRequestSafety(cmd, payload);
  if (slot < 0 || slot > 0xFF) {
    throw RangeError('Slot byte must be 0-255, got $slot');
  }
  if (arg < 0 || arg > 0xFFFFFFFF) {
    throw RangeError('Header argument must fit in 32 bits, got $arg');
  }

  final headerLen = longHeader ? longHeaderLen : shortHeaderLen;
  final frame = Uint8List(headerLen + payload.length + 2);
  final view = ByteData.sublistView(frame);
  frame[0] = frameSof;
  frame[1] = dirRequest;
  view.setUint16(2, cmd, Endian.little);
  frame[4] = slot;
  frame[5] = 0x00;
  if (longHeader) view.setUint32(6, arg, Endian.little);
  view.setUint16(headerLen - 2, payload.length, Endian.little);
  frame.setRange(headerLen, headerLen + payload.length, payload);
  final bodyLen = headerLen + payload.length;
  view.setUint16(bodyLen, crc16Arc(Uint8List.sublistView(frame, 0, bodyLen)), Endian.little);
  return frame;
}

/// Header size for the long (12) or short (8) header.
int headerLength({required bool longHeader}) => longHeader ? longHeaderLen : shortHeaderLen;

/// Parsed reply header.
class ReplyHeader {
  const ReplyHeader({
    required this.command,
    required this.slot,
    required this.arg,
    required this.payloadLen,
    required this.longHeader,
  });
  final int command;
  final int slot;
  final int arg;
  final int payloadLen;
  final bool longHeader;
}

/// A complete reply: header, payload, CRC and the trailing byte.
class ReplyFrame {
  const ReplyFrame({
    required this.command,
    required this.slot,
    required this.arg,
    required this.payload,
    required this.crc,
    required this.trailingByte,
    required this.longHeader,
    required this.raw,
  });
  final int command;
  final int slot;
  final int arg;
  final Uint8List payload;
  final int crc;
  final int trailingByte;
  final bool longHeader;
  final Uint8List raw;
}

/// Payload of a 0xFF00 error reply.
class ErrorReply {
  const ErrorReply({required this.errorCode, required this.failedCommand});
  final int errorCode;

  /// Null with the short header, which carries only the error code.
  final int? failedCommand;
}

/// Parse the first 12 (long) or 8 (short) bytes of a reply.
ReplyHeader parseReplyHeader(Uint8List header, {bool longHeader = true}) {
  final expectedLen = headerLength(longHeader: longHeader);
  if (header.length != expectedLen) {
    throw ProtocolException('Reply header is ${header.length} bytes, expected $expectedLen');
  }
  if (header[0] != frameSof || header[1] != dirReply) {
    throw ProtocolException('Reply starts with ${formatHex(header.sublist(0, 2))}, expected 01 52');
  }
  final view = ByteData.sublistView(header);
  final cmd = view.getUint16(2, Endian.little);
  final slot = header[4];
  final arg = longHeader ? view.getUint32(6, Endian.little) : 0;
  final payloadLen = view.getUint16(expectedLen - 2, Endian.little);

  if (payloadLen > maxPayloadLen) {
    throw ProtocolException(
      'Reply payload length $payloadLen is above the $maxPayloadLen protocol limit',
    );
  }
  return ReplyHeader(
    command: cmd,
    slot: slot,
    arg: arg,
    payloadLen: payloadLen,
    longHeader: longHeader,
  );
}

/// Check a complete reply's CRC and split it into its parts.
ReplyFrame verifyReplyCrc(Uint8List frameBytes, {required bool longHeader}) {
  final headerLen = headerLength(longHeader: longHeader);
  final hdr = parseReplyHeader(
    Uint8List.sublistView(frameBytes, 0, headerLen.clamp(0, frameBytes.length)),
    longHeader: longHeader,
  );
  final payloadEnd = headerLen + hdr.payloadLen;
  if (frameBytes.length != payloadEnd + replyTrailerLen) {
    throw ProtocolException(
      'Reply frame is ${frameBytes.length} bytes, expected ${payloadEnd + replyTrailerLen}',
    );
  }

  final receivedCrc = frameBytes[payloadEnd] | (frameBytes[payloadEnd + 1] << 8);
  final computedCrc = crc16Arc(Uint8List.sublistView(frameBytes, 0, payloadEnd));
  if (receivedCrc != computedCrc) {
    throw CrcException(
      'Reply CRC for ${commandName(hdr.command)} is ${hex4(receivedCrc)}, '
      'computed ${hex4(computedCrc)}',
    );
  }

  return ReplyFrame(
    command: hdr.command,
    slot: hdr.slot,
    arg: hdr.arg,
    payload: Uint8List.fromList(frameBytes.sublist(headerLen, payloadEnd)),
    crc: receivedCrc,
    trailingByte: frameBytes.last,
    longHeader: longHeader,
    raw: Uint8List.fromList(frameBytes),
  );
}

/// Decode a 0xFF00 reply payload.
ErrorReply parseErrorPayload(Uint8List payload, {bool longHeader = true}) {
  if (longHeader) {
    if (payload.length < 4) {
      throw ProtocolException(
        'Error reply payload is ${payload.length} bytes, expected 4 (command, error code)',
      );
    }
    return ErrorReply(
      failedCommand: payload[0] | (payload[1] << 8),
      errorCode: payload[2] | (payload[3] << 8),
    );
  }
  if (payload.length < 2) {
    throw ProtocolException(
      'Error reply payload is ${payload.length} bytes, expected 2 (error code)',
    );
  }
  return ErrorReply(errorCode: payload[0] | (payload[1] << 8), failedCommand: null);
}

/// Encode a path as ASCII bytes, optionally with the trailing 00 terminator.
///
/// Throws [InvalidPathException] for anything but printable ASCII.
Uint8List encodeAsciiString(String text, {bool nulTerminated = false}) {
  for (final unit in text.runes) {
    if (unit < 0x20 || unit > 0x7E) {
      throw InvalidPathException(
        "Path contains a character that cannot be sent ('${String.fromCharCode(unit)}'); "
        'use printable ASCII only',
      );
    }
  }
  return Uint8List.fromList([...text.codeUnits, if (nulTerminated) 0]);
}

/// Accept '/EFILive/Scan' or '\EFILive\Scan' and return the backslash form.
String normalizeRemotePath(String remotePath) {
  if (remotePath.isEmpty) {
    throw InvalidPathException('Remote path must not be empty');
  }
  var normalized = remotePath.replaceAll('/', r'\');
  encodeAsciiString(normalized);
  if (!normalized.startsWith(r'\')) normalized = '\\$normalized';
  while (normalized.length > 1 && normalized.endsWith(r'\')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

/// Pick the volume byte from the path prefix: 01 for \EFILive\Config, 02 for DATA folders.
int volumeForPath(String remotePath) {
  final lower = normalizeRemotePath(remotePath).toLowerCase();
  if (lower == r'\efilive\config' || lower.startsWith(r'\efilive\config\')) {
    return volumeConfig;
  }
  for (final dataFolder in const [r'\efilive\scan', r'\efilive\tune', r'\efilive\trace']) {
    if (lower == dataFolder || lower.startsWith('$dataFolder\\')) return volumeData;
  }
  throw InvalidPathException(
    "Cannot tell which volume holds '$remotePath'. Known prefixes: \\EFILive\\Config "
    '(volume 1), \\EFILive\\Scan, \\EFILive\\Tune, \\EFILive\\Trace (volume 2). '
    'Choose volume 1 or volume 2 explicitly.',
  );
}

/// Explorer's listing pattern: the folder followed by '/*.*' (forward slash).
String buildFindfirstPattern(String folder) {
  if (folder.contains('*') || folder.contains('?')) return normalizeRemotePath(folder);
  final norm = normalizeRemotePath(folder);
  return norm == r'\' ? r'\*.*' : '$norm/*.*';
}

/// Decode a NUL-terminated 8-bit (latin-1) string slice.
String _decodeCstr(List<int> buf) {
  final end = buf.indexOf(0);
  return String.fromCharCodes(end == -1 ? buf : buf.sublist(0, end));
}

/// One 124-byte FINDFIRST/FINDNEXT record.
class DirectoryEntry {
  const DirectoryEntry({
    required this.name,
    required this.size,
    required this.attributes,
    required this.rawDatetime,
    required this.extraU32,
    required this.col1,
    required this.col2,
    required this.col3,
  });

  final String name;
  final int size;
  final int attributes;
  final int rawDatetime;
  final int extraU32;
  final String col1;
  final String col2;
  final String col3;

  bool get isDir => attributes & attrDirectory != 0;
  bool get isHidden => attributes & attrHidden != 0;
  bool get isSystem => attributes & attrSystem != 0;
  bool get isDotEntry => name == '.' || name == '..';

  /// "D", "H", "S" for directory, hidden, system; "-" when none is set.
  String get attrFlags {
    final flags = '${isDir ? 'D' : ''}${isHidden ? 'H' : ''}${isSystem ? 'S' : ''}';
    return flags.isEmpty ? '-' : flags;
  }

  @override
  bool operator ==(Object other) =>
      other is DirectoryEntry &&
      other.name == name &&
      other.size == size &&
      other.attributes == attributes &&
      other.rawDatetime == rawDatetime &&
      other.extraU32 == extraU32 &&
      other.col1 == col1 &&
      other.col2 == col2 &&
      other.col3 == col3;

  @override
  int get hashCode => Object.hash(name, size, attributes, rawDatetime, extraU32, col1, col2, col3);

  @override
  String toString() => 'DirectoryEntry($name, $size bytes, $attrFlags)';
}

/// Parse a directory record. Explorer zero-fills short replies and copies at most 124 bytes.
DirectoryEntry parseDirectoryRecord(Uint8List payload) {
  final buf = Uint8List(dirRecordLen)..setRange(0, payload.length.clamp(0, dirRecordLen), payload);
  final view = ByteData.sublistView(buf);
  return DirectoryEntry(
    name: _decodeCstr(buf.sublist(0x0E, 0x4E)),
    size: view.getUint32(0, Endian.little),
    attributes: buf[12],
    rawDatetime: view.getUint32(4, Endian.little),
    extraU32: view.getUint32(8, Endian.little),
    col1: _decodeCstr(buf.sublist(0x4E, 0x60)),
    col2: _decodeCstr(buf.sublist(0x60, 0x6C)),
    col3: _decodeCstr(buf.sublist(0x6C, 0x79)),
  );
}

/// GETAPPVER reply: byte 0 unused, 1 major, 2 minor, 3 build.
class FirmwareVersion {
  const FirmwareVersion({required this.major, required this.minor, required this.build});
  final int major;
  final int minor;
  final int build;

  @override
  String toString() =>
      '$major.${minor.toString().padLeft(2, '0')}.${build.toString().padLeft(3, '0')}';

  @override
  bool operator ==(Object other) =>
      other is FirmwareVersion &&
      other.major == major &&
      other.minor == minor &&
      other.build == build;

  @override
  int get hashCode => Object.hash(major, minor, build);
}

/// GETMODEL reply as (model code, full name). HAPI trims surrounding whitespace.
(String, String) parseModelReply(Uint8List payload) {
  final code = _decodeCstr(payload).trim();
  return (code, modelNames[code] ?? 'unknown model');
}

/// Parse the 4-byte GETAPPVER reply.
FirmwareVersion parseAppVersionReply(Uint8List payload) {
  if (payload.length < 4) {
    throw ProtocolException('Firmware version reply is ${payload.length} bytes, expected 4');
  }
  return FirmwareVersion(major: payload[1], minor: payload[2], build: payload[3]);
}

/// Parse a SIZE reply if it has the guessed 4-byte u32 LE layout, else null.
///
/// The spec marks SIZE's reply TBD (Explorer sends SIZE but never reads it).
int? parseSizeReply(Uint8List payload) {
  if (payload.length != 4) return null;
  return ByteData.sublistView(payload).getUint32(0, Endian.little);
}
