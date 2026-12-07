package com.follow.clash.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class TunLifecycleGateTest {

    @Test
    fun `allows start, refresh, and single stop in normal lifecycle`() {
        val gate = TunLifecycleGate()
        val startedFds = mutableListOf<Int>()
        var stops = 0

        val startGen = gate.beginStart()
        gate.commitHandOff(
            expectedGeneration = startGen,
            requireActiveTun = false,
            detachFd = { 41 },
            startCoreTun = { fd ->
                startedFds += fd
                true
            },
            stopCoreTun = { stops++ },
        )

        val refreshGen = gate.beginRefresh()
        gate.commitHandOff(
            expectedGeneration = refreshGen,
            requireActiveTun = true,
            detachFd = { 42 },
            startCoreTun = { fd ->
                startedFds += fd
                true
            },
            stopCoreTun = { stops++ },
        )

        gate.invalidate(markDestroyed = false)
        gate.stop { stops++ }
        gate.stop { stops++ }

        assertEquals(listOf(41, 42), startedFds)
        assertEquals(1, stops)
    }

    @Test
    fun `rejects refresh when tunnel is not running`() {
        val gate = TunLifecycleGate()

        assertThrows(IllegalStateException::class.java) {
            gate.beginRefresh()
        }
    }

    @Test
    fun `aborts in-flight refresh without detaching fd when onRevoke races during establish`() {
        val gate = TunLifecycleGate()
        var stops = 0
        val startGen = gate.beginStart()
        gate.commitHandOff(
            expectedGeneration = startGen,
            requireActiveTun = false,
            detachFd = { 10 },
            startCoreTun = { true },
            stopCoreTun = { stops++ },
        )

        val refreshGen = gate.beginRefresh()

        // Concurrent onRevoke() -> cleanup() runs while refresh is in establish().
        gate.invalidate(markDestroyed = false)
        gate.stop { stops++ }
        assertEquals(1, stops)

        var detachCalls = 0
        var coreStartCalls = 0
        assertThrows(IllegalStateException::class.java) {
            gate.commitHandOff(
                expectedGeneration = refreshGen,
                requireActiveTun = true,
                detachFd = {
                    detachCalls++
                    11
                },
                startCoreTun = {
                    coreStartCalls++
                    true
                },
                stopCoreTun = { stops++ },
            )
        }

        assertEquals(0, detachCalls)
        assertEquals(0, coreStartCalls)
        assertEquals(1, stops)
    }

    @Test
    fun `invalidating lifecycle before modules stop already blocks racing refresh handoff`() {
        val gate = TunLifecycleGate()
        val startGen = gate.beginStart()
        gate.commitHandOff(
            expectedGeneration = startGen,
            requireActiveTun = false,
            detachFd = { 20 },
            startCoreTun = { true },
            stopCoreTun = {},
        )

        val refreshGen = gate.beginRefresh()
        // cleanup() invalidates generation BEFORE modules.stop() / stopTun().
        gate.invalidate(markDestroyed = false)

        var detachCalls = 0
        var coreStartCalls = 0
        assertThrows(IllegalStateException::class.java) {
            gate.commitHandOff(
                expectedGeneration = refreshGen,
                requireActiveTun = true,
                detachFd = {
                    detachCalls++
                    21
                },
                startCoreTun = {
                    coreStartCalls++
                    true
                },
                stopCoreTun = {},
            )
        }

        assertEquals(0, detachCalls)
        assertEquals(0, coreStartCalls)
    }

    @Test
    fun `onDestroy aborts in-flight start without detaching fd and blocks future starts`() {
        val gate = TunLifecycleGate()
        val startGen = gate.beginStart()

        // Concurrent onDestroy() runs while start() is in establish().
        gate.invalidate(markDestroyed = true)
        gate.stop {}

        var detachCalls = 0
        var coreStartCalls = 0
        assertThrows(IllegalStateException::class.java) {
            gate.commitHandOff(
                expectedGeneration = startGen,
                requireActiveTun = false,
                detachFd = {
                    detachCalls++
                    30
                },
                startCoreTun = {
                    coreStartCalls++
                    true
                },
                stopCoreTun = {},
            )
        }
        assertEquals(0, detachCalls)
        assertEquals(0, coreStartCalls)

        assertThrows(IllegalStateException::class.java) {
            gate.beginStart()
        }
    }

    @Test
    fun `failed Core startTun during refresh tears tunnel down and prevents subsequent refresh`() {
        val gate = TunLifecycleGate()
        var stops = 0
        val startGen = gate.beginStart()
        gate.commitHandOff(
            expectedGeneration = startGen,
            requireActiveTun = false,
            detachFd = { 50 },
            startCoreTun = { true },
            stopCoreTun = { stops++ },
        )

        val refreshGen = gate.beginRefresh()
        assertThrows(IllegalStateException::class.java) {
            gate.commitHandOff(
                expectedGeneration = refreshGen,
                requireActiveTun = true,
                detachFd = { 51 },
                startCoreTun = { false },
                stopCoreTun = { stops++ },
            )
        }

        assertEquals(1, stops)
        assertThrows(IllegalStateException::class.java) {
            gate.beginRefresh()
        }
    }

    @Test
    fun `non-destroyed stop allows a clean subsequent start`() {
        val gate = TunLifecycleGate()
        var stops = 0

        val gen1 = gate.beginStart()
        gate.commitHandOff(gen1, false, { 60 }, { true }, { stops++ })
        gate.invalidate(markDestroyed = false)
        gate.stop { stops++ }

        val gen2 = gate.beginStart()
        gate.commitHandOff(gen2, false, { 61 }, { true }, { stops++ })
        assertEquals(gen2, gate.beginRefresh())
        assertEquals(1, stops)
    }

    @Test
    fun `rolls back tunRunning and preserves original Throwable when startCoreTun throws JVM Error`() {
        val gate = TunLifecycleGate()
        var stops = 0
        val startGen = gate.beginStart()

        val thrown = assertThrows(UnsatisfiedLinkError::class.java) {
            gate.commitHandOff(
                expectedGeneration = startGen,
                requireActiveTun = false,
                detachFd = { 70 },
                startCoreTun = { throw UnsatisfiedLinkError("libclash.so missing") },
                stopCoreTun = {
                    stops++
                    throw UnsatisfiedLinkError("secondary stopTun error")
                },
            )
        }

        assertEquals("libclash.so missing", thrown.message)
        assertEquals(1, stops)
        assertThrows(IllegalStateException::class.java) {
            gate.beginRefresh()
        }
    }
}
