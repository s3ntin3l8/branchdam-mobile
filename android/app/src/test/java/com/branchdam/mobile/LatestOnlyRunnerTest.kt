package com.branchdam.mobile

import java.util.concurrent.Callable
import java.util.concurrent.CancellationException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** #426: the server listing must not hold threads of the shared query pool. */
class LatestOnlyRunnerTest {
    private val queued = AtomicInteger()
    private val listingExecutor: java.util.concurrent.ExecutorService =
        object : java.util.concurrent.AbstractExecutorService() {
            private val inner = Executors.newSingleThreadExecutor()
            override fun execute(command: Runnable) { queued.incrementAndGet(); inner.execute(command) }
            override fun shutdown() = inner.shutdown()
            override fun shutdownNow(): MutableList<Runnable> = inner.shutdownNow()
            override fun isShutdown() = inner.isShutdown
            override fun isTerminated() = inner.isTerminated
            override fun awaitTermination(t: Long, u: TimeUnit) = inner.awaitTermination(t, u)
        }
    private val queryPool = Executors.newFixedThreadPool(2)

    @After
    fun tearDown() {
        listingExecutor.shutdownNow()
        queryPool.shutdownNow()
    }

    /** A native call ignores Thread.interrupt: keep the thread busy regardless. */
    private fun awaitIgnoringInterrupts(latch: CountDownLatch) {
        while (true) {
            try { latch.await(); return } catch (_: InterruptedException) { }
        }
    }

    private fun background(block: () -> Unit): Thread = Thread { block() }.also { it.start() }

    @Test
    fun blockedListingDoesNotStopQueryPoolWork() {
        val runner = LatestOnlyRunner(listingExecutor)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val t = background {
            runner.run { started.countDown(); release.await() }
        }
        assertTrue(started.await(5, TimeUnit.SECONDS))

        // Stand-ins for isMediaOffloaded / enqueueMedia on queryExecutor.
        val a = queryPool.submit(Callable { "offloaded" })
        val b = queryPool.submit(Callable { "enqueued" })
        assertEquals("offloaded", a.get(2, TimeUnit.SECONDS))
        assertEquals("enqueued", b.get(2, TimeUnit.SECONDS))

        release.countDown()
        t.join(5000)
    }

    @Test
    fun refreshingTwiceNeverRunsASupersededQueuedListing() {
        val runner = LatestOnlyRunner(listingExecutor)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val ran = AtomicInteger()
        var firstError: Throwable? = null
        var secondError: Throwable? = null
        var secondResult: String? = null

        // First walk occupies the single listing thread (native call in flight).
        val t1 = background {
            try { runner.run { ran.incrementAndGet(); started.countDown(); awaitIgnoringInterrupts(release); "first" } }
            catch (t: Throwable) { firstError = t }
        }
        assertTrue(started.await(5, TimeUnit.SECONDS))

        // Second walk queues behind it, third supersedes the second.
        val secondQueued = CountDownLatch(1)
        val t2 = background {
            try { runner.run { ran.incrementAndGet(); "second" } } catch (t: Throwable) { secondError = t }
            secondQueued.countDown()
        }
        // Wait until the second walk is queued behind the first.
        val deadline = System.nanoTime() + 5_000_000_000L
        while (queued.get() < 2 && System.nanoTime() < deadline) Thread.sleep(5)
        val t3 = background { secondResult = runner.run { ran.incrementAndGet(); "third" } }
        assertTrue(secondQueued.await(5, TimeUnit.SECONDS))
        assertTrue("superseded caller is released as cancelled", secondError is CancellationException)

        release.countDown()
        t1.join(5000); t3.join(5000); t2.join(5000)
        assertEquals("third", secondResult)
        // first (in flight) + third; the superseded second never started.
        assertEquals(2, ran.get())
        assertTrue(firstError == null || firstError is CancellationException)
    }

    @Test
    fun serverFailureIsRethrownUnwrapped() {
        val runner = LatestOnlyRunner(listingExecutor)
        try {
            runner.run<String> { throw java.io.IOException("AUTH_FAILED: rejected") }
            fail("expected a throw")
        } catch (e: java.io.IOException) {
            assertEquals("AUTH_FAILED: rejected", e.message)
        }
    }

    @Test
    fun supersedingARunningCallInvokesCancelOnceAndDoesNotWaitForIt() {
        val cancelled = AtomicInteger()
        val firstGate = CountDownLatch(1)
        val runner = LatestOnlyRunner(listingExecutor) {
            cancelled.incrementAndGet()
            firstGate.countDown() // the fake binding returns once cancelled
        }
        val started = CountDownLatch(1)
        var firstError: Throwable? = null
        val t1 = background {
            try {
                runner.run { started.countDown(); awaitIgnoringInterrupts(firstGate); "first" }
            } catch (t: Throwable) { firstError = t }
        }
        assertTrue(started.await(5, TimeUnit.SECONDS))

        val result = runner.run { "second" }
        t1.join(5000)
        assertEquals("second", result)
        assertEquals(1, cancelled.get())
        assertTrue(firstError is CancellationException)
    }

    @Test
    fun cancelIsNotInvokedForQueuedOrFinishedCalls() {
        val cancelled = AtomicInteger()
        val runner = LatestOnlyRunner(listingExecutor) { cancelled.incrementAndGet() }
        assertEquals("a", runner.run { "a" })
        assertEquals("b", runner.run { "b" })
        assertEquals(0, cancelled.get())
    }
}
