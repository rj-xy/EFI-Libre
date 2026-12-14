// Widget tests: drive the whole app (disclaimer, connect, list, folders,
// download, log) against the fake FT245R link and fake AutoCal. No hardware.
import 'dart:typed_data';

import 'package:efilibre/main.dart';
import 'package:efilibre/src/core/ftdi_transport.dart';
import 'package:efilibre/src/core/usb_link.dart';
import 'package:efilibre/src/ui/device_controller.dart';
import 'package:efilibre/src/usb/usb_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/support/fake_device.dart';
import '../integration/ft245r_link.dart';

class FakePlatform implements UsbPlatform {
  FakePlatform({this.link, this.isSupported = true});

  final UsbLink? link;
  final List<(String, Uint8List)> saved = [];

  @override
  final bool isSupported;

  @override
  String get unsupportedReason => isSupported ? '' : 'This browser cannot reach USB devices (no WebUSB).';

  @override
  Future<UsbLink?> requestDevice() async => link;

  @override
  Future<String> saveFile(String fileName, Uint8List bytes) async {
    saved.add((fileName, bytes));
    return 'the test folder';
  }
}

/// The app wired to a fake AutoCal, with one fake clock for link and transport.
(DeviceController, FakePlatform) fakeApp({bool supported = true, bool plugged = true}) {
  final clock = FakeClock();
  final link = Ft245rLink(makeDevice(), clock: clock);
  final platform = FakePlatform(link: plugged ? link : null, isSupported: supported);
  final controller = DeviceController(
    platform,
    transportFactory: (link) => FtdiTransport(
      link,
      clock: clock.now,
      delay: (d) async => clock.advance(d.inMilliseconds),
    ),
  );
  return (controller, platform);
}

Future<void> startApp(WidgetTester tester, DeviceController controller) async {
  tester.view.physicalSize = const Size(1000, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(EfiLibreApp(controller: controller));
  await tester.pumpAndSettle();
  final accept = find.byKey(const Key('accept-disclaimer'));
  if (accept.evaluate().isNotEmpty) {
    await tester.tap(accept);
    await tester.pumpAndSettle();
  }
}

Future<void> connect(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('connect')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the disclaimer must be accepted first', (tester) async {
    final (controller, _) = fakeApp();
    await tester.pumpWidget(EfiLibreApp(controller: controller));
    await tester.pumpAndSettle();
    expect(find.text('Use at your own risk'), findsOneWidget);
    await tester.tap(find.byKey(const Key('accept-disclaimer')));
    await tester.pumpAndSettle();
    expect(find.text('Use at your own risk'), findsNothing);
    expect(find.text('Connect AutoCal'), findsOneWidget);
  });

  testWidgets('connect shows the device and lists Scan', (tester) async {
    final (controller, _) = fakeApp();
    await startApp(tester, controller);
    await connect(tester);
    expect(controller.error, isNull);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.textContaining('Firmware'), findsOneWidget);
    expect(find.byKey(const Key('entry-SMALL.efi')), findsOneWidget);
    expect(find.byKey(const Key('entry-Archive')), findsOneWidget);
    expect(find.byKey(const Key('entry-.')), findsNothing); // dot entries are hidden
    expect(controller.log.lines, isNotEmpty);
  });

  testWidgets('tapping a file downloads and saves it', (tester) async {
    final (controller, platform) = fakeApp();
    await startApp(tester, controller);
    await connect(tester);
    await tester.tap(find.byKey(const Key('entry-SMALL.efi')));
    await tester.pumpAndSettle();
    expect(controller.error, isNull);
    expect(platform.saved, hasLength(1));
    expect(platform.saved.single.$1, 'SMALL.efi');
    expect(platform.saved.single.$2, smallData);
    expect(find.textContaining('Saved SMALL.efi'), findsOneWidget);
  });

  testWidgets('folders open, go up, and the chips switch roots', (tester) async {
    final (controller, _) = fakeApp();
    await startApp(tester, controller);
    await connect(tester);

    await tester.tap(find.byKey(const Key('entry-Archive')));
    await tester.pumpAndSettle();
    expect(controller.folder, r'\EFILive\Scan\Archive');
    expect(find.byKey(const Key('entry-OLD.ctz')), findsOneWidget);

    await tester.tap(find.byTooltip('Up one folder'));
    await tester.pumpAndSettle();
    expect(controller.folder, r'\EFILive\Scan');

    await tester.tap(find.text('Tune'));
    await tester.pumpAndSettle();
    expect(controller.folder, r'\EFILive\Tune');
    expect(find.byKey(const Key('entry-stock.ctz')), findsOneWidget);
  });

  testWidgets('the app bar links to the source on GitHub', (tester) async {
    final (controller, _) = fakeApp();
    await startApp(tester, controller);
    expect(find.byTooltip('Source code on GitHub'), findsOneWidget);
  });

  testWidgets('no device selected is a note, not an error', (tester) async {
    final (controller, _) = fakeApp(plugged: false);
    await startApp(tester, controller);
    await connect(tester);
    expect(controller.connected, isFalse);
    expect(controller.error, isNull);
    expect(find.textContaining('No AutoCal selected'), findsOneWidget);
  });

  testWidgets('a browser without WebUSB says why', (tester) async {
    final (controller, _) = fakeApp(supported: false);
    await startApp(tester, controller);
    expect(find.textContaining('no WebUSB'), findsOneWidget);
    expect(find.byKey(const Key('connect')), findsNothing);
  });

  testWidgets('disconnect returns to the connect button', (tester) async {
    final (controller, _) = fakeApp();
    await startApp(tester, controller);
    await connect(tester);
    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();
    expect(controller.connected, isFalse);
    expect(find.byKey(const Key('connect')), findsOneWidget);
  });
}
