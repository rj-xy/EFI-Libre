// Ports cli/src/efi/client.py: read-only operations on the AutoCal V2:
// identify, list a folder, download a file (into memory).
//
// Sequences follow the spec's "Download sequence" section. Every path command
// is preceded by VOLUME, the end of a listing is an error reply, the end of a
// file is a zero-length reply or error 0x0189, SIZE is advisory until confirmed
// by capture, and CLOSE is sent at the end whatever happened.

import 'dart:typed_data';

import 'errors.dart';
import 'frame_log.dart';
import 'protocol.dart';
import 'session.dart';

const int maxListEntries = 100000; // a listing that never ends is stopped here
const int maxDownloadBytes = 2 * 1024 * 1024 * 1024; // 2 GiB guard against a device that never ends

/// What the device said about itself at the start of a session.
class ConnectResult {
  const ConnectResult({
    required this.pingState,
    required this.modelCode,
    required this.modelName,
    required this.longHeader,
  });

  /// PING_SELF reply byte: 0x01, 0x02 or 0xFF (meaning not yet known).
  final int? pingState;
  final String modelCode;
  final String modelName;
  final bool longHeader;

  bool get isAutocalV2 => modelCode == autocalModel;
}

/// Result of [AutoCalClient.info].
class DeviceInfo {
  const DeviceInfo({
    required this.pingState,
    required this.modelCode,
    required this.modelName,
    required this.firmwareVersion,
    required this.longHeader,
  });

  final int? pingState;
  final String modelCode;
  final String modelName;
  final FirmwareVersion firmwareVersion;
  final bool longHeader;

  bool get isAutocalV2 => modelCode == autocalModel;
}

/// Result of [AutoCalClient.listDir]: directory records plus the error code
/// that ended FINDNEXT.
class ListResult {
  const ListResult({
    required this.entries,
    required this.endErrorCode,
    required this.endErrorDescription,
  });

  final List<DirectoryEntry> entries;

  /// Null only when [maxListEntries] stopped the loop.
  final int? endErrorCode;
  final String? endErrorDescription;

  /// True when the listing ended the expected way, with 0x0185.
  bool get endedNormally => endErrorCode == errNotFound;
}

/// What SIZE said. The reply layout is TBD in the spec, so this is advisory.
class SizeInfo {
  const SizeInfo({this.reported, this.replyLen, this.errorCode, this.problem});

  /// The 4-byte count, when the reply had the guessed layout.
  final int? reported;

  /// Payload length of a normal reply.
  final int? replyLen;

  /// Error code when SIZE answered with an error reply.
  final int? errorCode;

  /// Why the size is unknown, when it is.
  final String? problem;
}

/// A completed copy: READ ended on 0 bytes or on error 0x0189.
class DownloadResult {
  const DownloadResult({
    required this.remotePath,
    required this.data,
    required this.size,
    required this.blocksRead,
    required this.eofErrorCode,
    required this.closeOk,
  });

  /// The normalised (backslash) remote path.
  final String remotePath;
  final Uint8List data;

  /// Advisory: a difference from [data]'s length is only reported, never an error.
  final SizeInfo size;
  final int blocksRead;

  /// 0x0189 when READ ended on it; null for a zero-length reply.
  final int? eofErrorCode;

  /// False when the final CLOSE got no reply at all.
  final bool closeOk;
}

/// Read-only operations built on a [FrameSession].
///
/// Calls are serialised: a second call made while one is running waits for it,
/// so two operations never interleave their requests on the wire.
class AutoCalClient {
  AutoCalClient(this.session, {this.readBlockSize = defaultReadBlockSize, this.volumeOverride}) {
    if (readBlockSize < 1 || readBlockSize > maxPayloadLen) {
      throw RangeError('readBlockSize must be 1-$maxPayloadLen, got $readBlockSize');
    }
    if (volumeOverride != null && volumeOverride != 1 && volumeOverride != 2) {
      throw ArgumentError('volumeOverride must be 1 or 2, got $volumeOverride');
    }
  }

  final FrameSession session;
  final int readBlockSize;
  final int? volumeOverride;

  /// Set by every successful [connect] (also run by [info], [listDir] and [downloadFile]).
  ConnectResult? lastConnect;

  Future<void> _tail = Future<void>.value();

  FrameLogger get logger => session.logger;

  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Volume byte for a path: the override if given, else from the path prefix.
  int volumeFor(String remotePath) => volumeOverride ?? volumeForPath(remotePath);

  /// PING_SELF (with the header fallback) and GETMODEL. Both read-only.
  Future<ConnectResult> connect() => _serial(_connect);

  Future<ConnectResult> _connect() async {
    final ping = await session.ping();
    final reply = await session.exchange(Command.getModel);
    final (modelCode, modelName) = parseModelReply(reply.payload);
    return lastConnect = ConnectResult(
      pingState: ping.stateByte,
      modelCode: modelCode,
      modelName: modelName,
      longHeader: ping.longHeader,
    );
  }

  /// Model and firmware version.
  Future<DeviceInfo> info() => _serial(() async {
    final connect = await _connect();
    final reply = await session.exchange(Command.getAppVer);
    return DeviceInfo(
      pingState: connect.pingState,
      modelCode: connect.modelCode,
      modelName: connect.modelName,
      firmwareVersion: parseAppVersionReply(reply.payload),
      longHeader: connect.longHeader,
    );
  });

  /// List one folder: VOLUME, FINDFIRST, then FINDNEXT until an error reply.
  ///
  /// 0x0185 is the expected way for a listing to end. Any other code is
  /// returned in [ListResult] so it can be shown. An error reply to FINDFIRST
  /// (missing folder; an empty folder also answers 0x0185 here) is thrown as
  /// [DeviceReplyException].
  Future<ListResult> listDir(String folder) => _serial(() async {
    final norm = normalizeRemotePath(folder);
    final volume = volumeFor(norm);
    await _connect();

    final first = await session.pathCommand(
      Command.findFirst,
      buildFindfirstPattern(norm),
      volume,
      allowNulRetry: true,
    );
    final entries = [parseDirectoryRecord(first.payload)];

    while (entries.length < maxListEntries) {
      final ReplyFrame reply;
      try {
        reply = await session.exchange(Command.findNext);
      } on DeviceReplyException catch (error) {
        logger.logNote(
          'Listing of $norm ended after ${entries.length} entry/entries with '
          'error reply ${hex4(error.errorCode)} (${error.description})',
        );
        return ListResult(
          entries: entries,
          endErrorCode: error.errorCode,
          endErrorDescription: error.description,
        );
      }
      entries.add(parseDirectoryRecord(reply.payload));
    }

    logger.logNote('Listing of $norm stopped at $maxListEntries entries');
    return ListResult(entries: entries, endErrorCode: null, endErrorDescription: null);
  });

  /// Send SIZE. Its reply layout is TBD, so nothing here may stop the copy.
  Future<SizeInfo> _querySize(String remotePath, int volume) async {
    final ReplyFrame reply;
    try {
      reply = await session.pathCommand(Command.size, remotePath, volume, allowNulRetry: false);
    } on DeviceReplyException catch (error) {
      return SizeInfo(
        errorCode: error.errorCode,
        problem: 'SIZE answered with error reply ${hex4(error.errorCode)} (${error.description})',
      );
    } on TransportException catch (error) {
      return SizeInfo(problem: 'SIZE failed: $error');
    } on ProtocolException catch (error) {
      return SizeInfo(problem: 'SIZE failed: $error');
    }

    final reported = parseSizeReply(reply.payload);
    if (reported == null) {
      return SizeInfo(
        replyLen: reply.payload.length,
        problem:
            'SIZE replied with ${reply.payload.length} byte(s), '
            'not the guessed 4-byte count',
      );
    }
    return SizeInfo(reported: reported, replyLen: reply.payload.length);
  }

  /// READ until 0 bytes or error 0x0189. Returns (blocks, eof error code).
  ///
  /// Any other READ error reply, and any transport or protocol failure, means
  /// the copy may be incomplete and throws [DownloadIncompleteException].
  Future<(int, int?)> _readOpenFile(
    BytesBuilder out,
    String remotePath,
    SizeInfo size,
    void Function(int received, int? total)? onProgress,
  ) async {
    final request = Uint8List(2)
      ..[0] = readBlockSize & 0xFF
      ..[1] = readBlockSize >> 8;
    var blocks = 0;

    while (true) {
      final ReplyFrame reply;
      try {
        reply = await session.exchange(Command.read, payload: request);
      } on DeviceReplyException catch (error) {
        if (error.errorCode == errEndOfFile) {
          logger.logNote(
            'READ answered ${hex4(error.errorCode)} (${error.description}); '
            'the copy is complete',
          );
          return (blocks, error.errorCode);
        }
        logger.logNote(
          'READ answered ${hex4(error.errorCode)} (${error.description}); '
          'the copy may be incomplete',
        );
        throw DownloadIncompleteException(
          remotePath,
          out.toBytes(),
          blocks,
          errorCode: error.errorCode,
          cause: error,
        );
      } on TransportException catch (error) {
        throw DownloadIncompleteException(remotePath, out.toBytes(), blocks, cause: error);
      } on ProtocolException catch (error) {
        throw DownloadIncompleteException(remotePath, out.toBytes(), blocks, cause: error);
      }

      final chunk = reply.payload;
      if (chunk.isEmpty) return (blocks, null); // 0 bytes = end of file
      if (out.length + chunk.length > maxDownloadBytes) {
        throw DownloadIncompleteException(
          remotePath,
          out.toBytes(),
          blocks,
          cause: ProtocolException(
            'READ returned more than $maxDownloadBytes bytes without '
            'reporting end of file',
          ),
        );
      }
      out.add(chunk);
      blocks += 1;
      onProgress?.call(out.length, size.reported);
    }
  }

  /// Download one file into memory.
  ///
  /// Complete when READ returns 0 bytes or error 0x0189, whatever SIZE said (a
  /// difference is only reported in [DownloadResult.size]). Any other READ
  /// error throws [DownloadIncompleteException] carrying the bytes received.
  /// CLOSE is sent before OPEN and again at the end, even after a failure.
  Future<DownloadResult> downloadFile(
    String remotePath, {
    void Function(int received, int? total)? onProgress,
  }) => _serial(() async {
    final norm = normalizeRemotePath(remotePath);
    final volume = volumeFor(norm);

    await _connect();
    // 1. CLOSE first: a file may still be open. Its error reply (0x0188) is ignored.
    await session.closeQuietly('before opening');

    final out = BytesBuilder(copy: false);
    final SizeInfo size;
    final int blocks;
    final int? eofErrorCode;
    final bool closeOk;
    try {
      // 2-3. VOLUME, then OPEN in read mode.
      await session.pathCommand(Command.open, '$norm:r', volume, allowNulRetry: true);
      // 4-5. VOLUME, then SIZE: advisory only.
      size = await _querySize(norm, volume);
      if (size.problem != null) {
        logger.logNote('${size.problem} for $norm; the size will not be checked');
      }
      // 6. READ until 0 bytes or 0x0189.
      (blocks, eofErrorCode) = await _readOpenFile(out, norm, size, onProgress);
    } finally {
      // 7. CLOSE, sent even when a step above failed. Its error reply is ignored.
      closeOk = await session.closeQuietly('after the copy');
    }

    return DownloadResult(
      remotePath: norm,
      data: out.takeBytes(),
      size: size,
      blocksRead: blocks,
      eofErrorCode: eofErrorCode,
      closeOk: closeOk,
    );
  });
}
