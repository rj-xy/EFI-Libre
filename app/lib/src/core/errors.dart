// Ports cli/src/efi/errors.py: exception types and the device error codes
// from the AutoCal V2 file transfer spec.

import 'dart:typed_data';

/// Device error codes the file tool can meet (spec: Errors and timeouts).
const Map<int, String> deviceErrorCodes = {
  // Link and command errors, 0x0100-0x010F
  0x0103: 'no CRC',
  0x0104: 'bad CRC',
  0x0105: 'wrong parameter count',
  0x0106: 'parameter out of range',
  0x0107: 'message too short',
  0x0108: 'message too long',
  0x0109: 'unknown command group',
  0x010A: 'unknown command action',
  0x010B: 'device locked by user PIN',
  0x010C: 'device busy (logging or flashing)',
  0x010D: 'AutoCal not linked to a FlashScan',
  // Firmware internal errors, 0x00C1-0x00D6
  0x00C2: 'sequence error',
  0x00D2: 'resource busy',
  0x00D3: 'internal timeout',
  0x00D6: 'resource not open',
  // File system errors, 0x0180-0x019C
  0x0182: 'file system not formatted',
  0x0183: 'invalid folder',
  0x0184: 'invalid name',
  0x0185: 'file or folder not found',
  0x0188: 'file not open',
  0x0189: 'end of file',
  0x018C: 'file locked',
  0x018D: 'access denied',
  0x018F: 'file system not initialised',
  0x0190: 'SD card removed',
  0x0193: 'read failure',
  0x0196: 'file system busy',
  // SD card hardware errors, 0x0401-0x0418
  0x0402: 'no SD card',
  0x0407: 'SD card read error',
  0x0408: 'SD card timeout',
};

const List<(int, int, String)> _errorRanges = [
  (0x0100, 0x010F, 'link or command error'),
  (0x00C1, 0x00D6, 'firmware internal error'),
  (0x0180, 0x019C, 'file system error'),
  (0x0401, 0x0418, 'SD card hardware error'),
];

const int errBadCrc = 0x0104;
const int errEndOfFile = 0x0189;
const int errInvalidFolder = 0x0183;
const int errInvalidName = 0x0184;
const int errNotFound = 0x0185;
const int errFileNotOpen = 0x0188;
const int errAccessDenied = 0x018D;

/// An error reply with one of these codes to a string without a trailing 00
/// means "retry once with the 00 appended" (spec: Strings).
const Set<int> stringRetryErrorCodes = {errInvalidFolder, errInvalidName, errNotFound};

/// Human-readable meaning of a device error code.
String describeDeviceError(int errorCode) {
  final known = deviceErrorCodes[errorCode];
  if (known != null) return known;
  for (final (low, high, label) in _errorRanges) {
    if (low <= errorCode && errorCode <= high) return label;
  }
  return 'unknown device error';
}

/// `0x0185` style: four upper-case hex digits.
String hex4(int value) => '0x${value.toRadixString(16).toUpperCase().padLeft(4, '0')}';

/// Base error for all AutoCal failures.
class AutoCalException implements Exception {
  AutoCalException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A frame was requested for a command or payload outside the read-only allow-list.
class DisallowedCommandException extends AutoCalException {
  DisallowedCommandException(super.message);
}

/// A remote path cannot be sent: empty, not printable ASCII, or no known volume.
///
/// Python raises ValueError for these; here it is an [AutoCalException] so
/// the UI can show it like any other failure.
class InvalidPathException extends AutoCalException {
  InvalidPathException(super.message);
}

/// USB or transport-level failure.
class TransportException extends AutoCalException {
  TransportException(super.message, {this.cause});
  final Object? cause;
}

/// No USB device matches, or several do.
class DeviceNotFoundException extends TransportException {
  DeviceNotFoundException(super.message, {super.cause});
}

/// A read or write timed out.
class TransportTimeoutException extends TransportException {
  TransportTimeoutException(super.message, {super.cause});
}

/// The device answered neither the long-header nor the short-header PING_SELF.
class DeviceUnresponsiveException extends TransportException {
  DeviceUnresponsiveException(super.message, {super.cause});
}

/// A reply violates the wire protocol.
class ProtocolException extends AutoCalException {
  ProtocolException(super.message);
}

/// A reply's CRC-16/ARC does not match.
class CrcException extends ProtocolException {
  CrcException(super.message);
}

/// The device replied with an error frame (command 0xFF00).
class DeviceReplyException extends AutoCalException {
  DeviceReplyException(this.errorCode, {this.failedCommand, this.requestCommand})
    : description = describeDeviceError(errorCode),
      super('Device error ${hex4(errorCode)} (${describeDeviceError(errorCode)})');

  final int errorCode;

  /// The command the error reply names. Null with the short header, which
  /// carries only the error code.
  final int? failedCommand;

  /// The command this session sent and was waiting for a reply to.
  final int? requestCommand;
  final String description;
}

/// READ stopped before it reported end of file.
///
/// The copy may be incomplete. The bytes already received are in [partialData].
class DownloadIncompleteException extends AutoCalException {
  DownloadIncompleteException(
    this.remotePath,
    this.partialData,
    this.blocksRead, {
    this.errorCode,
    this.cause,
  }) : super(remotePath);

  final String remotePath;

  /// Every byte READ returned before the copy stopped.
  final Uint8List partialData;
  final int blocksRead;

  /// Device error code READ answered with, if any.
  final int? errorCode;

  /// Transport or protocol failure, if any.
  final Object? cause;

  int get bytesReceived => partialData.length;

  @override
  String toString() {
    final String reason;
    if (errorCode != null) {
      reason =
          'READ answered with device error ${hex4(errorCode!)} '
          '(${describeDeviceError(errorCode!)})';
    } else if (cause != null) {
      reason = '$cause';
    } else {
      reason = 'unknown reason';
    }
    return 'Copy of $remotePath stopped before end of file: $reason. '
        '${groupThousands(bytesReceived)} byte(s) were received.';
  }
}

/// 1234567 as "1,234,567", like Python's `{:,}`.
String groupThousands(int value) {
  final digits = value.abs().toString();
  final out = StringBuffer(value < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}
