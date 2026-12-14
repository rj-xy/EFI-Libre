// Android implementation: the USB host API, through UsbBridge.kt in the Android app.
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import '../core/usb_link.dart';
import 'usb_platform.dart';

UsbPlatform createUsbPlatform() => AndroidUsbPlatform();

const _channel = MethodChannel('efilibre/usb');

UsbLinkException _linkError(PlatformException e) =>
    e.code == 'timeout' ? UsbLinkTimeoutException(e.message ?? 'USB timeout') : UsbLinkException(e.message ?? e.code);

class AndroidUsbPlatform implements UsbPlatform {
  @override
  bool get isSupported => Platform.isAndroid;

  @override
  String get unsupportedReason =>
      isSupported ? '' : 'This build of EFI Libre only supports Android and the web.';

  @override
  Future<UsbLink?> requestDevice() async {
    try {
      final name = await _channel.invokeMethod<String>('requestDevice', {
        'vendorId': autoCalVendorId,
        'productId': autoCalProductId,
      });
      return name == null ? null : AndroidUsbLink(name);
    } on PlatformException catch (e) {
      throw _linkError(e);
    }
  }

  @override
  Future<String> saveFile(String fileName, Uint8List bytes) async {
    try {
      final where = await _channel.invokeMethod<String>('saveFile', {'name': fileName, 'bytes': bytes});
      return where ?? 'Downloads';
    } on PlatformException catch (e) {
      throw UsbLinkException('Could not save $fileName: ${e.message}');
    }
  }
}

/// [UsbLink] over one Android USB device. The device was already allowed by
/// the user in [AndroidUsbPlatform.requestDevice].
class AndroidUsbLink implements UsbLink {
  AndroidUsbLink(this._deviceName);

  final String _deviceName;
  int _maxPacketSize = 64;
  Map<String, String> _description = const {};

  @override
  int get maxPacketSize => _maxPacketSize;

  @override
  Future<void> open() async {
    try {
      final info = await _channel.invokeMapMethod<String, Object?>('open', {'deviceName': _deviceName});
      _maxPacketSize = (info?['maxPacketSize'] as int?) ?? 64;
      _description = {
        for (final key in const ['usbId', 'manufacturer', 'product', 'serial'])
          if (info?[key] != null) key: info![key].toString(),
      };
    } on PlatformException catch (e) {
      throw _linkError(e);
    }
  }

  @override
  Future<void> close() async {
    try {
      await _channel.invokeMethod<void>('close');
    } catch (_) {}
  }

  @override
  Future<void> controlOut(int request, int value, int index) async {
    try {
      await _channel.invokeMethod<void>('controlOut', {'request': request, 'value': value, 'index': index});
    } on PlatformException catch (e) {
      throw _linkError(e);
    }
  }

  @override
  Future<void> bulkOut(Uint8List data, int timeoutMs) async {
    try {
      await _channel.invokeMethod<void>('bulkOut', {'data': data, 'timeoutMs': timeoutMs});
    } on PlatformException catch (e) {
      throw _linkError(e);
    }
  }

  @override
  Future<Uint8List> bulkIn(int length, int timeoutMs) async {
    try {
      final data = await _channel.invokeMethod<Uint8List>('bulkIn', {'length': length, 'timeoutMs': timeoutMs});
      return data ?? Uint8List(0);
    } on PlatformException catch (e) {
      throw _linkError(e);
    }
  }

  @override
  Map<String, String> describe() => _description;
}
