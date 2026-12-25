package com.example.piliplus

import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Bundle
import android.util.Base64
import android.view.WindowManager.LayoutParams
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.security.MessageDigest

class MainActivity : AudioServiceActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val manager = applicationContext.getSystemService(ConnectivityManager::class.java) ?: return
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(
            messenger, "com.example.piliplus/cdn_network",
            StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue()
        ).setMethodCallHandler { call, result ->
            if (call.method == "scope") result.success(cdnScope(manager))
            else result.notImplemented()
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (AndroidHelper.isFoldable) {
            AndroidHelper.ToDart.onConfigurationChanged?.run()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        AndroidHelper.ToDart.onUserLeaveHint?.run()
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration?) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        AndroidHelper.isPipMode = isInPictureInPictureMode
        AndroidHelper.ToDart.onPictureInPictureModeChanged?.run()
    }
}

private fun cdnScope(manager: ConnectivityManager): String {
    val network = manager.activeNetwork ?: return "offline"
    val caps = manager.getNetworkCapabilities(network) ?: return "offline"
    val kind = when {
        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cell"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
        else -> "other"
    }
    val link = manager.getLinkProperties(network)
    val routes = link?.routes.orEmpty()
    val distinctPrefix = routes.any {
        val address = it.destination.address
        !it.isDefaultRoute && !address.isSiteLocalAddress && !address.isLinkLocalAddress &&
            !address.isMulticastAddress && !address.isLoopbackAddress
    }
    val signature = listOf(
        kind, caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN), link?.interfaceName,
        routes.map { "${it.destination}:${it.gateway?.hostAddress}" }.sorted(),
        link?.dnsServers.orEmpty().mapNotNull { it.hostAddress }.sorted(),
        if (distinctPrefix) null else network.networkHandle
    ).joinToString("|")
    val digest = MessageDigest.getInstance("SHA-256").digest(signature.toByteArray())
    return "$kind:" + Base64.encodeToString(
        digest, 0, 12, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING
    )
}
