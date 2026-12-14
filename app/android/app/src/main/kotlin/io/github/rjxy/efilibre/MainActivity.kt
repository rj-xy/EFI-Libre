package io.github.rjxy.efilibre

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var usbBridge: UsbBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val bridge = UsbBridge(applicationContext)
        usbBridge = bridge
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "efilibre/usb").setMethodCallHandler(bridge)
    }

    override fun onDestroy() {
        usbBridge?.dispose()
        usbBridge = null
        super.onDestroy()
    }
}
