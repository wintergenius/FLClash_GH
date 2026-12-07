package com.follow.clash.service

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkCapabilities.TRANSPORT_SATELLITE
import android.net.NetworkCapabilities.TRANSPORT_USB
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import androidx.core.content.getSystemService
import com.follow.clash.common.GlobalState
import com.follow.clash.core.Core
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.util.concurrent.ConcurrentHashMap

internal data class RouteFingerprint(
    val netHandle: Long,
    val hasIpv4: Boolean,
    val hasIpv6: Boolean,
) {
    val hasUsableAddress: Boolean
        get() = hasIpv4 || hasIpv6
}

internal data class CapabilitiesSummary(
    val isVpn: Boolean,
    val isValidated: Boolean,
    val transportRank: Int,
)

internal data class LinkSummary(
    val dnsList: List<String> = emptyList(),
    val hasIpv4: Boolean = false,
    val hasIpv6: Boolean = false,
)

internal fun extractLinkSummary(
    dnsServers: List<InetAddress>,
    linkAddresses: List<InetAddress>,
): LinkSummary {
    val formattedDns = dnsServers
        .mapNotNull { address -> address.asSocketAddressTextOrNull(DNS_PORT) }
        .distinct()
    var v4 = false
    var v6 = false
    for (addr in linkAddresses) {
        if (addr.isLinkLocalAddress || addr.isLoopbackAddress) continue
        when (addr) {
            is Inet4Address -> v4 = true
            is Inet6Address -> v6 = true
        }
    }
    return LinkSummary(
        dnsList = formattedDns,
        hasIpv4 = v4,
        hasIpv6 = v6,
    )
}

internal class RouteSwitchTracker {
    var lastFingerprint: RouteFingerprint? = null
        private set
    var hadDisconnect: Boolean = false
        private set

    fun onPreferredRoute(
        fingerprint: RouteFingerprint?,
        vpnIpv6Enabled: Boolean = false,
    ): Boolean {
        if (fingerprint == null || !fingerprint.hasUsableAddress) {
            if (lastFingerprint != null) {
                hadDisconnect = true
            }
            return false
        }
        val previous = lastFingerprint
        val shouldReset = when {
            previous == null -> false
            hadDisconnect -> true
            fingerprint.netHandle != previous.netHandle -> true
            fingerprint.hasIpv4 != previous.hasIpv4 -> true
            vpnIpv6Enabled && fingerprint.hasIpv6 != previous.hasIpv6 -> true
            else -> false
        }
        lastFingerprint = fingerprint
        hadDisconnect = false
        return shouldReset
    }
}

internal fun computeNetworkPriority(
    transportRank: Int,
    isVpn: Boolean,
    isValidated: Boolean,
    losingPenalty: Int,
): Int {
    if (isVpn) return 900
    val validationPenalty = if (isValidated) 0 else 100
    return transportRank + validationPenalty + losingPenalty
}

internal interface NetworkObserverScheduler {
    fun schedule(task: Runnable, delayMillis: Long)

    fun cancel(task: Runnable)
}

internal class NetworkObserverEngine(
    private val scheduler: NetworkObserverScheduler,
    private val clock: () -> Long,
    private val isVpnIpv6Enabled: () -> Boolean,
    private val fallbackCapabilities: (Long) -> CapabilitiesSummary? = { null },
    private val onUpdateDns: (String) -> Unit,
    private val onResetNetwork: () -> Unit,
    private val onNetworkLost: () -> Unit,
) {
    private data class NetworkInfo(
        var losingUntilMillis: Long = 0L,
        var capabilities: CapabilitiesSummary? = null,
        var link: LinkSummary = LinkSummary(),
    ) {
        fun priorityPenalty(nowMillis: Long): Int =
            if (losingUntilMillis > nowMillis) 10 else 0
    }

    private data class UpdateActions(
        val dnsToUpdate: String? = null,
        val shouldResetNetwork: Boolean = false,
    )

    private val stateLock = Any()
    private val networkInfos = LinkedHashMap<Long, NetworkInfo>()
    private var currentDnsList: List<String> = emptyList()
    private val routeSwitchTracker = RouteSwitchTracker()

    @Volatile
    private var tunnelActive: Boolean = false
    private var notifiedNetworkLost: Boolean = false
    private var networkLostScheduled: Boolean = false
    private var pendingResetOnActivate: Boolean = false

    private val updateNetworkTask = Runnable(::runUpdateNetwork)
    private val networkLostTask = Runnable(::runNetworkLost)
    private val losingExpireTask = Runnable(::runLosingExpired)

    fun setTunnelActive(active: Boolean, alreadyReset: Boolean = false) {
        val shouldReset = synchronized(stateLock) {
            tunnelActive = active
            if (!active) {
                scheduler.cancel(networkLostTask)
                networkLostScheduled = false
                notifiedNetworkLost = false
                false
            } else {
                val preferred = selectPreferredLocked(clock())
                val offline = preferred == null ||
                    (!preferred.value.link.hasIpv4 && !preferred.value.link.hasIpv6)
                if (offline) {
                    if (alreadyReset) {
                        pendingResetOnActivate = false
                    }
                    if (!notifiedNetworkLost && !networkLostScheduled) {
                        networkLostScheduled = true
                        scheduler.schedule(networkLostTask, NETWORK_LOST_GRACE_MILLIS)
                    }
                    false
                } else if (alreadyReset) {
                    pendingResetOnActivate = false
                    false
                } else if (pendingResetOnActivate) {
                    pendingResetOnActivate = false
                    true
                } else {
                    false
                }
            }
        }
        if (shouldReset) {
            onResetNetwork()
        }
    }

    fun onAvailable(
        netHandle: Long,
        capabilities: CapabilitiesSummary?,
        link: LinkSummary?,
    ) {
        synchronized(stateLock) {
            val previous = networkInfos[netHandle]
            val mergedCapabilities = capabilities ?: previous?.capabilities
            val mergedLink = when {
                link == null -> previous?.link ?: LinkSummary()
                previous == null -> link
                else -> LinkSummary(
                    dnsList = link.dnsList.ifEmpty { previous.link.dnsList },
                    hasIpv4 = link.hasIpv4 || previous.link.hasIpv4,
                    hasIpv6 = link.hasIpv6 || previous.link.hasIpv6,
                )
            }
            networkInfos[netHandle] = NetworkInfo(
                capabilities = mergedCapabilities,
                link = mergedLink,
            )
            scheduleUpdateNetworkLocked()
            if (previous != null && previous.losingUntilMillis > 0L) {
                rescheduleLosingExpiryLocked(clock())
            }
        }
    }

    fun onCapabilitiesChanged(
        netHandle: Long,
        summary: CapabilitiesSummary,
    ) {
        synchronized(stateLock) {
            val existing = networkInfos[netHandle]
            if (existing != null) {
                if (existing.capabilities == summary) {
                    return
                }
                existing.capabilities = summary
            } else {
                networkInfos[netHandle] = NetworkInfo(capabilities = summary)
            }
            scheduleUpdateNetworkLocked()
        }
    }

    fun onLinkPropertiesChanged(
        netHandle: Long,
        link: LinkSummary,
    ) {
        synchronized(stateLock) {
            val existing = networkInfos[netHandle]
            if (existing != null) {
                if (existing.link == link) {
                    return
                }
                existing.link = link
            } else {
                networkInfos[netHandle] = NetworkInfo(
                    capabilities = fallbackCapabilities(netHandle),
                    link = link,
                )
            }
            scheduleUpdateNetworkLocked()
        }
    }

    fun onLosing(netHandle: Long, maxMsToLive: Int) {
        synchronized(stateLock) {
            val info = networkInfos[netHandle] ?: return
            val now = clock()
            info.losingUntilMillis = if (maxMsToLive > 0) now + maxMsToLive.toLong() else now
            scheduleUpdateNetworkLocked()
            rescheduleLosingExpiryLocked(now)
        }
    }

    fun onLost(netHandle: Long) {
        synchronized(stateLock) {
            val removed = networkInfos.remove(netHandle)
            scheduleUpdateNetworkLocked()
            if (removed != null && removed.losingUntilMillis > 0L) {
                rescheduleLosingExpiryLocked(clock())
            }
        }
    }

    // Coalesces the burst of onAvailable + onCapabilitiesChanged +
    // onLinkPropertiesChanged (+ 464xlat clat4 bring-up) into a single switch.
    private fun scheduleUpdateNetworkLocked() {
        scheduler.schedule(updateNetworkTask, NETWORK_UPDATE_DELAY_MILLIS)
    }

    private fun rescheduleLosingExpiryLocked(now: Long) {
        scheduler.cancel(losingExpireTask)
        val earliest = networkInfos.values
            .asSequence()
            .map { it.losingUntilMillis }
            .filter { it > now }
            .minOrNull()
            ?: return
        val delayMillis = (earliest - now + LOSING_EXPIRE_BUFFER_MILLIS).coerceAtLeast(1L)
        scheduler.schedule(losingExpireTask, delayMillis)
    }

    private fun networkPriorityLocked(
        netHandle: Long,
        info: NetworkInfo,
        now: Long,
    ): Int {
        val summary = info.capabilities
            ?: fallbackCapabilities(netHandle)?.also { info.capabilities = it }
            ?: return 1000
        return computeNetworkPriority(
            transportRank = summary.transportRank,
            isVpn = summary.isVpn,
            isValidated = summary.isValidated,
            losingPenalty = info.priorityPenalty(now),
        )
    }

    private fun selectPreferredLocked(now: Long): Map.Entry<Long, NetworkInfo>? =
        networkInfos.entries.minByOrNull { (handle, info) ->
            networkPriorityLocked(handle, info, now)
        }

    private fun evaluateNetworkLocked(now: Long): UpdateActions {
        val preferred = selectPreferredLocked(now)
        val dnsList = preferred?.value?.link?.dnsList.orEmpty()
        var dnsToUpdate: String? = null
        // Never overwrite Core system DNS with an empty string when all networks
        // transiently disappear.
        if (dnsList.isNotEmpty() && dnsList != currentDnsList) {
            currentDnsList = dnsList
            dnsToUpdate = dnsList.joinToString(",")
        }

        val fingerprint = preferred?.let { (netHandle, info) ->
            RouteFingerprint(
                netHandle = netHandle,
                hasIpv4 = info.link.hasIpv4,
                hasIpv6 = info.link.hasIpv6,
            )
        }
        val vpnIpv6Enabled = isVpnIpv6Enabled()
        val switched = routeSwitchTracker.onPreferredRoute(
            fingerprint = fingerprint,
            vpnIpv6Enabled = vpnIpv6Enabled,
        )

        val offline = fingerprint == null || !fingerprint.hasUsableAddress
        val shouldResetNetwork = if (offline) {
            if (tunnelActive && !notifiedNetworkLost && !networkLostScheduled) {
                networkLostScheduled = true
                scheduler.schedule(networkLostTask, NETWORK_LOST_GRACE_MILLIS)
            }
            false
        } else {
            val wasNotifiedLost = notifiedNetworkLost
            scheduler.cancel(networkLostTask)
            networkLostScheduled = false
            notifiedNetworkLost = false
            val needsReset = switched || wasNotifiedLost || pendingResetOnActivate
            if (tunnelActive) {
                pendingResetOnActivate = false
                needsReset
            } else {
                if (needsReset) {
                    pendingResetOnActivate = true
                }
                false
            }
        }

        return UpdateActions(
            dnsToUpdate = dnsToUpdate,
            shouldResetNetwork = shouldResetNetwork,
        )
    }

    private fun dispatchActions(actions: UpdateActions) {
        actions.dnsToUpdate?.let(onUpdateDns)
        if (actions.shouldResetNetwork) {
            onResetNetwork()
        }
    }

    private fun runUpdateNetwork() {
        val actions = synchronized(stateLock) {
            evaluateNetworkLocked(clock())
        }
        dispatchActions(actions)
    }

    private fun runLosingExpired() {
        val actions = synchronized(stateLock) {
            val now = clock()
            val result = evaluateNetworkLocked(now)
            rescheduleLosingExpiryLocked(now)
            result
        }
        dispatchActions(actions)
    }

    private fun runNetworkLost() {
        val shouldNotify = synchronized(stateLock) {
            if (!networkLostScheduled) {
                return@synchronized false
            }
            networkLostScheduled = false
            if (!tunnelActive || notifiedNetworkLost) {
                return@synchronized false
            }
            val preferred = selectPreferredLocked(clock())
            val offline = preferred == null ||
                (!preferred.value.link.hasIpv4 && !preferred.value.link.hasIpv6)
            if (!offline) {
                return@synchronized false
            }
            notifiedNetworkLost = true
            true
        }
        if (shouldNotify) {
            onNetworkLost()
        }
    }
}

// Outlives every service run: the Core also tests delays and updates providers
// while stopped, and a `system` nameserver has no upstream until DNS arrives here.
object NetworkObserver {

    private val networkByHandle = ConcurrentHashMap<Long, Network>()
    private val connectivity by lazy {
        GlobalState.application.getSystemService<ConnectivityManager>()
    }
    private val scheduler = object : NetworkObserverScheduler {
        private val handlerDelegate = lazy {
            Handler(HandlerThread("NetworkObserve").apply { start() }.looper)
        }

        override fun schedule(task: Runnable, delayMillis: Long) {
            val handler = handlerDelegate.value
            handler.removeCallbacks(task)
            handler.postDelayed(task, delayMillis)
        }

        override fun cancel(task: Runnable) {
            if (handlerDelegate.isInitialized()) {
                handlerDelegate.value.removeCallbacks(task)
            }
        }
    }
    private val engine = NetworkObserverEngine(
        scheduler = scheduler,
        clock = SystemClock::elapsedRealtime,
        isVpnIpv6Enabled = { ServiceConfig.vpnOptions?.ipv6 == true },
        fallbackCapabilities = { handle ->
            networkByHandle[handle]?.let { connectivity?.getNetworkCapabilities(it)?.toSummary() }
        },
        onUpdateDns = Core::updateDNS,
        onResetNetwork = Core::resetNetwork,
        onNetworkLost = Core::networkLost,
    )
    private var started = false

    private val request = NetworkRequest.Builder().apply {
        addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            addCapability(NetworkCapabilities.NET_CAPABILITY_FOREGROUND)
        }
        addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
    }.build()

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            val handle = network.networkHandle
            networkByHandle[handle] = network
            val capabilities = connectivity?.getNetworkCapabilities(network)?.toSummary()
            val link = connectivity?.getLinkProperties(network)?.toLinkSummary()
            engine.onAvailable(handle, capabilities, link)
        }

        override fun onCapabilitiesChanged(
            network: Network,
            networkCapabilities: NetworkCapabilities,
        ) {
            val handle = network.networkHandle
            networkByHandle.putIfAbsent(handle, network)
            engine.onCapabilitiesChanged(handle, networkCapabilities.toSummary())
        }

        override fun onLosing(network: Network, maxMsToLive: Int) {
            engine.onLosing(network.networkHandle, maxMsToLive)
        }

        override fun onLost(network: Network) {
            val handle = network.networkHandle
            networkByHandle.remove(handle)
            engine.onLost(handle)
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            val handle = network.networkHandle
            networkByHandle.putIfAbsent(handle, network)
            engine.onLinkPropertiesChanged(handle, linkProperties.toLinkSummary())
        }
    }

    fun setTunnelActive(active: Boolean, alreadyReset: Boolean = false) {
        engine.setTunnelActive(active, alreadyReset = alreadyReset)
    }

    @Synchronized
    fun start() {
        if (started) return
        runCatching { requireNotNull(connectivity).registerNetworkCallback(request, callback) }
            .onSuccess { started = true }
            .onFailure { error -> GlobalState.log("Unable to observe networks: $error") }
    }

    private fun NetworkCapabilities.toSummary(): CapabilitiesSummary {
        val isVpn = hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        val isValidated = hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        val transportRank = when {
            hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 0
            hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 1
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                hasTransport(TRANSPORT_USB) -> 2

            hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH) -> 3
            hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 4
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM &&
                hasTransport(TRANSPORT_SATELLITE) -> 5

            else -> 20
        }
        return CapabilitiesSummary(
            isVpn = isVpn,
            isValidated = isValidated,
            transportRank = transportRank,
        )
    }

    private fun LinkProperties.toLinkSummary(): LinkSummary = extractLinkSummary(
        dnsServers = dnsServers,
        linkAddresses = linkAddresses.map { it.address },
    )
}

private const val DNS_PORT = 53
internal const val NETWORK_UPDATE_DELAY_MILLIS = 300L
internal const val NETWORK_LOST_GRACE_MILLIS = 2_500L
internal const val LOSING_EXPIRE_BUFFER_MILLIS = 50L

private fun InetAddress.asSocketAddressTextOrNull(port: Int): String? {
    val host = hostAddress ?: return null
    return when (this) {
        is Inet6Address -> "[$host]:$port"
        is Inet4Address -> "$host:$port"
        else -> null
    }
}
