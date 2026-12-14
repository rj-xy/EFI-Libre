// Typed JavaScript bindings for the parts of WebUSB the app uses.
// package:web does not include WebUSB. Spec: https://wicg.github.io/webusb/
import 'dart:js_interop';

import 'usb_platform.dart';

@JS('navigator.usb')
external USB? get navigatorUsb;

extension type USB._(JSObject _) implements JSObject {
  external JSPromise<USBDevice> requestDevice(JSObject options);
}

extension type USBDevice._(JSObject _) implements JSObject {
  external int get vendorId;
  external int get productId;
  external String? get manufacturerName;
  external String? get productName;
  external String? get serialNumber;
  external bool get opened;
  external USBConfiguration? get configuration;
  external JSPromise<JSAny?> open();
  external JSPromise<JSAny?> close();
  external JSPromise<JSAny?> selectConfiguration(int configurationValue);
  external JSPromise<JSAny?> claimInterface(int interfaceNumber);
  external JSPromise<JSAny?> releaseInterface(int interfaceNumber);
  external JSPromise<USBOutTransferResult> controlTransferOut(JSObject setup);
  external JSPromise<USBInTransferResult> transferIn(int endpointNumber, int length);
  external JSPromise<USBOutTransferResult> transferOut(int endpointNumber, JSUint8Array data);
}

extension type USBConfiguration._(JSObject _) implements JSObject {
  external JSArray<USBInterface> get interfaces;
}

extension type USBInterface._(JSObject _) implements JSObject {
  external int get interfaceNumber;
  external USBAlternateInterface get alternate;
}

extension type USBAlternateInterface._(JSObject _) implements JSObject {
  external JSArray<USBEndpoint> get endpoints;
}

extension type USBEndpoint._(JSObject _) implements JSObject {
  external int get endpointNumber;
  external String get direction; // "in" or "out"
  external String get type; // "bulk", "interrupt", "isochronous"
  external int get packetSize;
}

extension type USBInTransferResult._(JSObject _) implements JSObject {
  external JSDataView? get data;
  external String get status; // "ok", "stall", "babble"
}

extension type USBOutTransferResult._(JSObject _) implements JSObject {
  external int get bytesWritten;
  external String get status;
}

/// `{filters: [{vendorId, productId}]}`: the chooser only lists the AutoCal V2.
JSObject autoCalRequestOptions() => {
      'filters': [
        {'vendorId': autoCalVendorId, 'productId': autoCalProductId},
      ],
    }.jsify()! as JSObject;

/// A vendor request to the device (bmRequestType 0x40), as FTDI expects.
JSObject controlSetup({required int request, required int value, required int index}) => {
      'requestType': 'vendor',
      'recipient': 'device',
      'request': request,
      'value': value,
      'index': index,
    }.jsify()! as JSObject;
