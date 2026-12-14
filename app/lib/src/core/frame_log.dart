// Ports cli/src/efi/framelog.py: the frame and event log.
//
// The CLI appends to a file and/or stderr. The app keeps the lines in memory
// instead, so the UI can show them and let the user save them for a bug
// report. The line format is the same as the CLI's log file.

import 'protocol.dart';

/// Local time with millisecond precision and UTC offset, for example
/// `2026-12-13T15:13:01.123+10:00`.
String localTimestamp([DateTime? time]) {
  final t = (time ?? DateTime.now()).toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  final offset = t.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final offsetMinutes = offset.inMinutes.abs();
  return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)}'
      'T${two(t.hour)}:${two(t.minute)}:${two(t.second)}'
      '.${t.millisecond.toString().padLeft(3, '0')}'
      '$sign${two(offsetMinutes ~/ 60)}:${two(offsetMinutes % 60)}';
}

/// Records every TX/RX frame and protocol event as one line of text.
///
/// Frame lines: `<timestamp>  TX  GETMODEL         14  01 54 01 82 ...`.
/// Event lines: `# <timestamp>  NOTE  <message>`.
///
/// With [enabled] false, logging is a no-op (as the CLI's logger is with no
/// log file and no --verbose). [maxLines], when set, keeps only the newest
/// lines; a READ of 16 KiB is a 48 KiB line, so a long download can grow the
/// log by many megabytes.
class FrameLogger {
  FrameLogger({this.onLine, this.enabled = true, this.maxLines, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  /// Called with every new line, for example to update a log view.
  final void Function(String line)? onLine;
  bool enabled;
  final int? maxLines;
  final DateTime Function() _now;
  final List<String> _lines = [];

  /// Lines recorded so far, oldest first. Read-only view.
  List<String> get lines => List.unmodifiable(_lines);

  /// All lines joined with newlines, ending with one: what the CLI writes to its log file.
  String get text => _lines.isEmpty ? '' : '${_lines.join('\n')}\n';

  void clear() => _lines.clear();

  void _add(String line) {
    _lines.add(line);
    final max = maxLines;
    if (max != null && _lines.length > max) {
      _lines.removeRange(0, _lines.length - max);
    }
    onLine?.call(line);
  }

  /// Record one frame. [direction] is TX (request) or RX (reply).
  void logFrame(String direction, int cmd, List<int> frame) {
    if (!enabled) return;
    final name = commandName(cmd);
    _add(
      '${localTimestamp(_now())}  $direction  ${name.padRight(12)} '
      '${frame.length.toString().padLeft(6)}  ${formatHex(frame)}',
    );
  }

  /// Record a protocol event: resync, purge, fallback, ignored error.
  void logNote(String message) {
    if (!enabled) return;
    _add('# ${localTimestamp(_now())}  NOTE  $message');
  }
}
