package com.localcloud.local_cloud_app

import android.app.PictureInPictureParams
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Rational
import android.view.WindowManager
import com.ryanheise.audioservice.AudioServiceFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.Executors

class MainActivity : AudioServiceFragmentActivity() {
    private val channelName = "com.nodecloud/security"
    private val videoChannelName = "com.nodecloud/video"
    private val deviceStateChannelName = "com.nodecloud/device_state"
    private val keystoreChannelName = "com.nodecloud/keystore"
    private val networkChannelName = "com.nodecloud/network"
    private var videoChannel: MethodChannel? = null
    private var networkChannel: MethodChannel? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val keystoreExecutor = Executors.newFixedThreadPool(4)

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                if (call.method == "setFlagSecure") {
                    val secure = call.argument<Boolean>("secure") ?: false
                    runOnUiThread {
                        if (secure) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        }
                    }
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }

        videoChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, videoChannelName)
        videoChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "setBrightness" -> {
                    val value = (call.argument<Double>("value") ?: 0.5).toFloat().coerceIn(0.01f, 1.0f)
                    runOnUiThread {
                        val lp = window.attributes
                        lp.screenBrightness = value
                        window.attributes = lp
                    }
                    result.success(null)
                }
                "resetBrightness" -> {
                    runOnUiThread {
                        val lp = window.attributes
                        lp.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                        window.attributes = lp
                    }
                    result.success(null)
                }
                "isPipSupported" -> {
                    result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                }
                "enterPip" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val w = (call.argument<Int>("aspectWidth") ?: 16).coerceAtLeast(1)
                        val h = (call.argument<Int>("aspectHeight") ?: 9).coerceAtLeast(1)
                        val ratio = Rational(w, h)
                        val params = PictureInPictureParams.Builder()
                            .setAspectRatio(ratio)
                            .build()
                        val entered = enterPictureInPictureMode(params)
                        result.success(entered)
                    } else {
                        result.success(false)
                    }
                }
                "openExternalVideo" -> {
                    val url = call.argument<String>("url") ?: ""
                    if (url.isNotEmpty()) {
                        try {
                            val intent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(Uri.parse(url), "video/*")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(Intent.createChooser(intent, "Open with Video / Cast App"))
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, deviceStateChannelName)
            .setMethodCallHandler { call, result ->
                if (call.method == "getDeviceTransferState") {
                    result.success(readDeviceTransferState())
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, keystoreChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "ensureDeviceKeypair" -> {
                        val alias = (call.argument<String>("alias") ?: "").trim()
                        if (alias.isEmpty()) {
                            result.error("invalid_alias", "Keystore alias is required", null)
                            return@setMethodCallHandler
                        }
                        try {
                            result.success(ensureDeviceKeypairPem(alias))
                        } catch (e: Exception) {
                            result.error("keystore_error", e.message, null)
                        }
                    }
                    "signPayload" -> {
                        val alias = (call.argument<String>("alias") ?: "").trim()
                        val payload = call.argument<ByteArray>("payload")
                        if (alias.isEmpty() || payload == null) {
                            result.error("invalid_args", "alias and payload are required", null)
                            return@setMethodCallHandler
                        }
                        keystoreExecutor.execute {
                            try {
                                val signed = signWithKeystore(alias, payload)
                                runOnUiThread { result.success(signed) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("keystore_sign_error", e.message, null) }
                            }
                        }
                    }
                    "deleteDeviceKeypair" -> {
                        val alias = (call.argument<String>("alias") ?: "").trim()
                        if (alias.isEmpty()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        try {
                            val ks = KeyStore.getInstance("AndroidKeyStore")
                            ks.load(null)
                            if (ks.containsAlias(alias)) {
                                ks.deleteEntry(alias)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("keystore_delete_error", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        networkChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, networkChannelName)
        networkChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "bindProcessToWifi" -> result.success(bindProcessToWifi())
                "unbindProcessNetwork" -> {
                    unbindProcessNetwork()
                    result.success(true)
                }
                "isOnWifi" -> result.success(isWifiConnected())
                else -> result.notImplemented()
            }
        }
        registerNetworkChangeCallback()
    }

    override fun onDestroy() {
        unregisterNetworkChangeCallback()
        keystoreExecutor.shutdown()
        super.onDestroy()
    }

    private fun findWifiNetwork(cm: ConnectivityManager): Network? {
        for (net in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(net)
            if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                return net
            }
        }
        return null
    }

    private fun isWifiConnected(): Boolean {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return false
            findWifiNetwork(cm) != null
        } catch (_: Exception) {
            false
        }
    }

    private fun bindProcessToWifi(): Boolean {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return false
            val wifi = findWifiNetwork(cm) ?: return false
            cm.bindProcessToNetwork(wifi)
        } catch (_: Exception) {
            false
        }
    }

    private fun unbindProcessNetwork() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            cm.bindProcessToNetwork(null)
        } catch (_: Exception) {}
    }

    private fun registerNetworkChangeCallback() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            if (networkCallback != null) return
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    runOnUiThread { networkChannel?.invokeMethod("onNetworkChanged", null) }
                }

                override fun onLost(network: Network) {
                    runOnUiThread { networkChannel?.invokeMethod("onNetworkChanged", null) }
                }
            }
            val req = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                .build()
            cm.registerNetworkCallback(req, cb)
            networkCallback = cb
        } catch (_: Exception) {}
    }

    private fun unregisterNetworkChangeCallback() {
        try {
            val cb = networkCallback ?: return
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            cm.unregisterNetworkCallback(cb)
            networkCallback = null
        } catch (_: Exception) {}
    }

    private fun ensureDeviceKeypairPem(alias: String): String {
        val ks = KeyStore.getInstance("AndroidKeyStore")
        ks.load(null)
        if (!ks.containsAlias(alias)) {
            val kpg = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
            val spec = KeyGenParameterSpec.Builder(
                alias,
                KeyProperties.PURPOSE_SIGN
            )
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .build()
            kpg.initialize(spec)
            kpg.generateKeyPair()
        }
        val cert = ks.getCertificate(alias)
            ?: throw IllegalStateException("Certificate missing for keystore alias '$alias'")
        val spkiB64 = Base64.encodeToString(cert.publicKey.encoded, Base64.NO_WRAP)
        val wrapped = spkiB64.chunked(64).joinToString("\n")
        return "-----BEGIN PUBLIC KEY-----\n$wrapped\n-----END PUBLIC KEY-----\n"
    }

    private fun signWithKeystore(alias: String, payload: ByteArray): ByteArray {
        val ks = KeyStore.getInstance("AndroidKeyStore")
        ks.load(null)
        val entry = ks.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
            ?: throw IllegalStateException("PrivateKeyEntry missing for keystore alias '$alias'")
        val sig = Signature.getInstance("SHA256withECDSA")
        sig.initSign(entry.privateKey)
        sig.update(payload)
        return sig.sign()
    }

    private fun readDeviceTransferState(): Map<String, Any> {
        var isCharging = false
        try {
            val batteryIntent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val plugged = batteryIntent?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
            isCharging = plugged != 0
        } catch (_: Exception) {}

        var networkType = "none"
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            val net = cm?.activeNetwork
            val caps = if (net != null) cm.getNetworkCapabilities(net) else null
            if (caps != null) {
                networkType = when {
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                    else -> "none"
                }
            }
        } catch (_: Exception) {}

        return mapOf(
            "isCharging" to isCharging,
            "networkType" to networkType,
        )
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        videoChannel?.invokeMethod("onPipChanged", isInPictureInPictureMode)
    }
}
