// Ports cli/src/efi/session.py: one request in flight, reply reading with
// resynchronisation, purge on timeout, the long-to-short header fallback and
// the string-terminator fallback described in the spec.

import 'dart:typed_data';

import 'errors.dart';
import 'frame_log.dart';
import 'protocol.dart';
import 'transport.dart';

/// Which request header to use. [auto] starts long and falls back to short
/// once, on the first PING_SELF, when the long header gets no usable answer.
enum HeaderMode { auto, long, short }

/// How to end path strings. [auto] starts without a trailing 00 and retries
/// once with it when the device answers 0x0183, 0x0184 or 0x0185.
enum StringMode { auto, none, nul }

/// Spec: 50 attempts at most to find the 0x01 start byte.
const int maxResyncAttempts = 50;

/// Unsolicited or stale frames discarded before giving up on one reply.
const int maxStaleFrames = 50;

/// A reply may pause for up to one command timeout between bytes, but must
/// finish within this many command timeouts in total, so a device that
/// trickles bytes cannot hang the app. Raise the timeout to allow a slower device.
const int defaultReplyTimeoutFactor = 4;

/// PING_SELF reply.
class PingResult {
  const PingResult({required this.stateByte, required this.longHeader});

  /// 0x01, 0x02 or 0xFF: device state, meaning not yet known. Null for an empty reply.
  final int? stateByte;
  final bool longHeader;
}

/// Request/reply exchange over a byte-stream transport, one request at a time.
class FrameSession {
  /// [clock] returns monotonic milliseconds; tests inject a fake one.
  FrameSession(
    this.transport, {
    FrameLogger? logger,
    this.headerMode = HeaderMode.auto,
    this.stringMode = StringMode.auto,
    this.slot = defaultSlot,
    this.timeoutOverrideMs,
    int Function()? clock,
    this.replyTimeoutFactor = defaultReplyTimeoutFactor,
  }) : logger = logger ?? FrameLogger(enabled: false),
       _clock = clock ?? _stopwatchClock(),
       _longHeader = headerMode != HeaderMode.short,
       _nulTerminated = stringMode == StringMode.nul {
    if (slot < 0 || slot > 0xFF) {
      throw RangeError('slot must be 0-255, not $slot');
    }
    if (replyTimeoutFactor < 1) {
      throw ArgumentError('replyTimeoutFactor must be at least 1, not $replyTimeoutFactor');
    }
  }

  final Transport transport;
  final FrameLogger logger;
  final HeaderMode headerMode;
  final StringMode stringMode;
  final int slot;
  final int? timeoutOverrideMs;
  final int replyTimeoutFactor;
  final int Function() _clock;

  bool _longHeader;
  bool _nulTerminated;
  bool _inFlight = false;

  static int Function() _stopwatchClock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsedMilliseconds;
  }

  /// Header form in use: true for the 12-byte long header.
  bool get longHeader => _longHeader;

  /// String form in use: true when paths are sent with a trailing 00.
  bool get nulTerminated => _nulTerminated;

  /// True while a request is waiting for its reply.
  bool get inFlight => _inFlight;

  /// Read exactly [count] bytes.
  ///
  /// Each wait is bounded by [idleTimeoutMs], measured from the last byte that
  /// arrived, so a slow reply completes as long as its gaps stay shorter than
  /// the command timeout. [overallDeadline] bounds the whole reply so a device
  /// that trickles bytes cannot hang the session. The transport is called even
  /// with a wait of 0 ms, so bytes it has buffered are always delivered.
  Future<Uint8List> _readExact(int count, int idleTimeoutMs, int overallDeadline) async {
    final buf = BytesBuilder(copy: false);
    var idleDeadline = _clock() + idleTimeoutMs;
    while (buf.length < count) {
      final now = _clock();
      final idleLeft = idleDeadline - now > 0 ? idleDeadline - now : 0;
      final overallLeft = overallDeadline - now > 0 ? overallDeadline - now : 0;
      final chunk = await transport.read(
        count - buf.length,
        idleLeft < overallLeft ? idleLeft : overallLeft,
      );
      if (chunk.isEmpty) {
        if (_clock() >= overallDeadline) {
          throw TransportTimeoutException(
            'Reply did not complete within $replyTimeoutFactor x $idleTimeoutMs ms '
            '(${buf.length} of $count byte(s) received); the device is trickling data',
          );
        }
        throw TransportTimeoutException(
          'No reply bytes for $idleTimeoutMs ms (have ${buf.length} of $count byte(s))',
        );
      }
      buf.add(chunk);
      idleDeadline = _clock() + idleTimeoutMs;
    }
    return buf.toBytes();
  }

  /// Discard bytes until the 01 52 pair that starts a reply.
  ///
  /// A 0x01 that is not followed by 0x52 was not a start byte; that second
  /// byte is examined again, because it may itself be the real 0x01.
  Future<void> _findFrameStart(int idleTimeoutMs, int overallDeadline) async {
    final discarded = <int>[];
    var sofSeen = false;
    while (true) {
      final byte = (await _readExact(1, idleTimeoutMs, overallDeadline))[0];
      if (!sofSeen) {
        if (byte == frameSof) {
          sofSeen = true;
        } else {
          discarded.add(byte);
        }
      } else if (byte == dirReply) {
        if (discarded.isNotEmpty) {
          logger.logNote(
            'Resynchronised: discarded ${discarded.length} byte(s) before the '
            'reply start: ${formatHex(discarded)}',
          );
        }
        return;
      } else {
        discarded.add(frameSof);
        sofSeen = byte == frameSof;
        if (!sofSeen) discarded.add(byte);
      }
      if (discarded.length > maxResyncAttempts) {
        throw ProtocolException(
          'More than $maxResyncAttempts bytes discarded without finding '
          'a reply start: ${formatHex(discarded)}',
        );
      }
    }
  }

  Future<ReplyFrame> _readReply(int cmd, int timeoutMs, int overallDeadline) async {
    final headerLen = headerLength(longHeader: _longHeader);

    for (var attempt = 0; attempt < maxStaleFrames; attempt++) {
      await _findFrameStart(timeoutMs, overallDeadline);

      // Step 3: the rest of the header, 10 bytes for long and 6 for short.
      final rest = await _readExact(headerLen - 2, timeoutMs, overallDeadline);
      final rawHeader = Uint8List(headerLen)
        ..[0] = frameSof
        ..[1] = dirReply
        ..setRange(2, headerLen, rest);
      final header = parseReplyHeader(rawHeader, longHeader: _longHeader);

      // Step 6: payload, then the 2-byte CRC and the trailing byte the host ignores.
      final tail = await _readExact(
        header.payloadLen + replyTrailerLen,
        timeoutMs,
        overallDeadline,
      );
      final raw =
          (BytesBuilder(copy: false)
                ..add(rawHeader)
                ..add(tail))
              .toBytes();

      // Step 4: same code as the request, 0xFF00 for an error, anything else is stale.
      if (header.command != cmd && header.command != errorReplyCmd) {
        logger.logFrame('RX', header.command, raw);
        logger.logNote(
          'Discarded stale or unsolicited reply ${commandName(header.command)} '
          'while waiting for ${commandName(cmd)}',
        );
        continue;
      }

      logger.logFrame('RX', header.command, raw);
      final frame = verifyReplyCrc(raw, longHeader: _longHeader);

      if (frame.command == errorReplyCmd) {
        final error = parseErrorPayload(frame.payload, longHeader: _longHeader);
        if (error.failedCommand != null && error.failedCommand != cmd) {
          logger.logNote(
            'Error reply names command ${commandName(error.failedCommand!)} '
            'but was received after ${commandName(cmd)}',
          );
        }
        throw DeviceReplyException(
          error.errorCode,
          failedCommand: error.failedCommand,
          requestCommand: cmd,
        );
      }
      return frame;
    }

    throw ProtocolException(
      'Discarded $maxStaleFrames stale frames without a reply to ${commandName(cmd)}',
    );
  }

  /// After a timeout or a broken frame: purge both FIFOs before the next request.
  Future<void> _recover(int cmd, int timeoutMs) async {
    logger.logNote('${commandName(cmd)}: no usable reply within $timeoutMs ms; purging both FIFOs');
    try {
      await transport.purge();
    } on TransportException catch (e) {
      logger.logNote('Purge failed: $e');
    }
  }

  /// Send one request and return its reply. Never more than one request in flight.
  Future<ReplyFrame> exchange(int cmd, {Uint8List? payload, int? timeoutMs}) async {
    if (_inFlight) {
      throw ProtocolException('One request at a time: a request is already in flight');
    }

    _inFlight = true;
    try {
      // The allow-list is enforced here, in the frame builder, not by the caller.
      final frame = buildRequest(cmd, payload: payload, slot: slot, longHeader: _longHeader);
      final timeout = commandTimeoutMs(cmd, overrideMs: timeoutMs ?? timeoutOverrideMs);
      logger.logFrame('TX', cmd, frame);
      try {
        await transport.write(frame, writeTimeoutMs);
        final overallDeadline = _clock() + timeout * replyTimeoutFactor;
        return await _readReply(cmd, timeout, overallDeadline);
      } on TransportTimeoutException {
        await _recover(cmd, timeout);
        rethrow;
      } on ProtocolException {
        await _recover(cmd, timeout);
        rethrow;
      }
    } finally {
      _inFlight = false;
    }
  }

  /// Only in auto mode, only once, and only when the device gave no usable answer.
  ///
  /// A timeout or a broken frame is no usable answer. So is an error reply
  /// that says the frame could not be parsed (bad CRC, too short, ...): that is
  /// how old firmware would reject a long header. Any other error reply, such
  /// as "device busy", is a real answer and is passed on.
  bool _mayFallBackToShortHeader(Object error) =>
      headerMode == HeaderMode.auto &&
      _longHeader &&
      (error is! DeviceReplyException || frameRejectedErrorCodes.contains(error.errorCode));

  static bool _isNoUsableAnswer(Object e) =>
      e is TransportTimeoutException || e is ProtocolException || e is DeviceReplyException;

  /// PING_SELF. In auto mode this is where the long header falls back to the short one.
  Future<PingResult> ping() async {
    ReplyFrame reply;
    try {
      reply = await exchange(Command.pingSelf);
    } catch (firstError) {
      if (!_isNoUsableAnswer(firstError) || !_mayFallBackToShortHeader(firstError)) rethrow;
      logger.logNote(
        'PING_SELF with the long header failed ($firstError); '
        'retrying with the short header',
      );
      _longHeader = false;
      try {
        reply = await exchange(Command.pingSelf);
      } catch (secondError) {
        if (!_isNoUsableAnswer(secondError)) rethrow;
        // Neither header got a usable answer: leave the session as it was configured.
        _longHeader = true;
        if (secondError is DeviceReplyException) rethrow;
        throw DeviceUnresponsiveException(
          'Device did not answer PING_SELF with the long header '
          '($firstError) or with the short header ($secondError)',
          cause: secondError,
        );
      }
    }
    final state = reply.payload.isNotEmpty ? reply.payload[0] : null;
    return PingResult(stateByte: state, longHeader: _longHeader);
  }

  /// Select the volume, then send a command whose payload is a path string.
  ///
  /// VOLUME is sent before every path command. If the device answers a string
  /// sent without a trailing 00 with 0x0183, 0x0184 or 0x0185, the string is
  /// retried once with the 00 appended and that form is kept for the session.
  Future<ReplyFrame> pathCommand(
    int cmd,
    String text,
    int volume, {
    required bool allowNulRetry,
  }) async {
    await exchange(Command.volume, payload: Uint8List.fromList([volume]));
    try {
      return await exchange(cmd, payload: encodeAsciiString(text, nulTerminated: _nulTerminated));
    } on DeviceReplyException catch (error) {
      final mayRetry =
          allowNulRetry &&
          stringMode == StringMode.auto &&
          !_nulTerminated &&
          stringRetryErrorCodes.contains(error.errorCode);
      if (!mayRetry) rethrow;
      logger.logNote(
        '${commandName(cmd)} with no string terminator answered '
        '${hex4(error.errorCode)}; retrying once with a trailing 00',
      );
      _nulTerminated = true;
      await exchange(Command.volume, payload: Uint8List.fromList([volume]));
      return await exchange(cmd, payload: encodeAsciiString(text, nulTerminated: true));
    }
  }

  /// CLOSE the open file. Its error reply is ignored. False when the device stayed silent.
  Future<bool> closeQuietly(String reason) async {
    try {
      await exchange(Command.close);
    } on DeviceReplyException catch (error) {
      logger.logNote(
        'CLOSE ($reason) answered ${hex4(error.errorCode)} '
        '${error.description}: ignored',
      );
    } on TransportException catch (error) {
      logger.logNote('CLOSE ($reason) failed: $error');
      return false;
    } on ProtocolException catch (error) {
      // A garbled CLOSE reply must not replace the result of the download
      // around it. (The CLI still lets ProtocolError through here.)
      logger.logNote('CLOSE ($reason) got a bad reply: $error');
      return false;
    }
    return true;
  }
}
