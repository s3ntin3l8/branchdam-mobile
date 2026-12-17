package com.branchdam.mobile

import java.util.concurrent.Callable
import java.util.concurrent.ExecutionException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Future
import java.util.concurrent.atomic.AtomicReference

/**
 * Runs blocking calls on [executor] so that only the newest one matters: a new
 * [run] cancels the previous call's future. A previous call still queued never
 * starts, and its caller is released with a `CancellationException` instead of
 * staying parked in `Future.get()`. A previous call already inside a native
 * binding keeps its executor thread until the binding returns (the gomobile
 * surface has no cancel for it; the core bounds it with a timeout), so give
 * this runner its own single-thread executor and it can never hold more than
 * one thread, or starve the shared query pool.
 */
internal class LatestOnlyRunner(private val executor: ExecutorService) {
    private val latest = AtomicReference<Future<*>?>(null)

    fun <T> run(block: () -> T): T {
        val future = executor.submit(Callable { block() })
        latest.getAndSet(future)?.cancel(true)
        try {
            return future.get()
        } catch (e: ExecutionException) {
            throw e.cause ?: e
        } catch (e: InterruptedException) {
            // The caller was interrupted: don't leave its call queued.
            future.cancel(true)
            throw e
        } finally {
            latest.compareAndSet(future, null)
        }
    }
}
