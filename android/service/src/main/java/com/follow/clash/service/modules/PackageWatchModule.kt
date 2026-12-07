package com.follow.clash.service.modules

import android.content.Intent
import android.os.SystemClock
import com.follow.clash.common.AccessControlMode
import com.follow.clash.common.BroadcastAction
import com.follow.clash.common.GlobalState
import com.follow.clash.common.RussianPackageMatcher
import com.follow.clash.common.receiveBroadcastFlow
import com.follow.clash.common.sendBroadcast
import com.follow.clash.service.ServiceConfig
import com.follow.clash.service.VpnService
import com.follow.clash.service.models.VpnOptions
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal const val PACKAGE_REFRESH_DEBOUNCE_MS = 1_500L
internal const val PACKAGE_REFRESH_COOLDOWN_MS = 8_000L

internal data class PackageBroadcastEvent(
    val action: String?,
    val packageName: String?,
    val uid: Int,
    val isReplacing: Boolean,
)

internal enum class PackageRefreshMatch {
    NONE,
    EXPLICIT_REJECT_LIST,
    AUTO_RUSSIAN,
}

internal fun evaluatePackageInstallForRefresh(
    event: PackageBroadcastEvent,
    options: VpnOptions?,
    selfPackageName: String,
    isDynamicRussianPackage: (String) -> Boolean,
): PackageRefreshMatch {
    if (event.action != Intent.ACTION_PACKAGE_ADDED) return PackageRefreshMatch.NONE
    if (event.isReplacing) return PackageRefreshMatch.NONE
    val pkg = event.packageName?.takeIf { it.isNotBlank() } ?: return PackageRefreshMatch.NONE
    if (pkg == selfPackageName) return PackageRefreshMatch.NONE

    val vpnOptions = options ?: return PackageRefreshMatch.NONE
    val accessControl = vpnOptions.accessControlProps
    if (!vpnOptions.enable ||
        !accessControl.enable ||
        accessControl.mode != AccessControlMode.REJECT_SELECTED
    ) {
        return PackageRefreshMatch.NONE
    }

    if (pkg in accessControl.rejectList) {
        return PackageRefreshMatch.EXPLICIT_REJECT_LIST
    }

    if (accessControl.autoRejectRussian &&
        pkg !in accessControl.autoRejectExcludedList.orEmpty() &&
        isDynamicRussianPackage(pkg)
    ) {
        return PackageRefreshMatch.AUTO_RUSSIAN
    }

    return PackageRefreshMatch.NONE
}

internal fun processPackageBroadcast(
    event: PackageBroadcastEvent,
    options: VpnOptions?,
    selfPackageName: String,
    evictCachedUid: (Int) -> Unit,
    recordDynamicRussianPackage: (String) -> Unit,
    forgetDynamicRussianPackage: (String) -> Unit,
    isDynamicRussianPackage: (String) -> Boolean,
    scheduleRefresh: () -> Unit,
): PackageRefreshMatch {
    evictCachedUid(event.uid)
    if (event.action == Intent.ACTION_PACKAGE_FULLY_REMOVED) {
        event.packageName?.takeIf { it.isNotBlank() }?.let(forgetDynamicRussianPackage)
        return PackageRefreshMatch.NONE
    }
    val match = evaluatePackageInstallForRefresh(
        event = event,
        options = options,
        selfPackageName = selfPackageName,
        isDynamicRussianPackage = isDynamicRussianPackage,
    )
    if (match == PackageRefreshMatch.NONE) {
        return PackageRefreshMatch.NONE
    }
    val pkg = event.packageName ?: return PackageRefreshMatch.NONE
    if (match == PackageRefreshMatch.AUTO_RUSSIAN) {
        recordDynamicRussianPackage(pkg)
    }
    scheduleRefresh()
    return match
}

internal class PackageRefreshScheduler(
    private val scope: CoroutineScope,
    private val debounceMs: Long = PACKAGE_REFRESH_DEBOUNCE_MS,
    private val cooldownMs: Long = PACKAGE_REFRESH_COOLDOWN_MS,
    private val clock: () -> Long = SystemClock::elapsedRealtime,
    private val onRefresh: () -> Unit,
) {
    private val lock = Any()
    private var pendingJob: Job? = null
    private var lastRefreshAtMs: Long? = null
    private var generation: Long = 0L
    private var stopped: Boolean = false

    fun schedule() {
        synchronized(lock) {
            if (stopped) return
            pendingJob?.cancel()
            val myGeneration = ++generation
            val now = clock()
            val cooldownRemaining = lastRefreshAtMs?.let { last ->
                (last + cooldownMs - now).coerceAtLeast(0L)
            } ?: 0L
            val delayMs = maxOf(debounceMs, cooldownRemaining)
            pendingJob = scope.launch {
                if (delayMs > 0L) {
                    delay(delayMs)
                }
                val shouldRun = synchronized(lock) {
                    if (stopped || generation != myGeneration) {
                        false
                    } else {
                        pendingJob = null
                        lastRefreshAtMs = clock()
                        true
                    }
                }
                if (shouldRun) {
                    onRefresh()
                }
            }
        }
    }

    fun cancel() {
        synchronized(lock) {
            stopped = true
            generation++
            pendingJob?.cancel()
            pendingJob = null
        }
    }
}

internal class PackageWatchModule(
    private val vpnService: VpnService,
    private val scope: CoroutineScope,
) : ServiceModule {
    private val scheduler = PackageRefreshScheduler(
        scope = scope,
        debounceMs = PACKAGE_REFRESH_DEBOUNCE_MS,
        cooldownMs = PACKAGE_REFRESH_COOLDOWN_MS,
        onRefresh = {
            runCatching {
                BroadcastAction.VPN_REFRESH_REQUESTED.sendBroadcast()
            }.onFailure { error ->
                GlobalState.log("PackageWatchModule: failed to request VPN refresh: $error")
            }
        },
    )

    override fun start() {
        scope.launch {
            vpnService.receiveBroadcastFlow(exported = false) {
                addAction(Intent.ACTION_PACKAGE_ADDED)
                addAction(Intent.ACTION_PACKAGE_FULLY_REMOVED)
                addDataScheme("package")
            }.collect(::handleIntent)
        }
    }

    override fun stop() {
        scheduler.cancel()
    }

    private fun handleIntent(intent: Intent) {
        val event = PackageBroadcastEvent(
            action = intent.action,
            packageName = intent.data?.schemeSpecificPart,
            uid = intent.getIntExtra(Intent.EXTRA_UID, -1),
            isReplacing = intent.getBooleanExtra(Intent.EXTRA_REPLACING, false),
        )
        val match = processPackageBroadcast(
            event = event,
            options = ServiceConfig.vpnOptions,
            selfPackageName = vpnService.packageName,
            evictCachedUid = vpnService::evictCachedUid,
            recordDynamicRussianPackage = vpnService::recordDynamicRussianPackage,
            forgetDynamicRussianPackage = vpnService::forgetDynamicRussianPackage,
            isDynamicRussianPackage = { pkg ->
                RussianPackageMatcher.isInstalledPackageRussian(
                    packageManager = vpnService.packageManager,
                    packageName = pkg,
                    appPackageName = vpnService.packageName,
                )
            },
            scheduleRefresh = scheduler::schedule,
        )
        if (match != PackageRefreshMatch.NONE) {
            GlobalState.log(
                "PackageWatchModule: scheduling VPN refresh for newly installed package " +
                    "${event.packageName} ($match)",
            )
        }
    }
}
