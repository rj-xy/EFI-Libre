// Browser implementation: WebUSB (Chrome, Edge, Brave, Opera; not Firefox or Safari).
import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../core/usb_link.dart';
import 'usb_platform.dart';
import 'webusb_bindings.dart';

UsbPlatform createUsbPlatform() => WebUsbPlatform();

class WebUsbPlatform implements UsbPlatform {
  @override
  bool get isSupported => navigatorUsb != null && web.window.isSecureContext;

  @override
  String get unsupportedReason {
    if (!web.window.isSecureContext) {
      return 'WebUSB only works on a secure (https) page.';
    }
    if (navigatorUsb == null) {
      return 'This browser cannot reach USB devices (no WebUSB). '
          'Use Chrome, Edge, Brave or Opera on Linux, macOS, ChromeOS or Android. '
          'Firefox and Safari do not support WebUSB.';
    }
    return '';
  }

  @override
  Future<UsbLink?> requestDevice() async {
    final usb = navigatorUsb;
    if (usb == null) throw UsbLinkException(unsupportedReason);
    try {
      final device = await usb.requestDevice(autoCalRequestOptions()).toDart;
      return WebUsbLink(device);
    } catch (error) {
      // NotFoundError: the user closed the chooser or nothing matched.
      if (error.toString().contains('NotFoundError')) return null;
      throw UsbLinkException('The browser refused USB access: $error');
    }
  }

  @override
  Future<String> saveFile(String fileName, Uint8List bytes) async {
    final blob = web.Blob(
      [bytes.toJS].toJS,
      web.BlobPropertyBag(type: 'application/octet-stream'),
    );
    final url = web.URL.createObjectURL(blob);
    final anchor = web.HTMLAnchorElement()
      ..href = url
      ..download = fileName
      ..style.display = 'none';
    web.document.body!.append(anchor);
    anchor.click();
    anchor.remove();
    // Give the browser time to start the download before the URL goes.
    Timer(const Duration(seconds: 30), () => web.URL.revokeObjectURL(url));
    return 'your browser downloads';
  }
}

/// [UsbLink] over one WebUSB device.
class WebUsbLink implements UsbLink {
  WebUsbLink(this._device);

  final USBDevice _device;
  int _inEndpoint = 0;
  int _outEndpoint = 0;
  int _maxPacketSize = 64;
  bool _claimed = false;

  /// A transferIn that outlived its timeout. WebUSB cannot cancel it, so the
  /// next [bulkIn] waits for it instead of starting another, and no byte is
  /// lost.
  Future<USBInTransferResult>? _pendingIn;

  static const _interfaceNumber = 0;

  @override
  int get maxPacketSize => _maxPacketSize;

  @override
  Future<void> open() async {
    try {
      await _device.open().toDart;
      if (_device.configuration == null) {
        await _device.selectConfiguration(1).toDart;
      }
      await _device.claimInterface(_interfaceNumber).toDart;
      _claimed = true;
      final iface = _device.configuration!.interfaces.toDart
          .firstWhere((i) => i.interfaceNumber == _interfaceNumber);
      final bulk = iface.alternate.endpoints.toDart.where((e) => e.type == 'bulk');
      final ins = bulk.where((e) => e.direction == 'in').toList();
      final outs = bulk.where((e) => e.direction == 'out').toList();
      if (ins.length != 1 || outs.length != 1) {
        throw UsbLinkException('The device does not have one bulk IN and one bulk OUT endpoint.');
      }
      _inEndpoint = ins.single.endpointNumber;
      _outEndpoint = outs.single.endpointNumber;
      _maxPacketSize = ins.single.packetSize;
    } on UsbLinkException {
      await close();
      rethrow;
    } catch (error) {
      await close();
      final text = error.toString();
      if (text.contains('SecurityError') || text.contains('Access denied')) {
        throw UsbLinkException(
          'The browser could not open the AutoCal ($text). On Linux, install the udev rule '
          '(see the README) and replug the device. Close any other program or virtual machine '
          'using it. On Windows, the EFILive driver owns the device, so the browser cannot use it.',
        );
      }
      throw UsbLinkException('Could not open the AutoCal: $text');
    }
  }

  @override
  Future<void> close() async {
    _pendingIn = null;
    try {
      if (_claimed) await _device.releaseInterface(_interfaceNumber).toDart;
    } catch (_) {}
    _claimed = false;
    try {
      if (_device.opened) await _device.close().toDart;
    } catch (_) {}
  }

  @override
  Future<void> controlOut(int request, int value, int index) async {
    try {
      final result = await _device
          .controlTransferOut(controlSetup(request: request, value: value, index: index))
          .toDart;
      if (result.status != 'ok') {
        throw UsbLinkException('FTDI control request 0x${request.toRadixString(16)} ended with ${result.status}');
      }
    } on UsbLinkException {
      rethrow;
    } catch (error) {
      throw UsbLinkException('FTDI control request 0x${request.toRadixString(16)} failed: $error');
    }
  }

  @override
  Future<void> bulkOut(Uint8List data, int timeoutMs) async {
    try {
      final result = await _device
          .transferOut(_outEndpoint, data.toJS)
          .toDart
          .timeout(Duration(milliseconds: timeoutMs));
      if (result.status != 'ok' || result.bytesWritten != data.length) {
        throw UsbLinkException('USB write ended with ${result.status} after ${result.bytesWritten} bytes');
      }
    } on TimeoutException {
      throw UsbLinkTimeoutException('USB write timed out after $timeoutMs ms');
    } on UsbLinkException {
      rethrow;
    } catch (error) {
      throw UsbLinkException('USB write failed: $error');
    }
  }

  @override
  Future<Uint8List> bulkIn(int length, int timeoutMs) async {
    final transfer = _pendingIn ?? _device.transferIn(_inEndpoint, length).toDart;
    _pendingIn = transfer;
    final USBInTransferResult result;
    try {
      result = await transfer.timeout(Duration(milliseconds: timeoutMs));
    } on TimeoutException {
      return Uint8List(0); // still pending: the next call picks it up
    } catch (error) {
      _pendingIn = null;
      throw UsbLinkException('USB read failed: $error');
    }
    _pendingIn = null;
    if (result.status != 'ok') {
      throw UsbLinkException('USB read ended with ${result.status}');
    }
    final view = result.data;
    if (view == null) return Uint8List(0);
    final bytes = view.toDart;
    return Uint8List.fromList(bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes));
  }

  @override
  Map<String, String> describe() => {
        'usbId': '${_hex4(_device.vendorId)}:${_hex4(_device.productId)}',
        if (_device.manufacturerName != null) 'manufacturer': _device.manufacturerName!,
        if (_device.productName != null) 'product': _device.productName!,
        if (_device.serialNumber != null) 'serial': _device.serialNumber!,
      };

  static String _hex4(int value) => value.toRadixString(16).padLeft(4, '0');
}
