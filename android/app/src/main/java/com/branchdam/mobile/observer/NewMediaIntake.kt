package com.branchdam.mobile.observer

/**
 * Records what one MediaStore scan pass found, in the only safe order:
 * the intent for each eligible item (an upload-queue row, or a pending_import
 * row awaiting the user's answer) is persisted before advancing the cursor.
 * Ineligible items need no persisted intent.
 *
 * The cursor used to be saved before anything was recorded, with the
 * pending items held in memory, so a process death between the scan and
 * the user's "Import now" lost those photos for good: the next scan
 * started after them.
 *
 * Pure logic with the side effects injected, so the ordering is
 * unit-testable without a ContentResolver or the native engine.
 */
internal object NewMediaIntake {

    /** What persisting one scanned item achieved. */
    enum class Outcome {
        /** Queued for upload (auto-import). */
        ENQUEUED,

        /** Recorded in pending_import, awaiting the user's decision. */
        STAGED,

        /** Nothing to record: the user already skipped it. */
        ALREADY_DECIDED,

        /** Nothing was recorded; the item must be offered again. */
        FAILED,

        /** Staging storage budget reached; stop this pass without advancing past the item. */
        BUDGET_EXHAUSTED,
    }

    data class Result(
        val enqueued: List<MediaItem>,
        val staged: List<MediaItem>,
        /** The cursor after this pass (saved when it moved). */
        val cursor: Long,
        /** True if more unknown items remain beyond the pass limit or budget. */
        val hasMore: Boolean = false,
        /** True if the pass stopped because staging storage budget was reached. */
        val stoppedForBudget: Boolean = false,
    )

    internal const val DEFAULT_MAX_UNKNOWN_PER_PASS = 200

    /**
     * Persists each of [scanned] via [persist], oldest `DATE_ADDED` first,
     * then hands the new cursor (seconds, compared against `DATE_ADDED`) to
     * [saveCursor] when it moved. Items rejected by [isEligible] or already
     * known ([isKnown]) advance the cursor without writing an intent or
     * counting toward [maxUnknownItems]. Eligible items without a path are ignored.
     *
     * On the first FAILED or BUDGET_EXHAUSTED item the pass stops, and the
     * cursor stays below that item's `DATE_ADDED` so the next scan offers it
     * (and any later item) again. Re-persisting an item is harmless: staging
     * is an upsert and the core dedups enqueues by content hash.
     */
    fun commit(
        startCursor: Long,
        scanned: List<MediaItem>,
        persist: (MediaItem) -> Outcome,
        saveCursor: (Long) -> Unit,
        isEligible: (MediaItem) -> Boolean = { true },
        isKnown: (MediaItem) -> Boolean = { false },
        maxUnknownItems: Int = DEFAULT_MAX_UNKNOWN_PER_PASS,
    ): Result = commit(
        startCursor = startCursor,
        orderedScanned = scanned.sortedWith(compareBy<MediaItem>({ it.dateAddedUnix }, { it.id })).asSequence(),
        persist = persist,
        saveCursor = saveCursor,
        isEligible = isEligible,
        isKnown = isKnown,
        maxUnknownItems = maxUnknownItems,
    )

    /**
     * Streaming variant of [commit] for keyset-paginated MediaStore queries.
     * [orderedScanned] must already be ordered by `(dateAddedUnix ASC, id ASC)`.
     */
    fun commit(
        startCursor: Long,
        orderedScanned: Sequence<MediaItem>,
        persist: (MediaItem) -> Outcome,
        saveCursor: (Long) -> Unit,
        isEligible: (MediaItem) -> Boolean = { true },
        isKnown: (MediaItem) -> Boolean = { false },
        maxUnknownItems: Int = DEFAULT_MAX_UNKNOWN_PER_PASS,
    ): Result {
        val enqueued = mutableListOf<MediaItem>()
        val staged = mutableListOf<MediaItem>()
        var cursor = startCursor
        var unknownHandled = 0
        var hasMore = false
        var stoppedForBudget = false
        for (item in orderedScanned) {
            if (!isEligible(item)) {
                cursor = maxOf(cursor, item.dateAddedUnix)
                continue
            }
            if (item.filePath.isEmpty()) continue
            if (isKnown(item)) {
                cursor = maxOf(cursor, item.dateAddedUnix)
                continue
            }
            if (unknownHandled >= maxUnknownItems) {
                hasMore = true
                break
            }
            when (persist(item)) {
                Outcome.ENQUEUED -> {
                    enqueued += item
                    unknownHandled++
                    cursor = maxOf(cursor, item.dateAddedUnix)
                }
                Outcome.STAGED -> {
                    staged += item
                    unknownHandled++
                    cursor = maxOf(cursor, item.dateAddedUnix)
                }
                Outcome.ALREADY_DECIDED -> {
                    unknownHandled++
                    cursor = maxOf(cursor, item.dateAddedUnix)
                }
                Outcome.FAILED -> {
                    cursor = minOf(cursor, item.dateAddedUnix - 1).coerceAtLeast(startCursor)
                    break
                }
                Outcome.BUDGET_EXHAUSTED -> {
                    cursor = minOf(cursor, item.dateAddedUnix - 1).coerceAtLeast(startCursor)
                    stoppedForBudget = true
                    hasMore = true
                    break
                }
            }
        }
        if (cursor != startCursor) {
            saveCursor(cursor)
        }
        return Result(
            enqueued = enqueued,
            staged = staged,
            cursor = cursor,
            hasMore = hasMore,
            stoppedForBudget = stoppedForBudget,
        )
    }
}
