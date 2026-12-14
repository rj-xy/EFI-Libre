import 'package:flutter/material.dart';

import 'src/ui/device_controller.dart';
import 'src/ui/home_page.dart';
import 'src/usb/usb_platform.dart';

void main() => runApp(EfiLibreApp(controller: DeviceController(UsbPlatform())));

class EfiLibreApp extends StatelessWidget {
  const EfiLibreApp({super.key, required this.controller});

  final DeviceController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'EFI Libre',
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: Colors.teal, brightness: Brightness.dark, useMaterial3: true),
      home: HomePage(controller: controller),
    );
  }
}
