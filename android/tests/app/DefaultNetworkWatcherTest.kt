package com.follow.clash.plugins

import org.junit.Assert.assertEquals
import org.junit.Test

private class FakeDefaultNetworkScheduler : DefaultNetworkScheduler {
    var nowMillis: Long = 0L
        private set
    var postCalls: Int = 0
        private set
    var postDelayedCalls: Int = 0
        private set

    private val pending = LinkedHashMap<Runnable, Long>()

    val pendingCount: Int
        get() = pending.size

    override fun post(task: Runnable) {
        postCalls++
        pending[task] = nowMillis
    }

    override fun postDelayed(task: Runnable, delayMillis: Long) {
        postDelayedCalls++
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

class DefaultNetworkWatcherTest {

    @Test
    fun `same-handle rssi and bandwidth flaps do not schedule or emit`() {
        val scheduler = FakeDefaultNetworkScheduler()
        val emitted = mutableListOf<Map<String, Boolean>>()
        val tracker = DefaultNetworkTracker(scheduler) { emitted += it }

        val lteVpn = DefaultNetworkState(wifi = false, vpn = true)
        tracker.start(100L to lteVpn)
        scheduler.advanceBy(0L)
        assertEquals(listOf(mapOf("wifi" to false, "vpn" to true)), emitted)

        val delayedBefore = scheduler.postDelayedCalls
        // Repeated cellular RSSI / bandwidth callbacks on same handle must do zero scheduling.
        repeat(20) {
            tracker.onCapabilitiesChanged(100L, lteVpn)
        }
        assertEquals(delayedBefore, scheduler.postDelayedCalls)
        assertEquals(0, scheduler.pendingCount)
        assertEquals(1, emitted.size)
    }

    @Test
    fun `direct wifi A to wifi B handoff emits once after settle so SSID and local IP refresh`() {
        val scheduler = FakeDefaultNetworkScheduler()
        val emitted = mutableListOf<Map<String, Boolean>>()
        val tracker = DefaultNetworkTracker(scheduler) { emitted += it }

        val wifiState = DefaultNetworkState(wifi = true, vpn = false)
        tracker.start(100L to wifiState, initialWifiHandle = 100L)
        scheduler.advanceBy(0L)
        assertEquals(listOf(mapOf("wifi" to true, "vpn" to false)), emitted)

        // Same Wi-Fi A RSSI flaps and duplicate onWifiAvailable stay completely silent.
        val delayedBefore = scheduler.postDelayedCalls
        repeat(5) {
            tracker.onCapabilitiesChanged(100L, wifiState)
            tracker.onWifiAvailable(100L)
        }
        assertEquals(delayedBefore, scheduler.postDelayedCalls)
        assertEquals(1, emitted.size)

        // Direct roam to Wi-Fi B (handle=200) with identical {wifi=true, vpn=false} emits once at 500ms.
        tracker.onAvailable(200L)
        tracker.onCapabilitiesChanged(200L, wifiState)
        tracker.onWifiAvailable(200L)
        tracker.onWifiLost(100L)
        scheduler.advanceBy(SETTLE_MILLIS - 1L)
        assertEquals(1, emitted.size)
        scheduler.advanceBy(1L)
        assertEquals(
            listOf(
                mapOf("wifi" to true, "vpn" to false),
                mapOf("wifi" to true, "vpn" to false),
            ),
            emitted,
        )

        // Subsequent RSSI flaps on Wi-Fi B (handle=200) stay silent again.
        val delayedAfter = scheduler.postDelayedCalls
        repeat(5) {
            tracker.onCapabilitiesChanged(200L, wifiState)
        }
        assertEquals(delayedAfter, scheduler.postDelayedCalls)
        assertEquals(2, emitted.size)
    }

    @Test
    fun `wifi handover while VPN holds constant default handle emits once after settle`() {
        val scheduler = FakeDefaultNetworkScheduler()
        val emitted = mutableListOf<Map<String, Boolean>>()
        val tracker = DefaultNetworkTracker(scheduler) { emitted += it }

        val vpnHandle = 999L
        val vpnOverWifi = DefaultNetworkState(wifi = true, vpn = true)
        tracker.start(vpnHandle to vpnOverWifi, initialWifiHandle = 100L)
        scheduler.advanceBy(0L)
        assertEquals(listOf(mapOf("wifi" to true, "vpn" to true)), emitted)

        // RSSI/BW updates on the constant VPN default handle must schedule 0 tasks and emit 0 events.
        val delayedBefore = scheduler.postDelayedCalls
        repeat(10) {
            tracker.onCapabilitiesChanged(vpnHandle, vpnOverWifi)
        }
        assertEquals(delayedBefore, scheduler.postDelayedCalls)
        assertEquals(1, emitted.size)

        // Make-before-break CafeWiFi (wifiHandle=100) -> HomeWiFi (wifiHandle=200) under active VPN.
        tracker.onWifiAvailable(200L)
        scheduler.advanceBy(100L)
        // Old CafeWiFi drops after HomeWiFi became active -> does not reset or duplicate emit.
        tracker.onWifiLost(100L)
        scheduler.advanceBy(SETTLE_MILLIS - 101L)
        assertEquals(1, emitted.size)
        scheduler.advanceBy(1L)
        assertEquals(
            listOf(
                mapOf("wifi" to true, "vpn" to true),
                mapOf("wifi" to true, "vpn" to true),
            ),
            emitted,
        )

        // RSSI updates after handover on VPN handle remain completely silent.
        val delayedAfter = scheduler.postDelayedCalls
        repeat(10) {
            tracker.onCapabilitiesChanged(vpnHandle, vpnOverWifi)
        }
        assertEquals(delayedAfter, scheduler.postDelayedCalls)
        assertEquals(2, emitted.size)
    }

    @Test
    fun `break-before-make wifi handover while VPN active coalesces into one emit`() {
        val scheduler = FakeDefaultNetworkScheduler()
        val emitted = mutableListOf<Map<String, Boolean>>()
        val tracker = DefaultNetworkTracker(scheduler) { emitted += it }

        val vpnHandle = 999L
        val vpnOverWifi = DefaultNetworkState(wifi = true, vpn = true)
        tracker.start(vpnHandle to vpnOverWifi, initialWifiHandle = 100L)
        scheduler.advanceBy(0L)
        assertEquals(1, emitted.size)

        // CafeWiFi drops, HomeWiFi connects 100ms later (within settle window) -> single emit at 600ms.
        tracker.onWifiLost(100L)
        scheduler.advanceBy(100L)
        tracker.onWifiAvailable(200L)
        scheduler.advanceBy(SETTLE_MILLIS - 1L)
        assertEquals(1, emitted.size)
        scheduler.advanceBy(1L)
        assertEquals(2, emitted.size)
    }

    @Test
    fun `real transport transitions emit once after settle and transient flaps to same handle are suppressed`() {
        val scheduler = FakeDefaultNetworkScheduler()
        val emitted = mutableListOf<Map<String, Boolean>>()
        val tracker = DefaultNetworkTracker(scheduler) { emitted += it }

        val wifiState = DefaultNetworkState(wifi = true, vpn = false)
        val cellState = DefaultNetworkState(wifi = false, vpn = false)

        tracker.start(100L to wifiState, initialWifiHandle = 100L)
        scheduler.advanceBy(0L)
        assertEquals(listOf(mapOf("wifi" to true, "vpn" to false)), emitted)

        // Transient flap away and back to same handle within SETTLE_MILLIS produces no redundant emission.
        tracker.onCapabilitiesChanged(200L, cellState)
        scheduler.advanceBy(200L)
        tracker.onCapabilitiesChanged(100L, wifiState)
        scheduler.advanceBy(SETTLE_MILLIS)
        assertEquals(1, emitted.size)

        // Sustained transition to cellular emits once at SETTLE_MILLIS.
        tracker.onCapabilitiesChanged(200L, cellState)
        scheduler.advanceBy(SETTLE_MILLIS - 1L)
        assertEquals(1, emitted.size)
        scheduler.advanceBy(1L)
        assertEquals(
            listOf(
                mapOf("wifi" to true, "vpn" to false),
                mapOf("wifi" to false, "vpn" to false),
            ),
            emitted,
        )
    }

    @Test
    fun `stop cancels pending emissions and clears lastEmitted so restart emits fresh state`() {
        val scheduler = FakeDefaultNetworkScheduler()
        val emitted = mutableListOf<Map<String, Boolean>>()
        val tracker = DefaultNetworkTracker(scheduler) { emitted += it }

        val wifiState = DefaultNetworkState(wifi = true, vpn = true)
        tracker.start(100L to wifiState, initialWifiHandle = 50L)
        scheduler.advanceBy(0L)
        assertEquals(1, emitted.size)

        // Schedule a loss, then stop before settle expires.
        tracker.onLost(100L)
        tracker.onWifiLost(50L)
        assertEquals(1, scheduler.pendingCount)
        tracker.stop()
        assertEquals(0, scheduler.pendingCount)
        scheduler.advanceBy(SETTLE_MILLIS * 2)
        assertEquals(1, emitted.size)

        // Restarting with the exact same state re-emits because stop() cleared lastEmitted.
        tracker.start(100L to wifiState, initialWifiHandle = 50L)
        scheduler.advanceBy(0L)
        assertEquals(2, emitted.size)
        assertEquals(mapOf("wifi" to true, "vpn" to true), emitted.last())
    }
}
