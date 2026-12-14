import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/client.dart';
import '../core/errors.dart';
import '../core/frame_log.dart';
import '../core/ftdi_transport.dart';
import '../core/protocol.dart';
import '../core/session.dart';
import '../core/transport.dart';
import '../core/usb_link.dart';
import '../usb/usb_platform.dart';

/// The four top-level folders on an AutoCal V2.
const rootFolders = <String, String>{
  r'\EFILive\Scan': 'Scan',
  r'\EFILive\Tune': 'Tune',
  r'\EFILive\Trace': 'Trace',
  r'\EFILive\Config': 'Config',
};

enum Busy { idle, connecting, listing, downloading }

/// App state: the connection, the folder on screen, downloads and the frame
/// log. One device operation runs at a time.
class DeviceController extends ChangeNotifier {
  DeviceController(this.platform, {FrameLogger? logger, Transport Function(UsbLink link)? transportFactory})
      : log = logger ?? FrameLogger(maxLines: 5000),
        _transportFactory = transportFactory ?? FtdiTransport.new;

  final UsbPlatform platform;
  final FrameLogger log;

  /// Builds the transport over a link: FTDI in the app, a fake-clock FTDI in tests.
  final Transport Function(UsbLink link) _transportFactory;

  Transport? _transport;
  AutoCalClient? _client;

  Busy busy = Busy.idle;
  DeviceInfo? info;
  Map<String, String> usbDetails = const {};
  String folder = rootFolders.keys.first;
  ListResult? listing;
  int? progressReceived;
  int? progressTotal;

  /// The last error, for a red message. Cleared by the next action.
  String? error;

  /// The last success or note, for a neutral message.
  String? notice;

  bool get connected => _client != null;
  bool get isBusy => busy != Busy.idle;
  bool get canGoUp => !rootFolders.containsKey(folder);

  Future<void> connect() => _run(Busy.connecting, () async {
        final link = await platform.requestDevice();
        if (link == null) {
          notice = 'No AutoCal selected. Plug it in, then try again.';
          return;
        }
        final transport = _transportFactory(link);
        try {
          await transport.open();
          final client = AutoCalClient(FrameSession(transport, logger: log));
          info = await client.info();
          _transport = transport;
          _client = client;
          usbDetails = link.describe();
        } catch (_) {
          await transport.close();
          rethrow;
        }
        await _list();
      });

  Future<void> disconnect() async {
    final transport = _transport;
    _client = null;
    _transport = null;
    info = null;
    listing = null;
    usbDetails = const {};
    await transport?.close();
    notice = 'Disconnected. You can unplug the AutoCal.';
    notifyListeners();
  }

  Future<void> openFolder(String path) => _run(Busy.listing, () async {
        folder = path;
        await _list();
      });

  Future<void> goUp() {
    final cut = folder.lastIndexOf(r'\');
    return openFolder(folder.substring(0, cut));
  }

  Future<void> refresh() => _run(Busy.listing, _list);

  /// A folder opens; a file downloads and is saved.
  Future<void> openEntry(DirectoryEntry entry) {
    final path = '$folder\\${entry.name}';
    if (entry.isDir) return openFolder(path);
    return _run(Busy.downloading, () async {
      progressReceived = 0;
      progressTotal = entry.size;
      final result = await _client!.downloadFile(path, onProgress: (received, total) {
        progressReceived = received;
        progressTotal = total ?? entry.size;
        notifyListeners();
      });
      final where = await platform.saveFile(entry.name, result.data);
      notice = 'Saved ${entry.name} (${result.data.length} bytes) to $where.';
    });
  }

  /// Save the frame log, for a bug report.
  Future<void> saveLog() async {
    final text = '${log.lines.join('\n')}\n';
    final stamp = DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
    try {
      final where = await platform.saveFile('efilibre-frames-$stamp.log', Uint8List.fromList(utf8.encode(text)));
      notice = 'Saved the frame log to $where.';
      error = null;
    } catch (e) {
      error = 'Could not save the log: $e';
    }
    notifyListeners();
  }

  Future<void> _list() async {
    listing = null;
    notifyListeners();
    listing = await _client!.listDir(folder);
  }

  Future<void> _run(Busy what, Future<void> Function() action) async {
    if (isBusy) return;
    if (what != Busy.connecting && !connected) return;
    busy = what;
    error = null;
    notice = null;
    notifyListeners();
    try {
      await action();
    } on UsbLinkException catch (e) {
      error = e.message;
    } on AutoCalException catch (e) {
      error = e.toString();
    } catch (e) {
      error = 'Unexpected error: $e';
    } finally {
      busy = Busy.idle;
      progressReceived = null;
      progressTotal = null;
      notifyListeners();
    }
  }
}
