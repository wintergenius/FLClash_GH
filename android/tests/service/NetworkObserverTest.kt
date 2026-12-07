package com.follow.clash.service

import java.net.InetAddress
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

private class FakeScheduler : NetworkObserverScheduler {
    var nowMillis: Long = 0L
        private set
    var scheduleCalls: Int = 0
        private set

    private val pending = LinkedHashMap<Runnable, Long>()

    val pendingCount: Int
        get() = pending.size

    override fun schedule(task: Runnable, delayMillis: Long) {
        scheduleCalls++
        pending[task] = nowMillis + delayMillis
    }

    override fun cancel(task: Runnable) {
        pending.remove(task)
    }

    fun advanceBy(millis: Long) {
        require(millis >= 0L)
        val target = nowMillis + millis
        while (true) {
            val next = pending.entries
                .filter { it.value <= target }
                .minByOrNull { it.value }
                ?: break
            nowMillis = next.value
            pending.remove(next.key)
            next.key.run()
        }
        nowMillis = target
    }
}

class NetworkObserverTest {

    private val wifiValidated = CapabilitiesSummary(
        isVpn = false,
        isValidated = true,
        transportRank = 0,
    )
    private val wifiUnvalidated = CapabilitiesSummary(
        isVpn = false,
        isValidated = false,
        transportRank = 0,
    )
    private val cellularValidated = CapabilitiesSummary(
        isVpn = false,
        isValidated = true,
        transportRank = 4,
    )

    @Test
    fun `validated cellular beats unvalidated wifi`() {
        val unvalidatedWifi = computeNetworkPriority(
            transportRank = 0,
            isVpn = false,
            isValidated = false,
            losingPenalty = 0,
        )
        val validatedCellular = computeNetworkPriority(
            transportRank = 4,
            isVpn = false,
            isValidated = true,
            losingPenalty = 0,
        )

        assertTrue(validatedCellular < unvalidatedWifi)
    }

    @Test
    fun `validated wifi beats validated cellular until losing`() {
        val validatedWifi = computeNetworkPriority(
            transportRank = 0,
            isVpn = false,
            isValidated = true,
            losingPenalty = 0,
        )
        val losingWifi = computeNetworkPriority(
            transportRank = 0,
            isVpn = false,
            isValidated = true,
            losingPenalty = 10,
        )
        val validatedCellular = computeNetworkPriority(
            transportRank = 4,
            isVpn = false,
            isValidated = true,
            losingPenalty = 0,
        )

        assertTrue(validatedWifi < validatedCellular)
        assertTrue(validatedCellular < losingWifi)
    }

    @Test
    fun `route tracker skips initial startup, offline gaps, and catches 464xlat ipv4 arrival`() {
        val tracker = RouteSwitchTracker()

        // Initial Wi-Fi startup does not reset network.
        assertFalse(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 100L, hasIpv4 = true, hasIpv6 = false),
            ),
        )
        // Duplicate callback is ignored.
        assertFalse(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 100L, hasIpv4 = true, hasIpv6 = false),
            ),
        )
        // Switch to IPv6-only LTE triggers reset.
        assertTrue(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 200L, hasIpv4 = false, hasIpv6 = true),
            ),
        )
        // Delayed 464xlat clat4 IPv4 arrival on the same netHandle triggers reset.
        assertTrue(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 200L, hasIpv4 = true, hasIpv6 = true),
            ),
        )
        // Offline gap does NOT trigger reset while disconnected, avoiding ClientBind spin.
        assertFalse(tracker.onPreferredRoute(null))
        assertTrue(tracker.hadDisconnect)
        // Reconnecting to the very same network after an offline gap triggers reset.
        assertTrue(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 200L, hasIpv4 = true, hasIpv6 = true),
            ),
        )
        assertFalse(tracker.hadDisconnect)
    }

    @Test
    fun `delayed slaac ipv6 flap on active ipv4 wifi does not reset unless vpn ipv6 enabled`() {
        val tracker = RouteSwitchTracker()

        // Initial Wi-Fi with IPv4 only.
        assertFalse(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 300L, hasIpv4 = true, hasIpv6 = false),
                vpnIpv6Enabled = false,
            ),
        )
        // Delayed SLAAC Router Advertisement adds IPv6 on the same Wi-Fi while VPN IPv6 is disabled.
        assertFalse(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 300L, hasIpv4 = true, hasIpv6 = true),
                vpnIpv6Enabled = false,
            ),
        )
        // Subsequent SLAAC expiry on the same Wi-Fi also stays silent when VPN IPv6 is disabled.
        assertFalse(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 300L, hasIpv4 = true, hasIpv6 = false),
                vpnIpv6Enabled = false,
            ),
        )
        // When VPN IPv6 IS enabled, IPv6 arrival on the same network does trigger reset.
        assertTrue(
            tracker.onPreferredRoute(
                RouteFingerprint(netHandle = 300L, hasIpv4 = true, hasIpv6 = true),
                vpnIpv6Enabled = true,
            ),
        )
    }

    @Test
    fun `extractLinkSummary skips link-local and loopback addresses and formats dns`() {
        val ipv6Dns = InetAddress.getByName("2606:4700:4700::1111")
        val summary = extractLinkSummary(
            dnsServers = listOf(
                InetAddress.getByName("1.1.1.1"),
                InetAddress.getByName("1.1.1.1"),
                ipv6Dns,
            ),
            linkAddresses = listOf(
                InetAddress.getByName("127.0.0.1"),
                InetAddress.getByName("fe80::1"),
                InetAddress.getByName("192.168.1.42"),
            ),
        )

        assertEquals(listOf("1.1.1.1:53", "[${ipv6Dns.hostAddress}]:53"), summary.dnsList)
        assertTrue(summary.hasIpv4)
        assertFalse(summary.hasIpv6)
    }

    @Test
    fun `capabilities and link diff-filters ignore rssi flaps and unchanged link properties`() {
        val scheduler = FakeScheduler()
        val dnsUpdates = mutableListOf<String>()
        var resets = 0
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = { dnsUpdates += it },
            onResetNetwork = { resets++ },
            onNetworkLost = { lostCalls++ },
        )
        engine.setTunnelActive(true)

        val link = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)
        engine.onAvailable(100L, wifiValidated, link)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        val schedulesAfterStart = scheduler.scheduleCalls

        // Repeated RSSI/bandwidth callbacks with the same summary must not schedule any wakeup.
        repeat(10) {
            engine.onCapabilitiesChanged(100L, wifiValidated)
        }
        // Repeated unchanged LinkProperties callbacks must not schedule any wakeup.
        repeat(10) {
            engine.onLinkPropertiesChanged(100L, link)
        }
        assertEquals(schedulesAfterStart, scheduler.scheduleCalls)
        assertEquals(0, scheduler.pendingCount)

        // A real capability change (validation lost) does schedule an update.
        engine.onCapabilitiesChanged(100L, wifiUnvalidated)
        assertEquals(schedulesAfterStart + 1, scheduler.scheduleCalls)
        assertEquals(1, scheduler.pendingCount)

        // A real DNS change does schedule an update.
        val nextLink = link.copy(dnsList = listOf("1.1.1.1:53"))
        engine.onLinkPropertiesChanged(100L, nextLink)
        assertEquals(schedulesAfterStart + 2, scheduler.scheduleCalls)

        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("8.8.8.8:53", "1.1.1.1:53"), dnsUpdates)
        assertEquals(0, resets)
        assertEquals(0, lostCalls)
    }

    @Test
    fun `300ms debounce coalesces 464xlat clat ipv4 bring-up into a single network reset`() {
        val scheduler = FakeScheduler()
        var resets = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = { resets++ },
            onNetworkLost = {},
        )
        engine.setTunnelActive(true)
        assertEquals(300L, NETWORK_UPDATE_DELAY_MILLIS)

        // Initial Wi-Fi route.
        engine.onAvailable(
            100L,
            wifiValidated,
            LinkSummary(dnsList = listOf("192.168.1.1:53"), hasIpv4 = true, hasIpv6 = false),
        )
        scheduler.advanceBy(300L)
        assertEquals(0, resets)

        // Switch to LTE: Wi-Fi drops, IPv6-only LTE comes up, CLAT IPv4 arrives 200ms later.
        engine.onLost(100L)
        engine.onAvailable(
            200L,
            cellularValidated.copy(isValidated = false),
            LinkSummary(dnsList = listOf("[2001:4860:4860::8888]:53"), hasIpv4 = false, hasIpv6 = true),
        )
        scheduler.advanceBy(100L)
        engine.onCapabilitiesChanged(200L, cellularValidated)
        scheduler.advanceBy(100L)
        engine.onLinkPropertiesChanged(
            200L,
            LinkSummary(
                dnsList = listOf("[2001:4860:4860::8888]:53"),
                hasIpv4 = true,
                hasIpv6 = true,
            ),
        )

        // At +299ms after the last event, debounce must not have fired yet.
        scheduler.advanceBy(299L)
        assertEquals(0, resets)

        // At +300ms, the full burst coalesces into a single reset.
        scheduler.advanceBy(1L)
        assertEquals(1, resets)
    }

    @Test
    fun `offline grace fires networkLost once after 2500ms and resets cleanly on reconnect`() {
        val scheduler = FakeScheduler()
        val dnsUpdates = mutableListOf<String>()
        var resets = 0
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = { dnsUpdates += it },
            onResetNetwork = { resets++ },
            onNetworkLost = { lostCalls++ },
        )
        engine.setTunnelActive(true)
        assertEquals(2_500L, NETWORK_LOST_GRACE_MILLIS)

        val wifiLink = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)
        engine.onAvailable(100L, wifiValidated, wifiLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("8.8.8.8:53"), dnsUpdates)

        // Lose all networks; non-empty DNS guard must not clear DNS.
        engine.onLost(100L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("8.8.8.8:53"), dnsUpdates)
        assertEquals(0, lostCalls)

        // Right before grace expires: still no networkLost.
        scheduler.advanceBy(NETWORK_LOST_GRACE_MILLIS - 1L)
        assertEquals(0, lostCalls)

        // Grace expires: networkLost fires once.
        scheduler.advanceBy(1L)
        assertEquals(1, lostCalls)

        // Additional addressless network updates while still offline must not re-fire networkLost.
        engine.onAvailable(101L, wifiUnvalidated, LinkSummary())
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS + NETWORK_LOST_GRACE_MILLIS)
        assertEquals(1, lostCalls)

        // Usable network returns -> cancels offline state and resets network.
        engine.onLinkPropertiesChanged(101L, wifiLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(1, resets)
        assertEquals(1, lostCalls)

        // Losing usable addresses on the preferred route (without onLost) also triggers networkLost.
        engine.onLinkPropertiesChanged(101L, LinkSummary())
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS + NETWORK_LOST_GRACE_MILLIS)
        assertEquals(2, lostCalls)
    }

    @Test
    fun `fast handover within 2500ms cancels pending networkLost`() {
        val scheduler = FakeScheduler()
        var resets = 0
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = { resets++ },
            onNetworkLost = { lostCalls++ },
        )
        engine.setTunnelActive(true)

        val link = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)
        engine.onAvailable(100L, wifiValidated, link)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)

        engine.onLost(100L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS + 1_000L)
        assertEquals(0, lostCalls)

        // New network becomes usable well before 2.5s elapses.
        engine.onAvailable(200L, cellularValidated, link)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(1, resets)
        assertEquals(0, lostCalls)

        // Advancing well past the original grace deadline must not trigger networkLost.
        scheduler.advanceBy(5_000L)
        assertEquals(0, lostCalls)
    }

    @Test
    fun `networkLost re-checks live availability when new route arrives just before grace expires`() {
        val scheduler = FakeScheduler()
        var resets = 0
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = { resets++ },
            onNetworkLost = { lostCalls++ },
        )
        engine.setTunnelActive(true)

        val link = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)
        engine.onAvailable(100L, wifiValidated, link)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)

        engine.onLost(100L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS + NETWORK_LOST_GRACE_MILLIS - 100L)
        // New usable route arrives 100ms before grace fires; its updateNetwork is debounced 300ms.
        engine.onAvailable(200L, cellularValidated, link)

        scheduler.advanceBy(100L)
        assertEquals(0, lostCalls)

        scheduler.advanceBy(200L)
        assertEquals(1, resets)
        assertEquals(0, lostCalls)
    }

    @Test
    fun `tunnelActive false keeps DNS updates but suppresses resetNetwork and networkLost`() {
        val scheduler = FakeScheduler()
        val dnsUpdates = mutableListOf<String>()
        var resets = 0
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = { dnsUpdates += it },
            onResetNetwork = { resets++ },
            onNetworkLost = { lostCalls++ },
        )

        // Stopped: DNS still updates, route switches and offline gaps stay quiet.
        engine.onAvailable(
            100L,
            wifiValidated,
            LinkSummary(dnsList = listOf("1.1.1.1:53"), hasIpv4 = true, hasIpv6 = false),
        )
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("1.1.1.1:53"), dnsUpdates)

        engine.onAvailable(
            200L,
            cellularValidated,
            LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false),
        )
        engine.onLost(100L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("1.1.1.1:53", "8.8.8.8:53"), dnsUpdates)
        assertEquals(0, resets)

        // Offline while stopped must never call networkLost.
        engine.onLost(200L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS + NETWORK_LOST_GRACE_MILLIS)
        assertEquals(0, lostCalls)

        // Reconnect while stopped stays silent until activation, then triggers deferred reset.
        engine.onAvailable(
            200L,
            cellularValidated,
            LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false),
        )
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, resets)

        engine.setTunnelActive(true)
        assertEquals(1, resets)
        // Going offline then stopping tunnel during grace cancels pending networkLost.
        engine.onLost(200L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS + 1_000L)
        engine.setTunnelActive(false)
        scheduler.advanceBy(NETWORK_LOST_GRACE_MILLIS)
        assertEquals(0, lostCalls)
    }

    @Test
    fun `stop then roam then start flushes deferred network reset on activate`() {
        val scheduler = FakeScheduler()
        var resets = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = { resets++ },
            onNetworkLost = {},
        )

        val wifiLink = LinkSummary(dnsList = listOf("192.168.1.1:53"), hasIpv4 = true, hasIpv6 = false)
        val lteLink = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)

        // Initial cold start online must NOT trigger a spurious reset on activation.
        engine.onAvailable(100L, wifiValidated, wifiLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        engine.setTunnelActive(true)
        assertEquals(0, resets)

        // Stop VPN on Wi-Fi, roam to LTE while stopped, then receive a non-switching DNS update.
        engine.setTunnelActive(false)
        engine.onLost(100L)
        engine.onAvailable(200L, cellularValidated, lteLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, resets)

        engine.onLinkPropertiesChanged(200L, lteLink.copy(dnsList = listOf("1.1.1.1:53")))
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, resets)

        // Starting VPN on LTE must flush the deferred reset once (non-VPN ProxyService path: alreadyReset = false).
        engine.setTunnelActive(true, alreadyReset = false)
        assertEquals(1, resets)

        // Re-activating without another route change must not reset again.
        engine.setTunnelActive(false)
        engine.setTunnelActive(true)
        assertEquals(1, resets)
    }

    @Test
    fun `setTunnelActive with alreadyReset true clears pending reset without firing duplicate resetNetwork`() {
        val scheduler = FakeScheduler()
        var resets = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = { resets++ },
            onNetworkLost = {},
        )

        val wifiLink = LinkSummary(dnsList = listOf("192.168.1.1:53"), hasIpv4 = true, hasIpv6 = false)
        val lteLink = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)

        engine.onAvailable(100L, wifiValidated, wifiLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        engine.setTunnelActive(true, alreadyReset = true)
        assertEquals(0, resets)

        // Stop -> Roam to LTE while stopped -> arms pendingResetOnActivate.
        engine.setTunnelActive(false)
        engine.onLost(100L)
        engine.onAvailable(200L, cellularValidated, lteLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, resets)

        // VpnService.start() -> Core.startTun() already performed synchronous rebind (alreadyReset = true).
        engine.setTunnelActive(true, alreadyReset = true)
        assertEquals(0, resets)

        // Subsequent non-switching DNS update must NOT fire a stale deferred reset either.
        engine.onLinkPropertiesChanged(200L, lteLink.copy(dnsList = listOf("1.1.1.1:53")))
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, resets)

        // Real subsequent roam while active still resets normally.
        engine.onAvailable(300L, wifiValidated, wifiLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(1, resets)
    }

    @Test
    fun `onAvailable merges with existing entry instead of clobbering fresher capabilities or link`() {
        val scheduler = FakeScheduler()
        val dnsUpdates = mutableListOf<String>()
        var resets = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = { dnsUpdates += it },
            onResetNetwork = { resets++ },
            onNetworkLost = {},
        )
        engine.setTunnelActive(true)

        val wifiLink = LinkSummary(dnsList = listOf("192.168.1.1:53"), hasIpv4 = true, hasIpv6 = false)
        // Callbacks populate capabilities and link properties before a racy/empty onAvailable snapshot.
        engine.onCapabilitiesChanged(100L, wifiValidated)
        engine.onLinkPropertiesChanged(100L, wifiLink)
        // Null capabilities + empty LinkSummary must NOT wipe existing validated capabilities or link.
        engine.onAvailable(100L, capabilities = null, link = LinkSummary())
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("192.168.1.1:53"), dnsUpdates)
        assertEquals(0, resets)

        // Null link snapshot must also preserve existing DNS + IPv4/IPv6 flags (no false offline).
        engine.onAvailable(100L, capabilities = null, link = null)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS + NETWORK_LOST_GRACE_MILLIS)
        assertEquals(listOf("192.168.1.1:53"), dnsUpdates)
        assertEquals(0, resets)

        // Adding cellular while Wi-Fi kept its validated priority (0 < 4) must keep Wi-Fi preferred.
        engine.onAvailable(
            200L,
            cellularValidated,
            LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false),
        )
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("192.168.1.1:53"), dnsUpdates)
        assertEquals(0, resets)
    }

    @Test
    fun `cold-boot offline notifies networkLost and resets when first usable route arrives`() {
        val scheduler = FakeScheduler()
        var resets = 0
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = { resets++ },
            onNetworkLost = { lostCalls++ },
        )

        // Start VPN while cold-boot offline (lastFingerprint == null).
        // Duplicate setTunnelActive(true) must not postpone the original 2.5s deadline.
        engine.setTunnelActive(true)
        scheduler.advanceBy(1_000L)
        engine.setTunnelActive(true)
        scheduler.advanceBy(NETWORK_LOST_GRACE_MILLIS - 1_000L - 1L)
        assertEquals(0, lostCalls)
        scheduler.advanceBy(1L)
        assertEquals(1, lostCalls)

        // First usable LTE network arrives after networkLost fired: must reset to reopen binds.
        engine.onAvailable(
            200L,
            cellularValidated,
            LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false),
        )
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(1, resets)
        assertEquals(1, lostCalls)
    }

    @Test
    fun `start while offline schedules networkLost and cancels if usable route arrives in grace`() {
        val scheduler = FakeScheduler()
        var resets = 0
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = { resets++ },
            onNetworkLost = { lostCalls++ },
        )

        engine.setTunnelActive(true)
        assertEquals(1, scheduler.pendingCount)
        scheduler.advanceBy(1_000L)
        assertEquals(0, lostCalls)

        // Usable route arrives well before grace expires -> cancels networkLost cleanly.
        engine.onAvailable(
            200L,
            cellularValidated,
            LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false),
        )
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, scheduler.pendingCount)
        scheduler.advanceBy(NETWORK_LOST_GRACE_MILLIS)
        assertEquals(0, lostCalls)
        assertEquals(0, resets)
    }

    @Test
    fun `flapping addressless networks while offline do not starve the 2500ms networkLost grace`() {
        val scheduler = FakeScheduler()
        var lostCalls = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = {},
            onNetworkLost = { lostCalls++ },
        )
        engine.setTunnelActive(true)

        engine.onAvailable(
            100L,
            wifiValidated,
            LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false),
        )
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)

        // Go offline -> 300ms later grace timer is scheduled for +2500ms.
        engine.onLost(100L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, lostCalls)

        // Repeated flapping addressless/unvalidated networks must NOT postpone the 2.5s deadline.
        scheduler.advanceBy(800L)
        engine.onAvailable(101L, wifiUnvalidated, LinkSummary())
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS) // +1100ms
        assertEquals(0, lostCalls)

        scheduler.advanceBy(600L) // +1700ms
        engine.onLost(101L)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS) // +2000ms
        assertEquals(0, lostCalls)

        scheduler.advanceBy(100L) // +2100ms
        engine.onAvailable(102L, wifiUnvalidated, LinkSummary())
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS) // +2400ms
        assertEquals(0, lostCalls)

        // Original 2500ms deadline (+100ms remaining) must fire on time.
        scheduler.advanceBy(99L)
        assertEquals(0, lostCalls)
        scheduler.advanceBy(1L)
        assertEquals(1, lostCalls)
    }

    @Test
    fun `onLosing coalesces delayed expiry onto one task for the earliest active deadline`() {
        val scheduler = FakeScheduler()
        val dnsUpdates = mutableListOf<String>()
        var resets = 0
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = { dnsUpdates += it },
            onResetNetwork = { resets++ },
            onNetworkLost = {},
        )
        engine.setTunnelActive(true)

        val wifiLink = LinkSummary(dnsList = listOf("192.168.1.1:53"), hasIpv4 = true, hasIpv6 = false)
        val cellLink = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)
        engine.onAvailable(100L, wifiValidated, wifiLink)
        engine.onAvailable(200L, cellularValidated, cellLink)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("192.168.1.1:53"), dnsUpdates)
        assertEquals(0, resets)

        // Mark cellular losing for 5000ms, then Wi-Fi losing for 1000ms (earlier deadline).
        engine.onLosing(200L, 5_000)
        engine.onLosing(100L, 1_000)
        // Only updateNetworkTask + single coalesced losingExpireTask should be pending.
        assertEquals(2, scheduler.pendingCount)

        // Wait for debounce (300ms): both are penalized (+10), so Wi-Fi (10) still beats cellular (14).
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(1, scheduler.pendingCount) // only losingExpireTask remains

        // Now repeat onLosing on Wi-Fi with 1000ms while cellular is NOT losing -> switch to cellular.
        engine.onAvailable(200L, cellularValidated, cellLink) // clears cellular losing state
        engine.onLosing(100L, 1_000)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        // Cellular (priority 4) beats losing Wi-Fi (priority 10).
        assertEquals(listOf("192.168.1.1:53", "8.8.8.8:53"), dnsUpdates)
        assertEquals(1, resets)

        // At 1000ms + 50ms after onLosing(100L, 1000), losingExpireTask restores Wi-Fi (priority 0).
        scheduler.advanceBy(1_000L + LOSING_EXPIRE_BUFFER_MILLIS - NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(listOf("192.168.1.1:53", "8.8.8.8:53", "192.168.1.1:53"), dnsUpdates)
        assertEquals(2, resets)
        assertEquals(0, scheduler.pendingCount)
    }

    @Test
    fun `onLosing expiry reschedules for later active losing network and cancels on onLost`() {
        val scheduler = FakeScheduler()
        val engine = NetworkObserverEngine(
            scheduler = scheduler,
            clock = { scheduler.nowMillis },
            isVpnIpv6Enabled = { false },
            onUpdateDns = {},
            onResetNetwork = {},
            onNetworkLost = {},
        )
        engine.setTunnelActive(true)

        val link = LinkSummary(dnsList = listOf("8.8.8.8:53"), hasIpv4 = true, hasIpv6 = false)
        engine.onAvailable(100L, wifiValidated, link)
        engine.onAvailable(200L, cellularValidated, link)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)

        // Wi-Fi losing until +1000ms, cellular losing until +4000ms.
        engine.onLosing(100L, 1_000)
        engine.onLosing(200L, 4_000)
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(1, scheduler.pendingCount)

        // After Wi-Fi expiry (+1050ms total), losingExpireTask must re-arm for cellular (+4050ms).
        scheduler.advanceBy(1_000L + LOSING_EXPIRE_BUFFER_MILLIS - NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(1, scheduler.pendingCount)

        // Losing cellular removes its stale timer immediately once debounce finishes.
        engine.onLost(200L)
        assertEquals(1, scheduler.pendingCount) // only updateNetworkTask, losingExpireTask cancelled!
        scheduler.advanceBy(NETWORK_UPDATE_DELAY_MILLIS)
        assertEquals(0, scheduler.pendingCount)
    }
}
