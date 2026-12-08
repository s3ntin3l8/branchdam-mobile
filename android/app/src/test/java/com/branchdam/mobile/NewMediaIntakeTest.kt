package com.branchdam.mobile

import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.NewMediaIntake
import com.branchdam.mobile.observer.NewMediaIntake.Outcome
import com.branchdam.mobile.observer.UploadStaging
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The scan cursor can advance past eligible items once their intent is
 * persisted or already decided, and past ineligible items without a write.
 */
class NewMediaIntakeTest {

    private fun item(
        id: Long,
        takenAt: Long,
        path: String = "/DCIM/Camera/IMG_$id.jpg",
        addedAt: Long = takenAt,
    ) = MediaItem(
        id = id,
        contentUri = "content://media/external/images/media/$id",
        filePath = path,
        displayName = "IMG_$id.jpg",
        mimeType = "image/jpeg",
        sizeBytes = 100L,
        dateTakenUnix = takenAt,
        isRaw = false,
        dateAddedUnix = addedAt,
    )

    @Test
    fun testEveryItemIsStagedBeforeTheCursorIsSaved() {
        val log = mutableListOf<String>()
        val result = NewMediaIntake.commit(
            startCursor = 1_000L,
            scanned = listOf(item(2, 1_020L), item(1, 1_010L)),
            persist = { log += "stage:${it.id}"; Outcome.STAGED },
            saveCursor = { log += "cursor:$it" },
        )

        assertEquals(listOf("stage:1", "stage:2", "cursor:1020"), log)
        assertEquals(1_020L, result.cursor)
        assertEquals(listOf(1L, 2L), result.staged.map { it.id })
        assertTrue(result.enqueued.isEmpty())
    }

    @Test
    fun testFailedStagingKeepsTheCursorBelowTheItem() {
        val saved = mutableListOf<Long>()
        val result = NewMediaIntake.commit(
            startCursor = 1_000L,
            scanned = listOf(item(1, 1_010L), item(2, 1_020L), item(3, 1_030L)),
            persist = { if (it.id == 2L) Outcome.FAILED else Outcome.STAGED },
            saveCursor = { saved += it },
        )

        // Item 2 (and everything after it) must be offered again.
        assertEquals(listOf(1_010L), saved)
        assertEquals(1_010L, result.cursor)
        assertEquals(listOf(1L), result.staged.map { it.id })
    }

    @Test
    fun testFailureInTheSameSecondAsAPersistedItemRewindsBelowIt() {
        val saved = mutableListOf<Long>()
        val result = NewMediaIntake.commit(
            startCursor = 1_000L,
            scanned = listOf(item(1, 1_010L), item(2, 1_010L)),
            persist = { if (it.id == 2L) Outcome.FAILED else Outcome.STAGED },
            saveCursor = { saved += it },
        )

        // The query is DATE_TAKEN > cursor, so the cursor must stay below
        // 1010 or item 2 would never be scanned again.
        assertEquals(1_009L, result.cursor)
        assertEquals(listOf(1_009L), saved)
    }

    @Test
    fun testNothingPersistedLeavesTheCursorUntouched() {
        val saved = mutableListOf<Long>()
        val result = NewMediaIntake.commit(
            startCursor = 1_000L,
            scanned = listOf(item(1, 1_010L)),
            persist = { Outcome.FAILED },
            saveCursor = { saved += it },
        )

        assertTrue("engine not ready: the cursor must not move", saved.isEmpty())
        assertEquals(1_000L, result.cursor)
    }

    @Test
    fun testSkippedItemsAdvanceTheCursorButAreNotReoffered() {
        val result = NewMediaIntake.commit(
            startCursor = 1_000L,
            scanned = listOf(item(1, 1_010L), item(2, 1_020L)),
            persist = { if (it.id == 1L) Outcome.ALREADY_DECIDED else Outcome.ENQUEUED },
            saveCursor = {},
        )

        assertEquals(1_020L, result.cursor)
        assertTrue(result.staged.isEmpty())
        assertEquals(listOf(2L), result.enqueued.map { it.id })
    }

    @Test
    fun testIneligibleItemsAdvanceTheCursorWithoutPersistingIntent() {
        val eligible = item(1, 1L)
        val ineligible = item(2, 2L)
        val persisted = mutableListOf<MediaItem>()
        val saved = mutableListOf<Long>()
        val result = NewMediaIntake.commit(
            startCursor = 0L,
            scanned = listOf(ineligible, eligible),
            persist = { persisted += it; Outcome.ENQUEUED },
            saveCursor = { saved += it },
            isEligible = { it == eligible },
        )

        assertEquals(listOf(eligible), persisted)
        assertEquals(listOf(eligible), result.enqueued)
        assertTrue(result.staged.isEmpty())
        assertEquals(2L, result.cursor)
        assertEquals(listOf(2L), saved)
    }

    @Test
    fun testItemsWithoutAFilePathAreIgnored() {
        val persisted = mutableListOf<Long>()
        NewMediaIntake.commit(
            startCursor = 0L,
            scanned = listOf(item(1, 10L, path = ""), item(2, 20L)),
            persist = { persisted += it.id; Outcome.STAGED },
            saveCursor = {},
        )
        assertEquals(listOf(2L), persisted)
    }

    @Test
    fun testStagedItemsSurviveAProcessDeathBetweenScanAndImport() {
        EngineHolder.mockPendingImports.clear()
        var cursor = 1_000L
        // First process: scan stages via the real wrapper, then dies.
        NewMediaIntake.commit(
            startCursor = cursor,
            scanned = listOf(item(7, 1_070L)),
            persist = {
                when (com.branchdam.mobile.service.ImportConfirmationNotifier.stagePendingItem(it)) {
                    EngineHolder.StageResult.STAGED -> Outcome.STAGED
                    EngineHolder.StageResult.SUPPRESSED -> Outcome.ALREADY_DECIDED
                    EngineHolder.StageResult.FAILED -> Outcome.FAILED
                }
            },
            saveCursor = { cursor = it },
        )
        assertEquals(1_070L, cursor)

        // Second process: the item is still there to import.
        val pending = EngineHolder.listPendingImports()
        assertEquals(listOf(item(7, 1_070L).contentUri), pending?.map { it.localId })
        EngineHolder.mockPendingImports.clear()
    }

    @Test
    fun testOrdersAndAdvancesCursorByDateAddedNotDateTaken() {
        val log = mutableListOf<Long>()
        val restored = item(1, takenAt = 100L, addedAt = 2_000L)
        val undated = item(2, takenAt = 0L, addedAt = 1_500L)
        val result = NewMediaIntake.commit(
            startCursor = 1_000L,
            scanned = listOf(restored, undated),
            persist = { log += it.id; Outcome.ENQUEUED },
            saveCursor = {},
        )

        assertEquals(listOf(2L, 1L), log)
        assertEquals(2_000L, result.cursor)
    }

    @Test
    fun testKnownItemsAreDroppedAndDoNotCountAgainstPassLimit() {
        val known = (1L..5L).map { item(it, takenAt = 1_000L + it, addedAt = 1_000L + it) }
        val unknown = (6L..9L).map { item(it, takenAt = 1_000L + it, addedAt = 1_000L + it) }
        val persisted = mutableListOf<Long>()
        val result = NewMediaIntake.commit(
            startCursor = 900L,
            scanned = known + unknown,
            isKnown = { it.id <= 5L },
            persist = { persisted += it.id; Outcome.ENQUEUED },
            saveCursor = {},
            maxUnknownItems = 2,
        )

        assertEquals(listOf(6L, 7L), persisted)
        assertTrue(result.hasMore)
        assertFalse(result.stoppedForBudget)
        assertEquals(1_007L, result.cursor)
    }

    @Test
    fun testBudgetExhaustedStopsAndKeepsCursorBelowFirstUnstagedItem() {
        val saved = mutableListOf<Long>()
        val result = NewMediaIntake.commit(
            startCursor = 1_000L,
            scanned = listOf(
                item(1, 1_010L, addedAt = 1_010L),
                item(2, 1_020L, addedAt = 1_020L),
                item(3, 1_030L, addedAt = 1_030L),
            ),
            persist = { if (it.id == 2L) Outcome.BUDGET_EXHAUSTED else Outcome.ENQUEUED },
            saveCursor = { saved += it },
        )

        assertEquals(listOf(1L), result.enqueued.map { it.id })
        assertTrue(result.stoppedForBudget)
        assertTrue(result.hasMore)
        assertEquals(1_010L, result.cursor)
        assertEquals(listOf(1_010L), saved)
    }

    @Test
    fun testStagingBudgetRules() {
        val giB = 1024L * 1024L * 1024L
        // 2 GiB cap when items already wait
        assertTrue(UploadStaging.hasStagingBudget(500L, currentStagedBytes = 1L * giB, usableSpaceBytes = 10L * giB))
        assertFalse(UploadStaging.hasStagingBudget(1_500L * 1024L * 1024L, currentStagedBytes = 1L * giB, usableSpaceBytes = 10L * giB))
        assertFalse(UploadStaging.hasStagingBudget(1L, currentStagedBytes = 2L * giB, usableSpaceBytes = 10L * giB))

        // One larger item (> 2 GiB) is allowed when none wait
        assertTrue(UploadStaging.hasStagingBudget(3L * giB, currentStagedBytes = 0L, usableSpaceBytes = 10L * giB))

        // Free space must not drop below 1 GiB
        assertFalse(UploadStaging.hasStagingBudget(3L * giB, currentStagedBytes = 0L, usableSpaceBytes = 3L * giB + 500L))
    }
}
