package io.github.rjxy.efilibre

// Raw USB access for the Dart side (lib/src/usb/usb_platform_android.dart).
// It only moves bytes: frames are built and checked in Dart, where the
// read-only allow-list lives. Every USB call runs on one background thread,
// in the order Dart sent it.

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class UsbBridge(private val context: Context) : MethodChannel.MethodCallHandler {
    private val usbManager = context.getSystemService(Context.USB_SERVICE) as UsbManager
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    private var connection: UsbDeviceConnection? = null
    private var usbInterface: UsbInterface? = null
    private var endpointIn: UsbEndpoint? = null
    private var endpointOut: UsbEndpoint? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "requestDevice" -> requestDevice(call.argument<Int>("vendorId")!!, call.argument<Int>("productId")!!, result)
            "open" -> background(result) { open(call.argument<String>("deviceName")!!) }
            "close" -> background(result) { closeDevice(); null }
            "controlOut" -> background(result) {
                controlOut(call.argument<Int>("request")!!, call.argument<Int>("value")!!, call.argument<Int>("index")!!)
                null
            }
            "bulkOut" -> background(result) {
                bulkOut(call.argument<ByteArray>("data")!!, call.argument<Int>("timeoutMs")!!)
                null
            }
            "bulkIn" -> background(result) { bulkIn(call.argument<Int>("length")!!, call.argument<Int>("timeoutMs")!!) }
            "saveFile" -> background(result) { saveFile(call.argument<String>("name")!!, call.argument<ByteArray>("bytes")!!) }
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        worker.execute { closeDevice() }
        worker.shutdown()
    }

    private class BridgeError(val code: String, message: String) : Exception(message)

    /** Run [work] on the USB thread and answer Dart on the main thread. */
    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        worker.execute {
            try {
                val value = work()
                main.post { result.success(value) }
            } catch (e: BridgeError) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: Exception) {
                main.post { result.error("usb", e.message ?: e.toString(), null) }
            }
        }
    }

    /** Find the AutoCal and ask the user to allow it. Answers its device name, or null if none is plugged in or the user says no. */
    private fun requestDevice(vendorId: Int, productId: Int, result: MethodChannel.Result) {
        val device = usbManager.deviceList.values.firstOrNull { it.vendorId == vendorId && it.productId == productId }
        if (device == null) {
            result.success(null)
            return
        }
        if (usbManager.hasPermission(device)) {
            result.success(device.deviceName)
            return
        }
        val action = "${context.packageName}.USB_PERMISSION"
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                context.unregisterReceiver(this)
                val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                result.success(if (granted) device.deviceName else null)
            }
        }
        val filter = IntentFilter(action)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(receiver, filter)
        }
        val intent = Intent(action).setPackage(context.packageName)
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        usbManager.requestPermission(device, PendingIntent.getBroadcast(context, 0, intent, flags))
    }

    private fun open(deviceName: String): Map<String, Any?> {
        closeDevice()
        val device: UsbDevice = usbManager.deviceList[deviceName]
            ?: throw BridgeError("usb", "The AutoCal was unplugged.")
        if (!usbManager.hasPermission(device)) throw BridgeError("usb", "USB permission for the AutoCal was not given.")
        if (device.interfaceCount < 1) throw BridgeError("usb", "The device has no USB interface.")
        val iface = device.getInterface(0)
        var bulkIn: UsbEndpoint? = null
        var bulkOut: UsbEndpoint? = null
        var countIn = 0
        var countOut = 0
        for (i in 0 until iface.endpointCount) {
            val ep = iface.getEndpoint(i)
            if (ep.type != UsbConstants.USB_ENDPOINT_XFER_BULK) continue
            if (ep.direction == UsbConstants.USB_DIR_IN) { bulkIn = ep; countIn++ } else { bulkOut = ep; countOut++ }
        }
        if (countIn != 1 || countOut != 1) throw BridgeError("usb", "The device does not have one bulk IN and one bulk OUT endpoint.")
        val conn = usbManager.openDevice(device) ?: throw BridgeError("usb", "Android could not open the AutoCal.")
        // force = true detaches any kernel driver, like the CLI's --detach-kernel-driver.
        if (!conn.claimInterface(iface, true)) {
            conn.close()
            throw BridgeError("usb", "Could not claim the AutoCal's USB interface. Close any other app using it.")
        }
        connection = conn
        usbInterface = iface
        endpointIn = bulkIn
        endpointOut = bulkOut
        return mapOf(
            "maxPacketSize" to bulkIn!!.maxPacketSize,
            "usbId" to String.format("%04x:%04x", device.vendorId, device.productId),
            "manufacturer" to device.manufacturerName,
            "product" to device.productName,
            "serial" to try { device.serialNumber } catch (e: SecurityException) { null },
        )
    }

    private fun closeDevice() {
        val conn = connection ?: return
        usbInterface?.let { conn.releaseInterface(it) }
        conn.close()
        connection = null
        usbInterface = null
        endpointIn = null
        endpointOut = null
    }

    private fun openConnection(): UsbDeviceConnection = connection ?: throw BridgeError("usb", "The AutoCal is not open.")

    private fun controlOut(request: Int, value: Int, index: Int) {
        // bmRequestType 0x40: vendor request to the device, no data stage.
        val sent = openConnection().controlTransfer(0x40, request, value, index, null, 0, CONTROL_TIMEOUT_MS)
        if (sent < 0) throw BridgeError("usb", "FTDI control request 0x%02x failed.".format(request))
    }

    private fun bulkOut(data: ByteArray, timeoutMs: Int) {
        val conn = openConnection()
        val ep = endpointOut!!
        var offset = 0
        while (offset < data.size) {
            val length = minOf(MAX_TRANSFER, data.size - offset)
            val sent = conn.bulkTransfer(ep, data, offset, length, timeoutMs)
            if (sent <= 0) throw BridgeError("timeout", "USB write timed out after $timeoutMs ms.")
            offset += sent
        }
    }

    /** One bulk IN transfer. Android reports a timeout and an error the same way (-1), so both answer empty and the Dart session's own deadline decides. */
    private fun bulkIn(length: Int, timeoutMs: Int): ByteArray {
        val conn = openConnection()
        val buffer = ByteArray(minOf(length, MAX_TRANSFER))
        val received = conn.bulkTransfer(endpointIn!!, buffer, buffer.size, timeoutMs)
        return if (received <= 0) ByteArray(0) else buffer.copyOf(received)
    }

    /** Save into Downloads/EFILibre (Android 10+) or the app's own Downloads folder (older). */
    private fun saveFile(name: String, bytes: ByteArray): String {
        val safeName = name.replace(Regex("[\\\\/:*?\"<>|]"), "_")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                put(MediaStore.Downloads.MIME_TYPE, "application/octet-stream")
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/EFILibre")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val resolver = context.contentResolver
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw BridgeError("save", "Android refused to create the file.")
            resolver.openOutputStream(uri)?.use { it.write(bytes) } ?: throw BridgeError("save", "Could not write the file.")
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            return "Downloads/EFILibre/$safeName"
        }
        val dir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: context.filesDir
        val file = File(dir, safeName)
        file.writeBytes(bytes)
        return file.absolutePath
    }

    companion object {
        private const val CONTROL_TIMEOUT_MS = 5000
        private const val MAX_TRANSFER = 16384 // the largest bulk transfer older Android versions accept
    }
}
