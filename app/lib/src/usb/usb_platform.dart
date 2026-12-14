import 'dart:typed_data';

import '../core/usb_link.dart';
import 'usb_platform_web.dart' if (dart.library.io) 'usb_platform_android.dart' as impl;

/// USB vendor and product ID of the EFILive AutoCal V2 (an FTDI FT245R).
const autoCalVendorId = 0x0403;
const autoCalProductId = 0xE4A3;

/// What the app needs from the platform it runs on: finding the AutoCal and
/// saving downloaded files. One implementation for the browser (WebUSB), one
/// for Android (USB host API), and fakes in tests.
abstract class UsbPlatform {
  /// The implementation for the platform the app was built for.
  factory UsbPlatform() => impl.createUsbPlatform();

  /// False when this browser or device cannot reach USB devices at all.
  bool get isSupported;

  /// Why [isSupported] is false, for the user. Empty when supported.
  String get unsupportedReason;

  /// Ask the user to pick or allow the AutoCal. Returns null when they
  /// cancel or none is plugged in. Throws [UsbLinkException] with a
  /// user-facing message on other failures.
  ///
  /// In the browser this must run straight from a button press.
  Future<UsbLink?> requestDevice();

  /// Save [bytes] as [fileName] where the user can find it (the browser's
  /// downloads, or Downloads/EFILibre on Android). Returns where it went.
  Future<String> saveFile(String fileName, Uint8List bytes);
}
