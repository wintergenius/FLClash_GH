package com.follow.clash.plugins

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import com.follow.clash.common.GlobalState

internal data class DefaultNetworkState(
    val wifi: Boolean = false,
    val vpn: Boolean = false,
) {
    fun toMap(): Map<String, Boolean> = mapOf(
        "wifi" to wifi,
        "vpn" to vpn,
    )
}

internal data class EmittedNetwork(
    val handle: Long?,
    val wifiHandle: Long?,
    val state: DefaultNetworkState,
)

internal interface DefaultNetworkScheduler {
    fun post(task: Runnable)

    fun postDelayed(task: Runnable, delayMillis: Long)

    fun cancel(task: Runnable)
}

internal class DefaultNetworkTracker(
    private val scheduler: DefaultNetworkScheduler,
    private val onChanged: (Map<String, Boolean>) -> Unit,
) {
    private val lock = Any()
    private var active = false
    private var current: Pair<Long, DefaultNetworkState>? = null
    private val activeWifiHandles = LinkedHashSet<Long>()
    private var lastEmitted: EmittedNetwork? = null

    private val report = Runnable {
        val toEmit = synchronized(lock) {
            if (!active) {
                return@synchronized null
            }
            val currentSnapshot = current
            val next = EmittedNetwork(
                handle = currentSnapshot?.first,
                wifiHandle = activeWifiHandles.lastOrNull(),
                state = currentSnapshot?.second ?: DefaultNetworkState(),
            )
            if (next == lastEmitted) {
                return@synchronized null
            }
            lastEmitted = next
            next.state.toMap()
        }
        if (toEmit != null) {
            onChanged(toEmit)
        }
    }

    fun start(
        initial: Pair<Long, DefaultNetworkState>?,
        initialWifiHandle: Long? = null,
    ) {
        synchronized(lock) {
            active = true
            current = initial
            activeWifiHandles.clear()
            if (initialWifiHandle != null) {
                activeWifiHandles.add(initialWifiHandle)
            }
            lastEmitted = null
            scheduler.cancel(report)
            scheduler.post(report)
        }
    }

    fun stop() {
        synchronized(lock) {
            active = false
            current = null
            activeWifiHandles.clear()
            lastEmitted = null
            scheduler.cancel(report)
        }
    }

    fun onAvailable(netHandle: Long) {
        synchronized(lock) {
            if (!active) return
            if (current?.first == netHandle) {
                return
            }
            scheduleLocked()
        }
    }

    fun onCapabilitiesChanged(netHandle: Long, state: DefaultNetworkState) {
        synchronized(lock) {
            if (!active) return
            val previous = current
            if (previous != null && previous.first == netHandle && previous.second == state) {
                return
            }
            current = netHandle to state
            scheduleLocked()
        }
    }

    fun onLost(netHandle: Long) {
        synchronized(lock) {
            if (!active) return
            if (current?.first != netHandle) {
                return
            }
            current = null
            scheduleLocked()
        }
    }

    fun onWifiAvailable(netHandle: Long) {
        synchronized(lock) {
            if (!active) return
            val previousWifi = activeWifiHandles.lastOrNull()
            activeWifiHandles.remove(netHandle)
            activeWifiHandles.add(netHandle)
            if (activeWifiHandles.lastOrNull() == previousWifi) {
                return
            }
            scheduleLocked()
        }
    }

    fun onWifiLost(netHandle: Long) {
        synchronized(lock) {
            if (!active) return
            val previousWifi = activeWifiHandles.lastOrNull()
            if (!activeWifiHandles.remove(netHandle)) {
                return
            }
            if (activeWifiHandles.lastOrNull() == previousWifi) {
                return
            }
            scheduleLocked()
        }
    }

    private fun scheduleLocked() {
        scheduler.cancel(report)
        scheduler.postDelayed(report, SETTLE_MILLIS)
    }
}

// `activeNetwork` can name the previous default for seconds after the callbacks moved on.
class DefaultNetworkWatcher(
    private val connectivity: ConnectivityManager,
    private val onChanged: (Map<String, Boolean>) -> Unit,
) {
    private val handler = Handler(Looper.getMainLooper())
    private val scheduler = object : DefaultNetworkScheduler {
        override fun post(task: Runnable) {
            handler.post(task)
        }

        override fun postDelayed(task: Runnable, delayMillis: Long) {
            handler.postDelayed(task, delayMillis)
        }

        override fun cancel(task: Runnable) {
            handler.removeCallbacks(task)
        }
    }
    private val tracker = DefaultNetworkTracker(scheduler, onChanged)
    private var defaultRegistered = false
    private var wifiRegistered = false

    private val wifiRequest = NetworkRequest.Builder()
        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
        .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        .build()

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = tracker.onAvailable(network.networkHandle)

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            tracker.onCapabilitiesChanged(network.networkHandle, capabilities.toDefaultNetworkState())
        }

        override fun onLost(network: Network) = tracker.onLost(network.networkHandle)
    }

    // Tracks physical non-VPN Wi-Fi handle changes while VpnService holds a constant default handle.
    // Intentionally omits onCapabilitiesChanged to avoid RSSI/bandwidth wakeups.
    private val wifiCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = tracker.onWifiAvailable(network.networkHandle)

        override fun onLost(network: Network) = tracker.onWifiLost(network.networkHandle)
    }

    fun start() {
        if (defaultRegistered || wifiRegistered) return
        val initial = connectivity.activeNetwork?.let { network ->
            connectivity.getNetworkCapabilities(network)?.let { capabilities ->
                network.networkHandle to capabilities.toDefaultNetworkState()
            }
        }
        val initialWifiHandle = initial
            ?.takeIf { (_, state) -> state.wifi && !state.vpn }
            ?.first
        tracker.start(initial, initialWifiHandle)
        runCatching { connectivity.registerDefaultNetworkCallback(callback) }
            .onSuccess { defaultRegistered = true }
            .onFailure { error -> GlobalState.log("Unable to watch the default network: $error") }
        runCatching { connectivity.registerNetworkCallback(wifiRequest, wifiCallback) }
            .onSuccess { wifiRegistered = true }
            .onFailure { error -> GlobalState.log("Unable to watch Wi-Fi networks: $error") }
    }

    fun stop() {
        tracker.stop()
        if (defaultRegistered) {
            defaultRegistered = false
            runCatching { connectivity.unregisterNetworkCallback(callback) }
        }
        if (wifiRegistered) {
            wifiRegistered = false
            runCatching { connectivity.unregisterNetworkCallback(wifiCallback) }
        }
    }

    private fun NetworkCapabilities.toDefaultNetworkState(): DefaultNetworkState =
        DefaultNetworkState(
            wifi = hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                hasTransport(NetworkCapabilities.TRANSPORT_WIFI_AWARE),
            vpn = hasTransport(NetworkCapabilities.TRANSPORT_VPN),
        )
}

internal const val SETTLE_MILLIS = 500L
