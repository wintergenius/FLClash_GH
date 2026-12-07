package com.follow.clash.common

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RussianPackageMatcherTest {

    private val selfPkg = "com.follow.clash"

    @Test
    fun `matches ru and su package roots on a strict dot boundary`() {
        assertTrue(RussianPackageMatcher.isRussianCandidate("ru.sberbankmobile", selfPkg))
        assertTrue(RussianPackageMatcher.isRussianCandidate("ru.chelindbank.mobile", selfPkg))
        assertTrue(RussianPackageMatcher.isRussianCandidate("su.some.regional.service", selfPkg))

        assertFalse(RussianPackageMatcher.isRussianCandidate("run.docker.app", selfPkg))
        assertFalse(RussianPackageMatcher.isRussianCandidate("super.app.global", selfPkg))
    }

    @Test
    fun `matches curated non-ru Russian apps`() {
        val curated = listOf(
            "com.idamob.tinkoff.android",
            "com.vkontakte.android",
            "com.avito.android",
            "com.wildberries.ru",
            "psb.market.app",
            "logo.com.mbanking",
            "cb.ibank",
            "com.gnivts.selfemployed",
            "com.yandex.bank",
            "goldapple.ru.goldapple.customers",
            "youdrive.today",
            "gpm.tnt_premier",
        )
        for (pkg in curated) {
            assertTrue(pkg, RussianPackageMatcher.isRussianCandidate(pkg, selfPkg))
        }
    }

    @Test
    fun `matches renamed apps installed from RuStore when they use the internet`() {
        assertTrue(
            RussianPackageMatcher.isRussianCandidate(
                packageName = "com.renamed.secretbank.client",
                appPackageName = selfPkg,
                hasInternetPermission = true,
                installerPackageNames = setOf("ru.vk.store"),
            ),
        )
        assertFalse(
            RussianPackageMatcher.isRussianCandidate(
                packageName = "com.offline.flashlight",
                appPackageName = selfPkg,
                hasInternetPermission = false,
                installerPackageNames = setOf("ru.vk.store"),
            ),
        )
    }

    @Test
    fun `never auto-excludes browsers or global VPN-dependent apps even from RuStore`() {
        val protectedBrowsersAndGlobal = listOf(
            "com.yandex.browser",
            "com.yandex.browser.beta",
            "com.yandex.browser.lite",
            "ru.mail.browser",
            "com.android.chrome",
            "org.mozilla.firefox",
            "com.brave.browser",
            "com.opera.browser",
            "com.vivaldi.browser",
            "org.telegram.messenger",
            "com.google.android.youtube",
            "com.instagram.android",
            "com.discord",
            "com.openai.chatgpt",
        )
        for (pkg in protectedBrowsersAndGlobal) {
            assertFalse(
                pkg,
                RussianPackageMatcher.isRussianCandidate(
                    packageName = pkg,
                    appPackageName = selfPkg,
                    hasInternetPermission = true,
                    installerPackageNames = setOf("ru.vk.store"),
                ),
            )
        }
    }

    @Test
    fun `never excludes the VPN app itself or android framework`() {
        assertFalse(RussianPackageMatcher.isRussianCandidate(selfPkg, selfPkg))
        assertFalse(RussianPackageMatcher.isRussianCandidate("ru.custom.vpnclient", "ru.custom.vpnclient"))
        assertFalse(RussianPackageMatcher.isRussianCandidate("android", selfPkg))
    }

    @Test
    fun `resolveEffectiveRejectSet respects user manual opt-outs and removes self`() {
        val result = RussianPackageMatcher.resolveEffectiveRejectSet(
            explicitRejectList = listOf("ru.sberbankmobile", selfPkg),
            autoDetectedRussian = listOf("ru.regional.bank", "ru.opted.out.game"),
            autoRejectExcludedList = listOf("ru.opted.out.game"),
            autoRejectRussian = true,
            appPackageName = selfPkg,
        )

        assertEquals(
            setOf("ru.sberbankmobile", "ru.regional.bank"),
            result,
        )
    }

    @Test
    fun `matches renamed apps installed from NashStore and RuMarket when they use the internet`() {
        val domesticStores = listOf(
            "ru.vk.store",
            "ru.rustore.sdk",
            "com.nashstore",
            "com.nashstore.app",
            "ru.play.market.app",
            "ru.rumarket",
        )
        for (store in domesticStores) {
            assertTrue(
                "store=$store should match internet-enabled renamed app",
                RussianPackageMatcher.isRussianCandidate(
                    packageName = "com.renamed.bank.client",
                    appPackageName = selfPkg,
                    hasInternetPermission = true,
                    installerPackageNames = setOf(store),
                ),
            )
            assertFalse(
                "store=$store must not match offline app",
                RussianPackageMatcher.isRussianCandidate(
                    packageName = "com.offline.utility",
                    appPackageName = selfPkg,
                    hasInternetPermission = false,
                    installerPackageNames = setOf(store),
                ),
            )
            assertFalse(
                "store=$store must never match skipped browser",
                RussianPackageMatcher.isRussianCandidate(
                    packageName = "com.android.chrome",
                    appPackageName = selfPkg,
                    hasInternetPermission = true,
                    installerPackageNames = setOf(store),
                ),
            )
            assertFalse(
                "store=$store must never match skipped global app",
                RussianPackageMatcher.isRussianCandidate(
                    packageName = "org.telegram.messenger",
                    appPackageName = selfPkg,
                    hasInternetPermission = true,
                    installerPackageNames = setOf(store),
                ),
            )
        }
    }

    @Test
    fun `does not treat global OEM app stores or system package installer as Russian stores`() {
        val globalInstallers = listOf(
            "com.android.vending",
            "com.huawei.appmarket",
            "com.sec.android.app.samsungapps",
            "com.xiaomi.mipicks",
            "com.android.packageinstaller",
            "com.google.android.packageinstaller",
        )
        for (installer in globalInstallers) {
            assertFalse(
                installer,
                RussianPackageMatcher.RUSTORE_INSTALLERS.contains(installer),
            )
        }
    }

    @Test
    fun `falls back to individual curated probing when MIUI returns only the app itself`() {
        val source = FakePackageQuerySource(
            bulkPackages = listOf(
                RussianPackageMatcher.PackageDescriptor(selfPkg, hasInternetPermission = true),
            ),
            installedPackages = mapOf(
                selfPkg to true,
                "com.idamob.tinkoff.android" to true,
                "com.vkontakte.android" to true,
                "com.wildberries.ru" to true,
                "com.example.global" to true,
            ),
        )

        val result = RussianPackageMatcher.findInstalledRussianPackages(source, selfPkg)

        assertEquals(
            setOf(
                "com.idamob.tinkoff.android",
                "com.vkontakte.android",
                "com.wildberries.ru",
            ),
            result,
        )
        assertTrue(source.logs.any { it.contains("returned 1 item(s)") })
        assertTrue(source.probedPackages.contains("com.idamob.tinkoff.android"))
    }

    @Test
    fun `falls back to individual curated probing when bulk package list is empty`() {
        val source = FakePackageQuerySource(
            bulkPackages = emptyList(),
            installedPackages = mapOf(
                "com.avito.android" to true,
                "psb.market.app" to true,
            ),
        )

        val result = RussianPackageMatcher.findInstalledRussianPackages(source, selfPkg)

        assertEquals(setOf("com.avito.android", "psb.market.app"), result)
        assertTrue(source.logs.any { it.contains("returned 0 item(s)") })
    }

    @Test
    fun `bulk enumeration matches curated, ru and su roots, and Russian stores while respecting skip list`() {
        val source = FakePackageQuerySource(
            bulkPackages = listOf(
                RussianPackageMatcher.PackageDescriptor(selfPkg, hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("android", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("com.idamob.tinkoff.android", hasInternetPermission = false),
                RussianPackageMatcher.PackageDescriptor("ru.sberbankmobile", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("ru.offline.dictionary", hasInternetPermission = false),
                RussianPackageMatcher.PackageDescriptor("su.local.service", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("com.renamed.nashbank", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("com.renamed.rumarketbank", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("com.yandex.browser", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("ru.mail.browser", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("org.telegram.messenger", hasInternetPermission = true),
                RussianPackageMatcher.PackageDescriptor("com.global.game", hasInternetPermission = true),
            ),
            installersByPackage = mapOf(
                "com.renamed.nashbank" to setOf("com.nashstore.app"),
                "com.renamed.rumarketbank" to setOf("ru.rumarket"),
                "org.telegram.messenger" to setOf("ru.vk.store"),
                "com.global.game" to setOf("com.android.vending"),
            ),
        )

        val result = RussianPackageMatcher.findInstalledRussianPackages(source, selfPkg)

        assertEquals(
            setOf(
                "com.idamob.tinkoff.android",
                "ru.sberbankmobile",
                "su.local.service",
                "com.renamed.nashbank",
                "com.renamed.rumarketbank",
            ),
            result,
        )
        assertTrue(source.logs.isEmpty())
    }

    @Test
    fun `isInstalledPackageRussian checks a single package in O(1) without bulk enumeration`() {
        val source = FakePackageQuerySource(
            installedPackages = mapOf(
                "com.idamob.tinkoff.android" to true,
                "ru.regional.bank" to true,
                "su.regional.portal" to true,
                "ru.offline.calc" to false,
                "com.renamed.nashstore" to true,
                "com.renamed.rumarket" to true,
                "com.renamed.offline" to false,
                "com.yandex.browser" to true,
                "ru.mail.browser" to true,
                "org.telegram.messenger" to true,
                "com.global.app" to true,
            ),
            installersByPackage = mapOf(
                "com.renamed.nashstore" to setOf("com.nashstore"),
                "com.renamed.rumarket" to setOf("ru.play.market.app"),
                "com.renamed.offline" to setOf("ru.vk.store"),
                "org.telegram.messenger" to setOf("ru.vk.store"),
                "com.global.app" to setOf("com.android.vending"),
            ),
        )

        assertTrue(RussianPackageMatcher.isInstalledPackageRussian(source, "com.idamob.tinkoff.android", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "com.avito.android", selfPkg))
        assertTrue(RussianPackageMatcher.isInstalledPackageRussian(source, "ru.regional.bank", selfPkg))
        assertTrue(RussianPackageMatcher.isInstalledPackageRussian(source, "su.regional.portal", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "ru.offline.calc", selfPkg))
        assertTrue(RussianPackageMatcher.isInstalledPackageRussian(source, "com.renamed.nashstore", selfPkg))
        assertTrue(RussianPackageMatcher.isInstalledPackageRussian(source, "com.renamed.rumarket", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "com.renamed.offline", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "com.yandex.browser", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "ru.mail.browser", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "org.telegram.messenger", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "com.global.app", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, selfPkg, selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "android", selfPkg))
        assertFalse(RussianPackageMatcher.isInstalledPackageRussian(source, "ru.not.installed", selfPkg))
        assertEquals(0, source.bulkListCalls)
    }

    private class FakePackageQuerySource(
        private val bulkPackages: List<RussianPackageMatcher.PackageDescriptor> = emptyList(),
        private val installedPackages: Map<String, Boolean> = emptyMap(),
        private val installersByPackage: Map<String, Set<String>> = emptyMap(),
    ) : RussianPackageMatcher.PackageQuerySource {
        var bulkListCalls = 0
        val probedPackages = mutableListOf<String>()
        val logs = mutableListOf<String>()

        override fun listInstalledPackages(): List<RussianPackageMatcher.PackageDescriptor> {
            bulkListCalls++
            return bulkPackages
        }

        override fun isPackageInstalled(packageName: String): Boolean {
            probedPackages += packageName
            return installedPackages.containsKey(packageName)
        }

        override fun getPackageWithPermissions(
            packageName: String,
        ): RussianPackageMatcher.PackageDescriptor? {
            val hasInternet = installedPackages[packageName] ?: return null
            return RussianPackageMatcher.PackageDescriptor(packageName, hasInternet)
        }

        override fun queryInstallerPackages(packageName: String): Set<String> =
            installersByPackage[packageName].orEmpty()

        override fun log(message: String) {
            logs += message
        }
    }
}
