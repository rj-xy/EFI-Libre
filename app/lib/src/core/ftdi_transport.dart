// Ports FtdiUsbTransport and strip_ftdi_status from cli/src/efi/transport.py:
// the byte stream over an FTDI FT245R, on top of a platform UsbLink.
//
// Device discovery, kernel-driver detach and SET_CONFIGURATION are left out:
// UsbLink.open() does what the platform needs. The tool never resets the FTDI
// chip and sends exactly two kinds of FTDI vendor control request. Every
// constant below comes from public sources:
//
// - Linux kernel: drivers/usb/serial/ftdi_sio.h (request numbers, request
//   types and wValue meanings) and drivers/usb/serial/ftdi_sio.c (wIndex for a
//   single-port FT232/FT245 chip).
// - libftdi1: src/ftdi.h (FTDI_DEVICE_OUT_REQTYPE, SIO_* request values) and
//   src/ftdi.c (ftdi_set_latency_timer, ftdi_tcioflush, and the two status
//   bytes stripped in ftdi_read_data).

import 'dart:typed_data';

import 'errors.dart';
import 'transport.dart';
import 'usb_link.dart';

// Spec: Device identification, and Transport steps 2 to 4.
const int defaultVid = 0x0403; // FTDI vendor ID
const int defaultPid = 0xE4A3; // EFILive AutoCal V2 (FlashScan V2 is 0xE4A1)
const String defaultProductDesc = 'EFILive AutoCal V2';
const Duration openSettleDelay = Duration(milliseconds: 75); // step 2: wait 75 ms
const int usbChunkSize = 8192; // step 3: FT_SetUSBParameters IN 8192, OUT 8192
const int latencyTimerMs = 2; // step 4: FT_SetLatencyTimer(2)

/// bmRequestType 0x40: vendor request, device recipient, host to device.
/// UsbLink.controlOut always uses it.
///   Linux ftdi_sio.h: FTDI_SIO_RESET_REQUEST_TYPE and FTDI_SIO_SET_LATENCY_TIMER_REQUEST_TYPE.
///   libftdi1 ftdi.h: FTDI_DEVICE_OUT_REQTYPE.
const int ftdiDeviceOutReqType = 0x40;

/// bRequest 0x00 is FTDI_SIO_RESET; wValue says what to reset or purge.
///   Linux ftdi_sio.h: "#define FTDI_SIO_RESET 0".
///   libftdi1 ftdi.h:  SIO_RESET_REQUEST = SIO_RESET = 0.
const int ftdiSioResetRequest = 0x00;

/// wValue 1 purges one FIFO and wValue 2 the other. Sending both is
/// ftdi_tcioflush(), the spec's step 7 (FT_Purge RX and TX).
///   Linux ftdi_sio.h: FTDI_SIO_RESET_PURGE_RX 1, FTDI_SIO_RESET_PURGE_TX 2.
///   libftdi1 ftdi.c:  ftdi_usb_purge_rx_buffer, ftdi_usb_purge_tx_buffer.
/// wValue 0 (FTDI_SIO_RESET_SIO) would reset the port. It is deliberately not defined here.
const int ftdiSioResetPurgeRx = 0x01;
const int ftdiSioResetPurgeTx = 0x02;

/// bRequest 0x09 sets the latency timer; wValue is the timer in milliseconds.
///   Linux ftdi_sio.h: "#define FTDI_SIO_SET_LATENCY_TIMER 9".
///   libftdi1 ftdi.h:  SIO_SET_LATENCY_TIMER_REQUEST 0x09.
const int ftdiSioSetLatencyTimerRequest = 0x09;

/// wIndex for the single interface of an FT232/FT245.
///   Linux ftdi_sio.c: struct ftdi_private.interface is "0 for FT232/245" and
///   is passed as wIndex by write_latency_timer().
const int ftdiPortIndex = 0;

/// Every bulk IN packet starts with 2 status bytes that carry no data.
///   Linux ftdi_sio.h, "DATA FORMAT / IN Endpoint": "reserves the first two bytes".
///   libftdi1 ftdi.c, ftdi_read_data: "skip FTDI status bytes".
const int ftdiStatusBytes = 2;
const int ftdiDefaultMaxPacketSize = 64; // FT245R bulk endpoints use 64-byte packets

/// Each USB bulk IN read uses a short timeout slice rather than the full
/// command timeout (spec Timeouts: HAPI's read loop polls in 250 ms steps). On
/// USB, a reply whose wire length is an exact multiple of wMaxPacketSize (64
/// bytes) produces no short packet, so a large bulk IN transfer only completes
/// when its timeout fires and the received bytes are handed over; slicing
/// keeps that wait short so the session still has time left to consume the reply.
const int usbReadSliceMs = 250;

/// Remove the 2 status bytes at the start of every USB packet in a bulk IN read.
///
/// One read is a run of whole packets plus at most one short packet at the
/// end. A packet of 2 bytes or fewer is status only.
Uint8List stripFtdiStatus(Uint8List raw, int maxPacketSize) {
  if (maxPacketSize <= ftdiStatusBytes) {
    throw ArgumentError.value(maxPacketSize, 'maxPacketSize', 'Unusable FTDI packet size');
  }
  final out = BytesBuilder(copy: false);
  for (var offset = 0; offset < raw.length; offset += maxPacketSize) {
    final end = offset + maxPacketSize < raw.length ? offset + maxPacketSize : raw.length;
    if (end - offset > ftdiStatusBytes) {
      out.add(Uint8List.sublistView(raw, offset + ftdiStatusBytes, end));
    }
  }
  return out.toBytes();
}

/// The spec's open sequence and byte stream over an FTDI chip behind a [UsbLink].
class FtdiTransport implements Transport {
  /// [clock] returns monotonic milliseconds; [delay] waits. Tests inject both.
  FtdiTransport(
    this.link, {
    this.readChunkSize = usbChunkSize,
    this.writeChunkSize = usbChunkSize,
    this.latencyTimer = latencyTimerMs,
    this.readSliceMs = usbReadSliceMs,
    this.settleDelay = openSettleDelay,
    int Function()? clock,
    Future<void> Function(Duration)? delay,
  }) : _clock = clock ?? _stopwatchClock(),
       _delay = delay ?? Future<void>.delayed {
    if (readSliceMs <= 0) {
      throw ArgumentError.value(readSliceMs, 'readSliceMs', 'must be positive');
    }
    if (readChunkSize <= 0 || writeChunkSize <= 0) {
      throw ArgumentError('Chunk sizes must be positive');
    }
  }

  final UsbLink link;
  final int readChunkSize;
  final int writeChunkSize;
  final int latencyTimer;
  final int readSliceMs;
  final Duration settleDelay;
  final int Function() _clock;
  final Future<void> Function(Duration) _delay;

  bool _open = false;
  int _maxPacketSize = ftdiDefaultMaxPacketSize;
  Uint8List _rxBuf = Uint8List(0);

  static int Function() _stopwatchClock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsedMilliseconds;
  }

  bool get isOpen => _open;

  /// wMaxPacketSize of the bulk IN endpoint, as used for status-byte stripping.
  int get maxPacketSize => _maxPacketSize;

  @override
  Future<void> open() async {
    try {
      await link.open();
    } on UsbLinkException catch (e) {
      throw TransportException('Could not open USB device: $e', cause: e);
    }
    _open = true;
    try {
      final size = link.maxPacketSize;
      _maxPacketSize = size > ftdiStatusBytes ? size : ftdiDefaultMaxPacketSize;
      await _delay(settleDelay); // step 2
      await _vendorRequest(ftdiSioSetLatencyTimerRequest, latencyTimer); // step 4
      await purge(); // step 7
    } catch (_) {
      await close();
      rethrow;
    }
  }

  @override
  Future<void> close() async {
    _rxBuf = Uint8List(0);
    if (!_open) return;
    _open = false;
    await link.close();
  }

  Future<void> _vendorRequest(int request, int value) async {
    try {
      await link.controlOut(request, value, ftdiPortIndex);
    } catch (e) {
      throw TransportException(
        'FTDI control request 0x${request.toRadixString(16).toUpperCase().padLeft(2, '0')} '
        '(value $value) failed: $e',
        cause: e,
      );
    }
  }

  @override
  Future<void> purge() async {
    if (!_open) throw TransportException('Transport is not open');
    _rxBuf = Uint8List(0);
    await _vendorRequest(ftdiSioResetRequest, ftdiSioResetPurgeRx);
    await _vendorRequest(ftdiSioResetRequest, ftdiSioResetPurgeTx);
  }

  @override
  Future<void> write(Uint8List data, int timeoutMs) async {
    if (!_open) throw TransportException('Transport is not open');
    var offset = 0;
    try {
      while (offset < data.length) {
        final end = offset + writeChunkSize < data.length ? offset + writeChunkSize : data.length;
        await link.bulkOut(Uint8List.sublistView(data, offset, end), timeoutMs);
        offset = end;
      }
    } on UsbLinkTimeoutException catch (e) {
      throw TransportTimeoutException('USB write timed out after $timeoutMs ms', cause: e);
    } on UsbLinkException catch (e) {
      throw TransportException('USB write failed: $e', cause: e);
    }
  }

  Uint8List _takeBuffered(int count) {
    final n = count < _rxBuf.length ? count : _rxBuf.length;
    final out = Uint8List.fromList(Uint8List.sublistView(_rxBuf, 0, n));
    _rxBuf = Uint8List.sublistView(_rxBuf, n);
    return out;
  }

  /// Read up to [count] bytes.
  ///
  /// Buffered bytes are always returned immediately, whatever [timeoutMs] or
  /// the clock says. Otherwise USB bulk IN reads are issued in short slices
  /// ([readSliceMs]) until any payload bytes arrive or [timeoutMs] elapses,
  /// keeping packet boundaries aligned for FTDI status-byte stripping.
  @override
  Future<Uint8List> read(int count, int timeoutMs) async {
    if (_rxBuf.isNotEmpty) return _takeBuffered(count);
    if (!_open) throw TransportException('Transport is not open');
    if (timeoutMs <= 0) return Uint8List(0);

    final deadline = _clock() + timeoutMs;
    while (true) {
      final remainingMs = deadline - _clock();
      if (remainingMs <= 0) return Uint8List(0);
      final sliceMs = readSliceMs < remainingMs ? readSliceMs : remainingMs;
      final Uint8List raw;
      try {
        raw = await link.bulkIn(readChunkSize, sliceMs);
      } on UsbLinkTimeoutException {
        continue; // slice timed out with 0 bytes; keep waiting until the deadline
      } on UsbLinkException catch (e) {
        throw TransportException('USB read failed: $e', cause: e);
      }
      final payload = stripFtdiStatus(raw, _maxPacketSize);
      if (payload.isEmpty) continue; // nothing, or status only: nothing to deliver yet
      _rxBuf = payload;
      return _takeBuffered(count);
    }
  }

  @override
  Future<Map<String, String>> describe() async => {
    'usbId':
        '${defaultVid.toRadixString(16).padLeft(4, '0')}:'
        '${defaultPid.toRadixString(16).padLeft(4, '0')}',
    ...link.describe(),
  };
}
