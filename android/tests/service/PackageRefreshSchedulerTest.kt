package com.follow.clash.service

import android.content.Intent
import com.follow.clash.common.AccessControlMode
import com.follow.clash.service.models.AccessControlProps
import com.follow.clash.service.models.VpnOptions
import com.follow.clash.service.modules.PACKAGE_REFRESH_COOLDOWN_MS
import com.follow.clash.service.modules.PACKAGE_REFRESH_DEBOUNCE_MS
import com.follow.clash.service.modules.PackageBroadcastEvent
import com.follow.clash.service.modules.PackageRefreshMatch
import com.follow.clash.service.modules.PackageRefreshScheduler
import com.follow.clash.service.modules.evaluatePackageInstallForRefresh
import com.follow.clash.service.modules.processPackageBroadcast
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PackageRefreshSchedulerTest {
    private val selfPkg = "com.follow.clash"

    private fun rejectVpnOptions(
        enable: Boolean = true,
        accessControlEnable: Boolean = true,
        mode: AccessControlMode = AccessControlMode.REJECT_SELECTED,
        rejectList: List<String> = listOf("com.idamob.tinkoff.android", "ru.sberbankmobile"),
        autoRejectRussian: Boolean = true,
        autoRejectExcludedList: List<String>? = null,
    ) = VpnOptions(
        enable = enable,
        port = 0,
        ipv6 = true,
        dnsHijacking = true,
        accessControlProps = AccessControlProps(
            enable = accessControlEnable,
            mode = mode,
            acceptList = emptyList(),
            rejectList = rejectList,
            autoRejectRussian = autoRejectRussian,
            autoRejectExcludedList = autoRejectExcludedList,
        ),
        allowBypass = false,
        systemProxy = false,
        bypassDomain = emptyList(),
        stack = "gvisor",
        routeAddress = emptyList(),
    )

    @Test
    fun `debounces a burst of matching installs within 1500ms into a single refresh`() = runTest {
        var refreshes = 0
        val scheduler = PackageRefreshScheduler(
            scope = backgroundScope,
            debounceMs = PACKAGE_REFRESH_DEBOUNCE_MS,
            cooldownMs = PACKAGE_REFRESH_COOLDOWN_MS,
            clock = { testScheduler.currentTime },
            onRefresh = { refreshes++ },
        )

        scheduler.schedule()
        advanceTimeBy(500L)
        runCurrent()
        assertEquals(0, refreshes)

        scheduler.schedule()
        advanceTimeBy(500L)
        runCurrent()
        assertEquals(0, refreshes)

        scheduler.schedule()
        advanceTimeBy(1_499L)
        runCurrent()
        assertEquals(0, refreshes)

        advanceTimeBy(1L)
        runCurrent()
        assertEquals(1, refreshes)
    }

    @Test
    fun `enforces 8000ms cooldown and runs a single trailing refresh at lastRefreshAt plus cooldown`() =
        runTest {
            var refreshes = 0
            val scheduler = PackageRefreshScheduler(
                scope = backgroundScope,
                debounceMs = PACKAGE_REFRESH_DEBOUNCE_MS,
                cooldownMs = PACKAGE_REFRESH_COOLDOWN_MS,
                clock = { testScheduler.currentTime },
                onRefresh = { refreshes++ },
            )

            // First refresh fires at t = 1500ms.
            scheduler.schedule()
            advanceTimeBy(PACKAGE_REFRESH_DEBOUNCE_MS)
            runCurrent()
            assertEquals(1, refreshes)

            // Burst during cooldown (t = 2000ms and t = 3000ms) coalesces to t = 9500ms.
            advanceTimeBy(500L)
            scheduler.schedule()
            advanceTimeBy(1_000L)
            scheduler.schedule()

            advanceTimeBy(6_499L)
            runCurrent()
            assertEquals(1, refreshes)

            advanceTimeBy(1L)
            runCurrent()
            assertEquals(2, refreshes)
        }

    @Test
    fun `install arriving after cooldown expires uses normal 1500ms debounce`() = runTest {
        var refreshes = 0
        val scheduler = PackageRefreshScheduler(
            scope = backgroundScope,
            debounceMs = PACKAGE_REFRESH_DEBOUNCE_MS,
            cooldownMs = PACKAGE_REFRESH_COOLDOWN_MS,
            clock = { testScheduler.currentTime },
            onRefresh = { refreshes++ },
        )

        scheduler.schedule()
        advanceTimeBy(PACKAGE_REFRESH_DEBOUNCE_MS)
        runCurrent()
        assertEquals(1, refreshes)

        advanceTimeBy(PACKAGE_REFRESH_COOLDOWN_MS + 1_000L)
        scheduler.schedule()
        advanceTimeBy(PACKAGE_REFRESH_DEBOUNCE_MS - 1L)
        runCurrent()
        assertEquals(1, refreshes)

        advanceTimeBy(1L)
        runCurrent()
        assertEquals(2, refreshes)
    }

    @Test
    fun `cancel stops pending refresh and ignores subsequent schedules`() = runTest {
        var refreshes = 0
        val scheduler = PackageRefreshScheduler(
            scope = backgroundScope,
            debounceMs = PACKAGE_REFRESH_DEBOUNCE_MS,
            cooldownMs = PACKAGE_REFRESH_COOLDOWN_MS,
            clock = { testScheduler.currentTime },
            onRefresh = { refreshes++ },
        )

        scheduler.schedule()
        advanceTimeBy(1_000L)
        scheduler.cancel()
        scheduler.schedule()
        advanceTimeBy(PACKAGE_REFRESH_COOLDOWN_MS * 2)
        runCurrent()

        assertEquals(0, refreshes)
    }

    @Test
    fun `ignores EXTRA_REPLACING updates for refresh while still evicting cached uid`() {
        val evictedUids = mutableListOf<Int>()
        var refreshScheduled = 0

        val match = processPackageBroadcast(
            event = PackageBroadcastEvent(
                action = Intent.ACTION_PACKAGE_ADDED,
                packageName = "com.idamob.tinkoff.android",
                uid = 10245,
                isReplacing = true,
            ),
            options = rejectVpnOptions(),
            selfPackageName = selfPkg,
            evictCachedUid = evictedUids::add,
            recordDynamicRussianPackage = { error("must not record on update") },
            forgetDynamicRussianPackage = { error("must not forget on update") },
            isDynamicRussianPackage = { error("must not probe on update") },
            scheduleRefresh = { refreshScheduled++ },
        )

        assertEquals(PackageRefreshMatch.NONE, match)
        assertEquals(listOf(10245), evictedUids)
        assertEquals(0, refreshScheduled)
    }

    @Test
    fun `triggers refresh for curated rejectList hit without invoking dynamic matcher`() {
        val evictedUids = mutableListOf<Int>()
        var dynamicCalls = 0
        var refreshScheduled = 0

        val match = processPackageBroadcast(
            event = PackageBroadcastEvent(
                action = Intent.ACTION_PACKAGE_ADDED,
                packageName = "com.idamob.tinkoff.android",
                uid = 10301,
                isReplacing = false,
            ),
            options = rejectVpnOptions(autoRejectRussian = false),
            selfPackageName = selfPkg,
            evictCachedUid = evictedUids::add,
            recordDynamicRussianPackage = { error("explicit rejectList does not record dynamic") },
            forgetDynamicRussianPackage = { error("must not forget on install") },
            isDynamicRussianPackage = {
                dynamicCalls++
                true
            },
            scheduleRefresh = { refreshScheduled++ },
        )

        assertEquals(PackageRefreshMatch.EXPLICIT_REJECT_LIST, match)
        assertEquals(listOf(10301), evictedUids)
        assertEquals(0, dynamicCalls)
        assertEquals(1, refreshScheduled)
    }

    @Test
    fun `triggers refresh and records package for dynamic Russian install unless user opted out`() {
        val recorded = mutableListOf<String>()
        var refreshScheduled = 0

        val matched = processPackageBroadcast(
            event = PackageBroadcastEvent(
                action = Intent.ACTION_PACKAGE_ADDED,
                packageName = "ru.regional.newbank",
                uid = 10302,
                isReplacing = false,
            ),
            options = rejectVpnOptions(autoRejectRussian = true),
            selfPackageName = selfPkg,
            evictCachedUid = {},
            recordDynamicRussianPackage = recorded::add,
            forgetDynamicRussianPackage = {},
            isDynamicRussianPackage = { it == "ru.regional.newbank" },
            scheduleRefresh = { refreshScheduled++ },
        )

        assertEquals(PackageRefreshMatch.AUTO_RUSSIAN, matched)
        assertEquals(listOf("ru.regional.newbank"), recorded)
        assertEquals(1, refreshScheduled)

        val excluded = processPackageBroadcast(
            event = PackageBroadcastEvent(
                action = Intent.ACTION_PACKAGE_ADDED,
                packageName = "ru.regional.newbank",
                uid = 10302,
                isReplacing = false,
            ),
            options = rejectVpnOptions(
                autoRejectRussian = true,
                autoRejectExcludedList = listOf("ru.regional.newbank"),
            ),
            selfPackageName = selfPkg,
            evictCachedUid = {},
            recordDynamicRussianPackage = recorded::add,
            forgetDynamicRussianPackage = {},
            isDynamicRussianPackage = { error("excluded package must not be probed") },
            scheduleRefresh = { refreshScheduled++ },
        )

        assertEquals(PackageRefreshMatch.NONE, excluded)
        assertEquals(1, refreshScheduled)
    }

    @Test
    fun `evicts uid and forgets dynamic package on full removal without refreshing vpn`() {
        val evictedUids = mutableListOf<Int>()
        val forgotten = mutableListOf<String>()
        var refreshScheduled = 0

        val match = processPackageBroadcast(
            event = PackageBroadcastEvent(
                action = Intent.ACTION_PACKAGE_FULLY_REMOVED,
                packageName = "ru.regional.newbank",
                uid = 10302,
                isReplacing = false,
            ),
            options = rejectVpnOptions(),
            selfPackageName = selfPkg,
            evictCachedUid = evictedUids::add,
            recordDynamicRussianPackage = {},
            forgetDynamicRussianPackage = forgotten::add,
            isDynamicRussianPackage = { error("must not probe on removal") },
            scheduleRefresh = { refreshScheduled++ },
        )

        assertEquals(PackageRefreshMatch.NONE, match)
        assertEquals(listOf(10302), evictedUids)
        assertEquals(listOf("ru.regional.newbank"), forgotten)
        assertEquals(0, refreshScheduled)
    }

    @Test
    fun `ignores self package, disabled vpn or access control, and acceptSelected mode`() {
        val cases = listOf(
            evaluatePackageInstallForRefresh(
                event = PackageBroadcastEvent(Intent.ACTION_PACKAGE_ADDED, selfPkg, 10001, false),
                options = rejectVpnOptions(rejectList = listOf(selfPkg)),
                selfPackageName = selfPkg,
                isDynamicRussianPackage = { true },
            ),
            evaluatePackageInstallForRefresh(
                event = PackageBroadcastEvent(Intent.ACTION_PACKAGE_ADDED, "ru.sberbankmobile", 10002, false),
                options = null,
                selfPackageName = selfPkg,
                isDynamicRussianPackage = { true },
            ),
            evaluatePackageInstallForRefresh(
                event = PackageBroadcastEvent(Intent.ACTION_PACKAGE_ADDED, "ru.sberbankmobile", 10002, false),
                options = rejectVpnOptions(enable = false),
                selfPackageName = selfPkg,
                isDynamicRussianPackage = { true },
            ),
            evaluatePackageInstallForRefresh(
                event = PackageBroadcastEvent(Intent.ACTION_PACKAGE_ADDED, "ru.sberbankmobile", 10002, false),
                options = rejectVpnOptions(accessControlEnable = false),
                selfPackageName = selfPkg,
                isDynamicRussianPackage = { true },
            ),
            evaluatePackageInstallForRefresh(
                event = PackageBroadcastEvent(Intent.ACTION_PACKAGE_ADDED, "ru.sberbankmobile", 10002, false),
                options = rejectVpnOptions(mode = AccessControlMode.ACCEPT_SELECTED),
                selfPackageName = selfPkg,
                isDynamicRussianPackage = { true },
            ),
        )

        assertTrue(cases.all { it == PackageRefreshMatch.NONE })
    }
}
