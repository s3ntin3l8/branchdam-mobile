package com.branchdam.mobile

import java.util.concurrent.Callable
import java.util.concurrent.CancellationException
import java.util.concurrent.ExecutionException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Future
import java.util.concurrent.atomic.AtomicReference

/**
 * Runs blocking calls on [executor] so that only the newest one matters: a new
 * [run] cancels the previous call's future. A previous call still queued never
 * starts, and its caller is released with a `CancellationException` instead of
 * staying parked in `Future.get()`. Cancelling never interrupts: the native call may be mid-way through a
 * keystore write that an interrupt would fail. A previous call already inside a native
 * binding keeps its executor thread until the binding returns, so give
 * this runner its own single-thread executor and it can never hold more than
 * one thread, or starve the shared query pool.
 *
 * [cancelRunning] ends that in-flight native call early (the listing's
 * `BindingCancelListServerAssets`). It is invoked exactly once per superseded
 * call that had started and not yet finished, never for one that was still
 * queued or already done, so it cannot abort the newer call: the newer call
 * starts only after the older one has left its bookkeeping lock.
 */
internal class LatestOnlyRunner(
    private val executor: ExecutorService,
    private val cancelRunning: () -> Unit = {},
) {
    private class Entry {
        var future: Future<*>? = null
        var started = false
        var finished = false
        var superseded = false
    }

    private val latest = AtomicReference<Entry?>(null)

    private fun supersede(prev: Entry) {
        synchronized(prev) {
            prev.superseded = true
            if (prev.started && !prev.finished) {
                try {
                    cancelRunning()
                } catch (_: Throwable) {
                    // Best effort: the core's own timeout still bounds the call.
                }
            }
        }
        prev.future?.cancel(false)
    }

    fun <T> run(block: () -> T): T {
        val entry = Entry()
        // Submit and swap atomically: otherwise an older caller can cancel the newer call.
        val future = synchronized(this) {
            val f = executor.submit(Callable {
                synchronized(entry) {
                    if (entry.superseded) throw CancellationException()
                    entry.started = true
                }
                try {
                    block()
                } finally {
                    synchronized(entry) { entry.finished = true }
                }
            })
            entry.future = f
            latest.getAndSet(entry)?.let { supersede(it) }
            f
        }
        try {
            return future.get()
        } catch (e: ExecutionException) {
            throw e.cause ?: e
        } catch (e: InterruptedException) {
            // The caller was interrupted: don't leave its call queued.
            future.cancel(false)
            Thread.currentThread().interrupt()
            throw e
        } finally {
            latest.compareAndSet(entry, null)
        }
    }
}
