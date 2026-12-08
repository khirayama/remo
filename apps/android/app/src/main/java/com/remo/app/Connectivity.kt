package com.remo.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext

/**
 * True when Android reports a validated network, which is what the geocoder
 * and the backup need. Location capture does not: GNSS keeps producing fixes
 * in airplane mode or offline.
 */
internal fun ConnectivityManager?.isOnline(): Boolean {
    val manager = this ?: return false
    val network = manager.activeNetwork ?: return false
    val capabilities = manager.getNetworkCapabilities(network) ?: return false
    return capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
        capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
}

/** Observes the default network for as long as the caller is composed. */
@Composable
internal fun rememberOnlineState(): Boolean {
    val context = LocalContext.current
    val manager = remember(context) { context.getSystemService(ConnectivityManager::class.java) }
    var online by remember(manager) { mutableStateOf(manager.isOnline()) }
    DisposableEffect(manager) {
        if (manager == null) {
            return@DisposableEffect onDispose {}
        }
        val handler = Handler(Looper.getMainLooper())
        fun refresh() {
            handler.post { online = manager.isOnline() }
        }
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = refresh()
            override fun onLost(network: Network) = refresh()
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = refresh()
        }
        manager.registerDefaultNetworkCallback(callback)
        refresh()
        onDispose {
            handler.removeCallbacksAndMessages(null)
            runCatching { manager.unregisterNetworkCallback(callback) }
        }
    }
    return online
}
