package com.branchdam.mobile

import java.util.concurrent.CancellationException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** The Server Gallery listing runner must call the core's cancel when a newer listing supersedes it. */
class EngineHolderServerListingCancelTest {
    @Before
    fun setUp() {
        EngineHolder.resetStateForTest()
        EngineHolder.setStateForTest(nativeAvailable = true, initialized = true)
    }

    @After
    fun tearDown() = EngineHolder.resetStateForTest()

    @Test
    fun supersedingListingInvokesTheCancelBindingOnce() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val calls = AtomicInteger()
        val cancels = AtomicInteger()
        EngineHolder.cancelListServerAssetsBinding = {
            cancels.incrementAndGet()
            release.countDown()
        }
        EngineHolder.listServerAssetsBinding = {
            if (calls.incrementAndGet() == 1) {
                started.countDown()
                while (true) {
                    try { release.await(); break } catch (_: InterruptedException) { }
                }
            }
            ""
        }
        val firstError = AtomicReference<Throwable?>()
        val t = Thread {
            try { EngineHolder.getServerAssets() } catch (e: Throwable) { firstError.set(e) }
        }.also { it.start() }
        assertTrue(started.await(5, TimeUnit.SECONDS))

        EngineHolder.getServerAssets()

        t.join(5000)
        assertEquals(1, cancels.get())
        assertTrue(firstError.get() is CancellationException)
    }
}
