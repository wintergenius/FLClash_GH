package com.follow.clash.service.models

import com.follow.clash.common.AccessControlMode
import com.follow.clash.common.RussianPackageMatcher
import com.follow.clash.service.VpnService
import com.follow.clash.service.resolveFamilyRoutes
import com.google.gson.Gson
import com.google.gson.JsonParser
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

private fun optionsWithRoutes(routeAddress: List<String>) = VpnOptions(
    enable = true,
    port = 7890,
    ipv6 = true,
    dnsHijacking = false,
    accessControlProps = AccessControlProps(
        enable = false,
        mode = AccessControlMode.ACCEPT_SELECTED,
        acceptList = emptyList(),
        rejectList = emptyList(),
    ),
    allowBypass = false,
    systemProxy = true,
    bypassDomain = emptyList(),
    stack = "gvisor",
    routeAddress = routeAddress,
)

class ToCIDRTest {
    @Test
    fun `parses an IPv4 network`() {
        val cidr = "192.168.1.0/24".toCIDR()

        assertTrue(cidr.address is Inet4Address)
        assertEquals("192.168.1.0", cidr.address.hostAddress)
        assertEquals(24, cidr.prefixLength)
    }

    @Test
    fun `parses an IPv6 network`() {
        val cidr = "fd00::/8".toCIDR()

        assertTrue(cidr.address is Inet6Address)
        assertEquals(8, cidr.prefixLength)
    }

    @Test
    fun `accepts the boundary prefix lengths`() {
        assertEquals(0, "0.0.0.0/0".toCIDR().prefixLength)
        assertEquals(32, "10.0.0.1/32".toCIDR().prefixLength)
        assertEquals(0, "::/0".toCIDR().prefixLength)
        assertEquals(128, "fd00::1/128".toCIDR().prefixLength)
    }

    @Test
    fun `rejects an address without a prefix`() {
        val error = assertThrows(IllegalArgumentException::class.java) {
            "192.168.1.0".toCIDR()
        }
        assertTrue(error.message!!.contains("Invalid CIDR format"))
    }

    @Test
    fun `rejects an address with too many segments`() {
        assertThrows(IllegalArgumentException::class.java) {
            "192.168.1.0/24/8".toCIDR()
        }
    }

    @Test
    fun `rejects a non-numeric prefix`() {
        val error = assertThrows(IllegalArgumentException::class.java) {
            "192.168.1.0/abc".toCIDR()
        }
        assertTrue(error.message!!.contains("Invalid prefix length"))
    }

    @Test
    fun `rejects an IPv4 prefix above 32`() {
        assertThrows(IllegalArgumentException::class.java) {
            "192.168.1.0/33".toCIDR()
        }
    }

    @Test
    fun `rejects an IPv6 prefix above 128`() {
        assertThrows(IllegalArgumentException::class.java) {
            "fd00::/129".toCIDR()
        }
    }

    @Test
    fun `rejects a negative prefix`() {
        assertThrows(IllegalArgumentException::class.java) {
            "192.168.1.0/-1".toCIDR()
        }
    }
}

class RouteAddressTest {
    @Test
    fun `splits a mixed route list by address family`() {
        val options = optionsWithRoutes(
            listOf("192.168.1.0/24", "fd00::/8", "10.0.0.0/8", "2000::/3"),
        )

        val ipv4 = options.getIpv4RouteAddress()
        val ipv6 = options.getIpv6RouteAddress()

        assertEquals(2, ipv4.size)
        assertEquals(2, ipv6.size)
        assertTrue(ipv4.all { it.address is Inet4Address })
        assertTrue(ipv6.all { it.address is Inet6Address })
    }

    @Test
    fun `returns empty lists for an empty route list`() {
        val options = optionsWithRoutes(emptyList())

        assertTrue(options.getIpv4RouteAddress().isEmpty())
        assertTrue(options.getIpv6RouteAddress().isEmpty())
    }

    @Test
    fun `preserves the configured order within a family`() {
        val options = optionsWithRoutes(
            listOf("10.0.0.0/8", "fd00::/8", "192.168.0.0/16"),
        )

        assertEquals(
            listOf(8, 16),
            options.getIpv4RouteAddress().map { it.prefixLength },
        )
    }

    @Test
    fun `propagates a malformed entry instead of silently dropping it`() {
        val options = optionsWithRoutes(listOf("192.168.1.0/24", "not-a-cidr"))

        assertThrows(IllegalArgumentException::class.java) {
            options.getIpv4RouteAddress()
        }
    }
}

class TunOptionsTest {
    @Test
    fun `an unset mtu falls back to the core default`() {
        assertEquals(1280, optionsWithRoutes(emptyList()).tunMtu)
        assertEquals(1400, optionsWithRoutes(emptyList()).copy(mtu = 1400).tunMtu)
        assertEquals(1280, optionsWithRoutes(emptyList()).copy(mtu = 900).tunMtu)
    }

    @Test
    fun `hands the core the mtu the builder was given`() {
        val options = optionsWithRoutes(emptyList()).copy(congestionController = "bbr")

        val json = JsonParser.parseString(options.tunOptions).asJsonObject

        assertEquals(1280, json["mtu"].asInt)
        assertEquals("bbr", json["congestion-controller"].asString)
    }

    @Test
    fun `a state saved before the options existed still encodes`() {
        val options = optionsWithRoutes(emptyList()).copy(congestionController = null)

        val json = JsonParser.parseString(options.tunOptions).asJsonObject

        assertEquals("", json["congestion-controller"].asString)
    }
}

class AccessControlPropsGsonTest {
    @Test
    fun `deserializes legacy AccessControlProps json without NPE`() {
        val legacyJson = """{"enable":true,"mode":"REJECT_SELECTED","acceptList":[],"rejectList":["ru.sberbankmobile"]}"""
        val parsed = Gson().fromJson(legacyJson, AccessControlProps::class.java)

        assertTrue(parsed.enable)
        assertFalse(parsed.autoRejectRussian)
        val effective = RussianPackageMatcher.resolveEffectiveRejectSet(
            explicitRejectList = parsed.rejectList,
            autoDetectedRussian = listOf("ru.regional.bank"),
            autoRejectExcludedList = parsed.autoRejectExcludedList,
            autoRejectRussian = parsed.autoRejectRussian,
            appPackageName = "com.follow.clash",
        )
        assertEquals(setOf("ru.sberbankmobile"), effective)
    }
}

class VpnServiceAddressConstantsTest {
    private fun assertZeroHostBits(cidr: CIDR) {
        val bytes = cidr.address.address
        val fullBytes = cidr.prefixLength / 8
        val remainingBits = cidr.prefixLength % 8
        if (fullBytes < bytes.size && remainingBits > 0) {
            val hostMask = (1 shl (8 - remainingBits)) - 1
            assertEquals(0, bytes[fullBytes].toInt() and hostMask)
        }
        val startZeroByte = if (remainingBits > 0) fullBytes + 1 else fullBytes
        for (i in startZeroByte until bytes.size) {
            assertEquals(0, bytes[i].toInt() and 0xFF)
        }
    }

    private fun isInSubnet(addressText: String, subnet: CIDR): Boolean {
        val addrBytes = InetAddress.getByName(addressText).address
        val netBytes = subnet.address.address
        if (addrBytes.size != netBytes.size) return false
        val fullBytes = subnet.prefixLength / 8
        val remainingBits = subnet.prefixLength % 8
        for (i in 0 until fullBytes) {
            if (addrBytes[i] != netBytes[i]) return false
        }
        if (remainingBits > 0) {
            val mask = (0xFF shl (8 - remainingBits)) and 0xFF
            if ((addrBytes[fullBytes].toInt() and mask) != (netBytes[fullBytes].toInt() and mask)) {
                return false
            }
        }
        return true
    }

    @Test
    fun `uses neutral RFC 4193 ULA IPv6 address, subnet route, and next-hop DNS instead of Clash vanity prefix`() {
        assertEquals("198.18.0.1/30", VpnService.IPV4_ADDRESS)
        assertEquals("198.18.0.0/30", VpnService.IPV4_ROUTE)
        assertEquals("198.18.0.2", VpnService.DNS)
        assertEquals("fd7a:3c91:e4b2::1/126", VpnService.IPV6_ADDRESS)
        assertEquals("fd7a:3c91:e4b2::/126", VpnService.IPV6_ROUTE)
        assertEquals("fd7a:3c91:e4b2::2", VpnService.DNS6)
        assertFalse(VpnService.IPV6_ADDRESS.contains("fdfe:dcba:9876"))
        assertFalse(VpnService.IPV6_ROUTE.contains("fdfe:dcba:9876"))
        assertFalse(VpnService.DNS6.contains("fdfe:dcba:9876"))

        val ipv4Route = VpnService.IPV4_ROUTE.toCIDR()
        assertTrue(ipv4Route.address is Inet4Address)
        assertEquals(30, ipv4Route.prefixLength)
        assertZeroHostBits(ipv4Route)
        assertTrue(isInSubnet("198.18.0.1", ipv4Route))
        assertTrue(isInSubnet(VpnService.DNS, ipv4Route))

        val ipv6Route = VpnService.IPV6_ROUTE.toCIDR()
        assertTrue(ipv6Route.address is Inet6Address)
        assertEquals(126, ipv6Route.prefixLength)
        assertZeroHostBits(ipv6Route)
        assertTrue(isInSubnet("fd7a:3c91:e4b2::1", ipv6Route))
        assertTrue(isInSubnet(VpnService.DNS6, ipv6Route))
    }

    @Test
    fun `resolveFamilyRoutes keeps IPv6 DNS6 subnet routable when bypassPrivateRoute excludes fc00 colon colon slash 7`() {
        val nonPrivateIpv6 = listOf(
            "::/1",
            "8000::/2",
            "c000::/3",
            "e000::/4",
            "f000::/5",
            "f800::/6",
            "fe00::/7",
        ).map(String::toCIDR)
        val requiredIpv6 = VpnService.IPV6_ROUTE.toCIDR()

        val resolved = resolveFamilyRoutes(
            configuredRoutes = nonPrivateIpv6,
            routeAll = false,
            fallbackRoute = "::/0".toCIDR(),
            requiredSubnetRoute = requiredIpv6,
        )

        assertEquals(nonPrivateIpv6.size + 1, resolved.size)
        assertTrue(resolved.contains(requiredIpv6))
    }

    @Test
    fun `resolveFamilyRoutes includes IPv4 TUN DNS subnet and avoids duplicates`() {
        val requiredIpv4 = VpnService.IPV4_ROUTE.toCIDR()
        val customWithoutTun = listOf("1.0.0.0/8".toCIDR(), "8.8.8.0/24".toCIDR())

        val added = resolveFamilyRoutes(
            configuredRoutes = customWithoutTun,
            routeAll = false,
            fallbackRoute = "0.0.0.0/0".toCIDR(),
            requiredSubnetRoute = requiredIpv4,
        )
        assertEquals(listOf("1.0.0.0/8".toCIDR(), "8.8.8.0/24".toCIDR(), requiredIpv4), added)

        val requiredIpv6 = VpnService.IPV6_ROUTE.toCIDR()
        val withEquivalentIpv6 = listOf(
            "2000::/3".toCIDR(),
            "fd7a:3c91:e4b2:0:0:0:0:0/126".toCIDR(),
        )
        val deduped = resolveFamilyRoutes(
            configuredRoutes = withEquivalentIpv6,
            routeAll = false,
            fallbackRoute = "::/0".toCIDR(),
            requiredSubnetRoute = requiredIpv6,
        )
        assertEquals(2, deduped.size)
        assertEquals(1, deduped.count { it == requiredIpv6 })

        val routeAllResult = resolveFamilyRoutes(
            configuredRoutes = emptyList(),
            routeAll = true,
            fallbackRoute = "::/0".toCIDR(),
            requiredSubnetRoute = requiredIpv6,
        )
        assertEquals(listOf("::/0".toCIDR(), requiredIpv6), routeAllResult)
    }
}
