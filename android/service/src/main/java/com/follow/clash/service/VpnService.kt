package com.follow.clash.service

import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.os.Binder
import android.os.Build
import android.os.IBinder
import androidx.core.content.getSystemService
import com.follow.clash.common.AccessControlMode
import com.follow.clash.common.GlobalState
import com.follow.clash.common.RussianPackageMatcher
import com.follow.clash.common.R as CommonR
import com.follow.clash.core.Core
import com.follow.clash.service.models.CIDR
import com.follow.clash.service.models.VpnOptions
import com.follow.clash.service.models.getIpv4RouteAddress
import com.follow.clash.service.models.getIpv6RouteAddress
import com.follow.clash.service.models.toCIDR
import com.follow.clash.service.models.tunMtu
import com.follow.clash.service.models.tunOptions
import com.follow.clash.service.modules.ServiceModules
import java.net.InetSocketAddress
import java.util.concurrent.ConcurrentHashMap
import android.net.VpnService as SystemVpnService

internal fun resolveFamilyRoutes(
    configuredRoutes: List<CIDR>?,
    routeAll: Boolean,
    fallbackRoute: CIDR,
    requiredSubnetRoute: CIDR,
): List<CIDR> {
    val routes = LinkedHashSet<CIDR>()
    if (routeAll || configuredRoutes == null) {
        routes.add(fallbackRoute)
    } else {
        routes.addAll(configuredRoutes)
    }
    routes.add(requiredSubnetRoute)
    return routes.toList()
}

internal class TunLifecycleGate {
    private val lock = Any()
    private var tunRunning = false
    private var generation = 0L
    private var destroyed = false

    fun beginStart(): Long = synchronized(lock) {
        check(!destroyed) { "VpnService has been destroyed" }
        ++generation
    }

    fun beginRefresh(): Long = synchronized(lock) {
        check(!destroyed && tunRunning) { "VPN tunnel is not running" }
        generation
    }

    fun invalidate(markDestroyed: Boolean = false) = synchronized(lock) {
        if (markDestroyed) {
            destroyed = true
        }
        generation++
    }

    fun commitHandOff(
        expectedGeneration: Long,
        requireActiveTun: Boolean,
        detachFd: () -> Int,
        startCoreTun: (Int) -> Boolean,
        stopCoreTun: () -> Unit,
    ) = synchronized(lock) {
        check(!destroyed && generation == expectedGeneration) {
            "VPN service lifecycle changed during tunnel establishment"
        }
        if (requireActiveTun) {
            check(tunRunning) { "VPN tunnel is no longer running" }
        }
        val fd = detachFd()
        tunRunning = true
        try {
            check(startCoreTun(fd)) { "Core rejected the tun file descriptor" }
        } catch (error: Throwable) {
            runCatching { stopLocked(stopCoreTun) }
            throw error
        }
    }

    fun stop(stopCoreTun: () -> Unit) = synchronized(lock) {
        stopLocked(stopCoreTun)
    }

    private fun stopLocked(stopCoreTun: () -> Unit) {
        generation++
        if (tunRunning) {
            tunRunning = false
            stopCoreTun()
        }
    }
}

class VpnService : SystemVpnService(), ManagedService {
    private val modules = ServiceModules(this)
    private val binder = LocalBinder()
    private val tunLifecycle = TunLifecycleGate()

    override fun onDestroy() {
        try {
            cleanup(markDestroyed = true)
        } finally {
            super.onDestroy()
        }
    }

    private val connectivity by lazy {
        getSystemService<ConnectivityManager>()
    }
    private val uidPackageNameMap = ConcurrentHashMap<Int, String>()
    private val observedDynamicRussianPackages = ConcurrentHashMap.newKeySet<String>()

    internal fun evictCachedUid(uid: Int) {
        if (uid >= 0) {
            uidPackageNameMap.remove(uid)
        }
    }

    internal fun recordDynamicRussianPackage(packageName: String) {
        if (packageName.isNotBlank()) {
            observedDynamicRussianPackages.add(packageName)
        }
    }

    internal fun forgetDynamicRussianPackage(packageName: String) {
        observedDynamicRussianPackages.remove(packageName)
    }

    private fun resolveUid(
        protocol: Int,
        source: InetSocketAddress,
        target: InetSocketAddress,
    ): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return -1
        }
        return connectivity?.getConnectionOwnerUid(protocol, source, target) ?: -1
    }

    private fun resolvePackage(uid: Int): String {
        val cached = uidPackageNameMap[uid]
        if (cached != null) return cached
        val packageName = packageManager
            .getPackagesForUid(uid)
            ?.firstOrNull()
            ?.takeIf { it.isNotEmpty() }
            .orEmpty()
        return uidPackageNameMap.putIfAbsent(uid, packageName) ?: packageName
    }

    private val VpnOptions.tunAddress
        get(): String = buildString {
            append(IPV4_ADDRESS)
            if (ipv6) {
                append(",")
                append(IPV6_ADDRESS)
            }
        }

    private val VpnOptions.tunDns
        get(): String {
            if (dnsHijacking) {
                return NET_ANY
            }
            return buildString {
                append(DNS)
                if (ipv6) {
                    append(",")
                    append(DNS6)
                }
            }
        }

    override fun onLowMemory() {
        lowCoreMemory()
        super.onLowMemory()
    }

    override fun onTrimMemory(level: Int) {
        trimCoreMemory(level)
        super.onTrimMemory(level)
    }

    inner class LocalBinder : Binder() {
        val service: VpnService
            get() = this@VpnService
    }

    override fun onBind(intent: Intent): IBinder? =
        if (intent.action == SystemVpnService.SERVICE_INTERFACE) {
            super.onBind(intent)
        } else {
            binder
        }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Android starts always-on VPN through this callback instead of FlClash's bound-service
        // path. Notify the app layer so it can restore Core and fully initialize the VPN service.
        notifyVpnStartRequested()
        return super.onStartCommand(intent, flags, startId)
    }

    override fun onRevoke() {
        stop()
        notifyVpnRevoked()
    }

    private fun handleStart(
        options: VpnOptions,
        expectedGeneration: Long,
        requireActiveTun: Boolean,
    ) {
        val tunPfd = with(Builder()) {
            addAddressAndRoutes(options)
            addDnsServers(options)
            setMtu(options.tunMtu)
            configureAccessControl(options)
            setSession(getString(CommonR.string.app_name))
            setBlocking(false)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                setMetered(false)
            }
            // Never call allowBypass(): keeping virtualNetwork->isSecure() == true in AOSP netd
            // blocks apps inside the tunnel from binding raw sockets to the physical network and
            // protects cold-start Tile/Always-On sessions before Flutter config migration runs.
            // Never call setHttpProxy(): GhostHop Android runs zero-port TUN mode (`systemProxy = false`),
            // so omitting it unconditionally protects cold-start Tile/Always-On sessions upgraded from
            // pre-v1.0.5 `flutter.sharedState` (`systemProxy: true`) against closed 127.0.0.1:7890.
            establish()
                ?: error("VPN establishment was rejected by the system")
        }
        var handedOffToCore = false
        try {
            tunLifecycle.commitHandOff(
                expectedGeneration = expectedGeneration,
                requireActiveTun = requireActiveTun,
                detachFd = {
                    tunPfd.detachFd().also { handedOffToCore = true }
                },
                startCoreTun = { fd ->
                    // A Core that fails to take the descriptor leaves the system
                    // routes pointing at an interface nothing reads, and it no
                    // longer keeps its own sockets out of them: every connection
                    // then hangs until it times out. Tear the VPN down instead of
                    // reporting a start that only looks successful.
                    Core.startTun(
                        fd = fd,
                        protect = this::protect,
                        resolveUid = this::resolveUid,
                        resolvePackage = this::resolvePackage,
                        stack = options.stack,
                        address = options.tunAddress,
                        dns = options.tunDns,
                        options = options.tunOptions,
                    )
                },
                stopCoreTun = Core::stopTun,
            )
        } finally {
            if (!handedOffToCore) {
                runCatching { tunPfd.close() }
            }
        }
    }

    private fun Builder.addAddressAndRoutes(options: VpnOptions) {
        val ipv4Address = IPV4_ADDRESS.toCIDR()
        addAddress(ipv4Address.address, ipv4Address.prefixLength)
        addRoutes(
            routes = options::getIpv4RouteAddress,
            fallbackRoute = IPV4_DEFAULT_ROUTE.toCIDR(),
            requiredSubnetRoute = IPV4_ROUTE.toCIDR(),
            routeAll = options.routeAddress.isEmpty(),
        )

        if (options.ipv6) {
            try {
                val ipv6Address = IPV6_ADDRESS.toCIDR()
                addAddress(ipv6Address.address, ipv6Address.prefixLength)
            } catch (_: Exception) {
                GlobalState.log("IPv6 VPN address is not supported")
            }
            addRoutes(
                routes = options::getIpv6RouteAddress,
                fallbackRoute = IPV6_DEFAULT_ROUTE.toCIDR(),
                requiredSubnetRoute = IPV6_ROUTE.toCIDR(),
                routeAll = options.routeAddress.isEmpty(),
            )
        }
    }

    // Flutter lists every family it routes, so a family missing from a
    // non-empty list is one whose routes were all excluded. Always include
    // the TUN interface subnet route so AOSP netd/DnsResolver sees DNS/DNS6
    // as reachable in `table tun0` even when `bypassPrivateRoute` subtracts
    // `fc00::/7` (or custom exclusions overlap `198.18.0.0/30`).
    private fun Builder.addRoutes(
        routes: () -> List<CIDR>,
        fallbackRoute: CIDR,
        requiredSubnetRoute: CIDR,
        routeAll: Boolean,
    ) {
        val resolved = resolveFamilyRoutes(
            configuredRoutes = runCatching(routes).getOrNull(),
            routeAll = routeAll,
            fallbackRoute = fallbackRoute,
            requiredSubnetRoute = requiredSubnetRoute,
        )
        try {
            resolved.forEach { route ->
                addRoute(route.address, route.prefixLength)
            }
        } catch (_: Exception) {
            addRoute(fallbackRoute.address, fallbackRoute.prefixLength)
            addRoute(requiredSubnetRoute.address, requiredSubnetRoute.prefixLength)
        }
    }

    private fun Builder.addDnsServers(options: VpnOptions) {
        addDnsServer(DNS)
        if (options.ipv6) {
            addDnsServer(DNS6)
        }
    }

    private fun Builder.configureAccessControl(options: VpnOptions) {
        val accessControl = options.accessControlProps
        if (!accessControl.enable) return
        when (accessControl.mode) {
            AccessControlMode.ACCEPT_SELECTED -> {
                var appliedCount = 0
                var missingCount = 0
                (accessControl.acceptList.toSet() + packageName).forEach { name ->
                    if (addApplication(name, ::addAllowedApplication)) {
                        appliedCount++
                    } else {
                        missingCount++
                    }
                }
                GlobalState.log(
                    "Access control: allowed $appliedCount installed apps " +
                        "(skipped uninstalled: $missingCount)",
                )
            }

            AccessControlMode.REJECT_SELECTED -> {
                val autoDetected = if (accessControl.autoRejectRussian) {
                    RussianPackageMatcher.findInstalledRussianPackages(
                        packageManager = packageManager,
                        appPackageName = packageName,
                    ) + observedDynamicRussianPackages
                } else {
                    emptySet()
                }
                val targets = RussianPackageMatcher.resolveEffectiveRejectSet(
                    explicitRejectList = accessControl.rejectList,
                    autoDetectedRussian = autoDetected,
                    autoRejectExcludedList = accessControl.autoRejectExcludedList,
                    autoRejectRussian = accessControl.autoRejectRussian,
                    appPackageName = packageName,
                )
                var appliedCount = 0
                var missingCount = 0
                targets.forEach { name ->
                    if (addApplication(name, ::addDisallowedApplication)) {
                        appliedCount++
                    } else {
                        missingCount++
                    }
                }
                GlobalState.log(
                    "Access control: disallowed $appliedCount installed apps " +
                        "(auto-RU: ${autoDetected.size}, skipped uninstalled: $missingCount)",
                )
            }
        }
    }

    // A selected package that was uninstalled since must not veto the whole tunnel.
    private fun addApplication(name: String, add: (String) -> Builder): Boolean = try {
        add(name)
        true
    } catch (_: PackageManager.NameNotFoundException) {
        false
    }

    override fun start() {
        try {
            val expectedGeneration = tunLifecycle.beginStart()
            modules.start()
            handleStart(
                options = requireNotNull(ServiceConfig.vpnOptions) { "VPN options are missing" },
                expectedGeneration = expectedGeneration,
                requireActiveTun = false,
            )
        } catch (error: Throwable) {
            runCatching { stop() }
            throw error
        }
    }

    fun refresh(options: VpnOptions) {
        val expectedGeneration = tunLifecycle.beginRefresh()
        GlobalState.log("Refreshing VPN tunnel")
        handleStart(
            options = options,
            expectedGeneration = expectedGeneration,
            requireActiveTun = true,
        )
    }

    override fun stop() {
        try {
            cleanup(markDestroyed = false)
        } finally {
            stopSelf()
        }
    }

    private fun cleanup(markDestroyed: Boolean = false) {
        tunLifecycle.invalidate(markDestroyed)
        try {
            modules.stop()
        } finally {
            runCatching { tunLifecycle.stop(Core::stopTun) }
            uidPackageNameMap.clear()
            observedDynamicRussianPackages.clear()
        }
    }

    companion object {
        // mihomo's own TUN default: 198.18.0.0/15 is benchmarking space no LAN
        // uses, and its fake-ip pool starts at .4, past this /30.
        internal const val IPV4_ADDRESS = "198.18.0.1/30"
        internal const val IPV4_ROUTE = "198.18.0.0/30"
        internal const val IPV6_ADDRESS = "fd7a:3c91:e4b2::1/126"
        internal const val IPV6_ROUTE = "fd7a:3c91:e4b2::/126"
        internal const val DNS = "198.18.0.2"
        internal const val DNS6 = "fd7a:3c91:e4b2::2"
        private const val NET_ANY = "0.0.0.0"
        private const val IPV4_DEFAULT_ROUTE = "0.0.0.0/0"
        private const val IPV6_DEFAULT_ROUTE = "::/0"
    }
}
