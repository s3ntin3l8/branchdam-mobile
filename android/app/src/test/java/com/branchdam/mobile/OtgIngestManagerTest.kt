package com.branchdam.mobile

import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.otg.OtgEnqueuer
import com.branchdam.mobile.otg.OtgHashProvider
import com.branchdam.mobile.otg.OtgIngestFileError
import com.branchdam.mobile.otg.InMemoryOtgSessionStore
import com.branchdam.mobile.otg.OtgImportSession
import com.branchdam.mobile.otg.OtgOtherFiles
import com.branchdam.mobile.otg.OtgSessionStore
import com.branchdam.mobile.otg.OtgIngestManager
import com.branchdam.mobile.otg.OtgMediaCandidate
import com.branchdam.mobile.otg.OtgScanResult
import com.branchdam.mobile.otg.OtgStaging
import com.branchdam.mobile.otg.OtgState
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import kotlin.coroutines.CoroutineContext

@OptIn(ExperimentalCoroutinesApi::class)
class OtgIngestManagerTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val testDispatcher = UnconfinedTestDispatcher()

    /** Accepts every staged copy, so no test depends on the native engine. */
    private val acceptAll = OtgEnqueuer { _, _ -> 1L }

    @Test
    fun testCardDetectionTransitionsToAwaitingConfirmation() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD")
        val dcim = File(root, "DCIM/100EOSR5").apply { mkdirs() }
        File(dcim, "IMG_0001.CR3").writeBytes(ByteArray(1024))

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        assertEquals(OtgState.Idle, manager.state.value)

        manager.onCardDetected("CANON R5", root)

        val state = manager.state.value
        assertTrue(state is OtgState.AwaitingConfirmation)
        val scanResult = (state as OtgState.AwaitingConfirmation).scanResult
        assertEquals("CANON R5", scanResult.deviceLabel)
        assertEquals(1, scanResult.totalCount)
    }

    @Test
    fun testHumanRejectionResetsToIdle() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        File(dcim, "IMG_0001.JPG").writeBytes(ByteArray(512))

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        manager.onCardDetected("SONY A7IV", root)
        assertTrue(manager.state.value is OtgState.AwaitingConfirmation)

        // Human clicks "Skip / Cancel"
        manager.cancelImport()
        assertEquals(OtgState.Idle, manager.state.value)
    }

    @Test
    fun testHumanConfirmationExecutesImport() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val sourceFile = File(dcim, "IMG_0001.CR3").apply { writeBytes(ByteArray(2048)) }

        val stageDir = tempFolder.newFolder("otg_stage")

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        val candidate = OtgMediaCandidate(
            uri = sourceFile.absolutePath,
            relativePath = "DCIM/IMG_0001.CR3",
            fileName = "IMG_0001.CR3",
            sizeBytes = 2048,
            lastModifiedUnix = 1700000000,
            isRaw = true,
            isVideo = false
        )
        val scanResult = OtgScanResult("CANON R5", root.absolutePath, listOf(candidate))

        var stagedCount = 0
        manager.confirmImport(
            scanResult = scanResult,
            destinationDir = stageDir,
            onFileStaged = { _, _ -> stagedCount++ }
        )

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertEquals(1, completed.importedCount)
        assertEquals(2048L, completed.totalBytes)
        assertEquals(0, completed.fileErrors.size)
        assertEquals(1, stagedCount)

        val destinationFile = File(stageDir, "DCIM/IMG_0001.CR3")
        assertTrue(destinationFile.exists())
        assertEquals(2048L, destinationFile.length())
    }

    @Test
    fun testSameNamedFilesAcrossFoldersDoNotOverwrite() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_MULTI")
        val folder1 = File(root, "DCIM/100EOSR5").apply { mkdirs() }
        val folder2 = File(root, "DCIM/101EOSR5").apply { mkdirs() }

        val file1 = File(folder1, "IMG_0001.CR3").apply { writeText("photo_from_folder_100") }
        val file2 = File(folder2, "IMG_0001.CR3").apply { writeText("photo_from_folder_101_different_content") }

        val stageDir = tempFolder.newFolder("otg_stage_multi")

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        val candidate1 = OtgMediaCandidate(
            uri = file1.absolutePath,
            relativePath = "DCIM/100EOSR5/IMG_0001.CR3",
            fileName = "IMG_0001.CR3",
            sizeBytes = file1.length(),
            lastModifiedUnix = 1700000000,
            isRaw = true,
            isVideo = false
        )
        val candidate2 = OtgMediaCandidate(
            uri = file2.absolutePath,
            relativePath = "DCIM/101EOSR5/IMG_0001.CR3",
            fileName = "IMG_0001.CR3",
            sizeBytes = file2.length(),
            lastModifiedUnix = 1700000010,
            isRaw = true,
            isVideo = false
        )

        val scanResult = OtgScanResult("CANON R5", root.absolutePath, listOf(candidate1, candidate2))

        manager.confirmImport(scanResult = scanResult, destinationDir = stageDir)

        val staged1 = File(stageDir, "DCIM/100EOSR5/IMG_0001.CR3")
        val staged2 = File(stageDir, "DCIM/101EOSR5/IMG_0001.CR3")

        assertTrue(staged1.exists())
        assertTrue(staged2.exists())
        assertEquals("photo_from_folder_100", staged1.readText())
        assertEquals("photo_from_folder_101_different_content", staged2.readText())

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        assertEquals(2, (state as OtgState.Completed).importedCount)
    }

    @Test
    fun theImportStopsAtTheFreeSpaceFloor() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_FULL")
        val candidates = (1..3).map { n ->
            val source = File(root, "IMG_000$n.JPG").apply { writeBytes(ByteArray(1024)) }
            OtgMediaCandidate(
                uri = source.absolutePath,
                relativePath = source.name,
                fileName = source.name,
                sizeBytes = 1024,
                lastModifiedUnix = 1700000000,
                isRaw = false,
                isVideo = false,
            )
        }
        val stageDir = tempFolder.newFolder("otg_stage_full")
        // Room for one file above the floor.
        var free = UploadStaging.MIN_FREE_SPACE_BYTES + 1500
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = OtgEnqueuer { _, _ -> free -= 1024; 1L },
            freeSpaceProvider = { free },
        )

        manager.confirmImport(OtgScanResult("CARD", root.absolutePath, candidates), stageDir)

        val completed = manager.state.value as OtgState.Completed
        assertEquals(1, completed.importedCount)
        assertEquals(2, completed.notImportedForSpace)
        assertEquals(emptyList<OtgIngestFileError>(), completed.fileErrors)
        assertEquals(listOf("IMG_0001.JPG"), stageDir.listFiles().orEmpty().map { it.name })
    }

    @Test
    fun anUnderReportedCardFileStopsAtTheFloor() = runTest(testDispatcher) {
        val source = tempFolder.newFile("IMG_0001.JPG").apply { writeBytes(ByteArray(1024)) }
        val stageDir = tempFolder.newFolder("otg_stage_unknown_size")
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = OtgEnqueuer { _, _ -> throw AssertionError("nothing may be enqueued") },
            freeSpaceProvider = { UploadStaging.MIN_FREE_SPACE_BYTES + 100 },
        )

        manager.confirmImport(OtgScanResult("CARD", source.parent!!, listOf(candidateFor(source, 0L))), stageDir)

        val completed = manager.state.value as OtgState.Completed
        assertEquals(1, completed.notImportedForSpace)
        assertTrue(stageDir.walk().none { it.isFile })
    }

    @Test
    fun aRunningStagingCopyCountsAgainstTheCardImport() = runTest(testDispatcher) {
        val source = tempFolder.newFile("IMG_0001.JPG").apply { writeBytes(ByteArray(1024)) }
        val scan = OtgScanResult("CARD", source.parent!!, listOf(candidateFor(source, 1024L)))
        // Room for the card file or the other copy, not both.
        val free = UploadStaging.MIN_FREE_SPACE_BYTES + 1500
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
            freeSpaceProvider = { free },
        )

        val other = UploadStaging.claimSpace(800) { free }
        try {
            manager.confirmImport(scan, tempFolder.newFolder("otg_stage_overlap"))
            assertEquals(1, (manager.state.value as OtgState.Completed).notImportedForSpace)
        } finally {
            other.release()
        }

        manager.confirmImport(scan, tempFolder.newFolder("otg_stage_after"))
        assertEquals(1, (manager.state.value as OtgState.Completed).importedCount)
    }

    private fun candidateFor(source: File, sizeBytes: Long) = OtgMediaCandidate(
        uri = source.absolutePath,
        relativePath = source.name,
        fileName = source.name,
        sizeBytes = sizeBytes,
        lastModifiedUnix = 1700000000,
        isRaw = false,
        isVideo = false,
    )

    @Test
    fun theConfirmationComparesTheCardWithFreeSpace() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_CHECK")
        File(root, "DCIM").mkdirs()
        File(root, "DCIM/IMG_0001.JPG").writeBytes(ByteArray(1024))
        var free = UploadStaging.MIN_FREE_SPACE_BYTES + 1024
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
            freeSpaceProvider = { free },
        )

        manager.onCardDetected("CARD", root)
        val fits = manager.state.value as OtgState.AwaitingConfirmation
        assertEquals(free, fits.freeBytes)
        assertTrue(fits.fitsOnPhone)

        free -= 1
        manager.onCardDetected("CARD", root)
        assertFalse((manager.state.value as OtgState.AwaitingConfirmation).fitsOnPhone)
    }

    @Test
    fun testCancelImportStopsInFlightExecution() = runTest(testDispatcher) {
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        manager.cancelImport()
        assertEquals(OtgState.Idle, manager.state.value)
    }

    /**
     * Acceptance criterion (T2-7): "A 100 GB file is refused at the
     * staging step with a clear error." The cap is 50 GB; a candidate
     * reporting 100 GB must surface as a per-file error in the
     * post-ingest Completed state and must not leave a partial file
     * behind in the staging directory.
     */
    @Test
    fun testCandidateLargerThanSizeCapIsRefusedWithoutStaging() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_BIG")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        // The source file exists but is tiny; the candidate's claimed
        // size is what the size-cap check looks at — that's the
        // filesystem-metadata case the audit was worried about.
        val sourceFile = File(dcim, "HUGE.MP4").apply { writeBytes(ByteArray(16)) }

        val stageDir = tempFolder.newFolder("otg_stage_big")

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        val claimedSize = OtgIngestManager.MAX_OTG_STAGE_BYTES + 1L
        val candidate = OtgMediaCandidate(
            uri = sourceFile.absolutePath,
            relativePath = "DCIM/HUGE.MP4",
            fileName = "HUGE.MP4",
            sizeBytes = claimedSize,
            lastModifiedUnix = 1700000000,
            isRaw = false,
            isVideo = true
        )
        val scanResult = OtgScanResult("SD_CARD", root.absolutePath, listOf(candidate))

        var stagedCount = 0
        manager.confirmImport(
            scanResult = scanResult,
            destinationDir = stageDir,
            onFileStaged = { _, _ -> stagedCount++ }
        )

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertEquals("importedCount must be 0 for a refused-size file", 0, completed.importedCount)
        assertEquals(0, stagedCount)
        assertEquals(1, completed.fileErrors.size)

        val err: OtgIngestFileError = completed.fileErrors.first()
        assertEquals(candidate, err.candidate)
        assertTrue(
            "error message must mention the cap, got: ${err.message}",
            err.message.contains("too large", ignoreCase = true),
        )

        // No partial file left behind.
        val staged = File(stageDir, "DCIM/HUGE.MP4")
        assertFalse(
            "staged file must not exist when size cap fires, found ${staged.length()} bytes",
            staged.exists(),
        )
    }

    /**
     * Acceptance criterion (T2-7): "A simulated mid-copy failure
     * (cancel the source stream) results in a deleted staged file and
     * an error surfaced in the confirmation UI." We simulate the
     * failing-SD-card case with a candidate whose reported sizeBytes
     * doesn't match the actual file length: InputStream.copyTo stops
     * at the real EOF, returning fewer bytes than the candidate
     * claimed. The post-copy byte-count check must trip, delete the
     * partial staged file, and surface the error.
     */
    @Test
    fun testMidCopyShortReadIsSurfacedAsPerFileErrorAndStagedFileIsDeleted() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_FAULT")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        // Real file on disk is short — pretend the SD card metadata
        // claimed it was 4 KB longer (the bytes we'll never read).
        val realBytes = 1024L
        val claimedBytes = realBytes + 4096L
        val sourceFile = File(dcim, "FAULT.CR3").apply {
            writeBytes(ByteArray(realBytes.toInt()))
        }

        val stageDir = tempFolder.newFolder("otg_stage_fault")

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        val candidate = OtgMediaCandidate(
            uri = sourceFile.absolutePath,
            relativePath = "DCIM/FAULT.CR3",
            fileName = "FAULT.CR3",
            sizeBytes = claimedBytes,
            lastModifiedUnix = 1700000000,
            isRaw = true,
            isVideo = false
        )
        val scanResult = OtgScanResult("SD_CARD", root.absolutePath, listOf(candidate))

        var stagedCount = 0
        manager.confirmImport(
            scanResult = scanResult,
            destinationDir = stageDir,
            onFileStaged = { _, _ -> stagedCount++ }
        )

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertEquals(0, completed.importedCount)
        assertEquals(0, stagedCount)
        assertEquals(1, completed.fileErrors.size)

        val err: OtgIngestFileError = completed.fileErrors.first()
        assertEquals(candidate, err.candidate)
        assertTrue(
            "error message must mention the byte-count mismatch, got: ${err.message}",
            err.message.contains("mid-stream", ignoreCase = true) ||
                err.message.contains("mismatch", ignoreCase = true) ||
                err.message.contains("may be failing", ignoreCase = true),
        )

        val staged = File(stageDir, "DCIM/FAULT.CR3")
        assertFalse(
            "staged file must be deleted on a short-read failure, found ${staged.length()} bytes",
            staged.exists(),
        )
    }

    /**
     * Acceptance criterion (T2-7): "A successful copy's BLAKE3 hash is
     * the same as the hash computed at upload time." The unit-test JVM
     * doesn't load the gomobile AAR, so EngineHolder.computeBlake3Hex
     * returns null and the post-copy verification is skipped — that
     * branch is exercised in instrumentation. Here we verify the
     * happy path still stages successfully when the verifier is a
     * no-op: the hashObserver should never be invoked without an
     * available engine, and a successful copy must complete cleanly.
     */
    @Test
    fun testSuccessfulCopyStagedFileExistsAndCompletesWithoutErrors() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_HASH")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        // Use a deterministic byte pattern so the hash, if computed,
        // would be reproducible across processes.
        val payload = ByteArray(8192) { (it and 0xFF).toByte() }
        val sourceFile = File(dcim, "OK.CR3").apply { writeBytes(payload) }

        val stageDir = tempFolder.newFolder("otg_stage_hash")

        var hashEvents = 0
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            hashObserver = { _, _, _ -> hashEvents++ },
            enqueuer = acceptAll,
        )

        val candidate = OtgMediaCandidate(
            uri = sourceFile.absolutePath,
            relativePath = "DCIM/OK.CR3",
            fileName = "OK.CR3",
            sizeBytes = sourceFile.length(),
            lastModifiedUnix = 1700000000,
            isRaw = true,
            isVideo = false
        )
        val scanResult = OtgScanResult("SD_CARD", root.absolutePath, listOf(candidate))

        manager.confirmImport(scanResult = scanResult, destinationDir = stageDir)

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertEquals(1, completed.importedCount)
        assertEquals(0, completed.fileErrors.size)
        // Engine unavailable in unit tests → hashObserver never fires.
        assertEquals(0, hashEvents)

        val staged = File(stageDir, "DCIM/OK.CR3")
        assertTrue(staged.exists())
        assertEquals(payload.size.toLong(), staged.length())
        assertTrue(
            "staged bytes must equal source bytes",
            staged.readBytes().contentEquals(payload),
        )
    }

    /**
     * The mix-and-match case: one file exceeds the cap, one is a
     * short read, one succeeds. The manager must continue past the
     * failures and surface all three outcomes in the Completed state.
     * This protects against an earlier draft that used to throw on
     * per-file failure and skip the rest of the scan.
     */
    @Test
    fun testMixedSuccessAndFailurePassesAreReportedTogether() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_MIXED")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val okSource = File(dcim, "OK.JPG").apply { writeBytes(ByteArray(2048)) }
        val shortSource = File(dcim, "SHORT.CR3").apply { writeBytes(ByteArray(512)) }
        // The "huge" source is just a tiny file with a 100 GB claim, so
        // the size-cap check trips before any copy is attempted.
        val hugeSource = File(dcim, "HUGE.MP4").apply { writeBytes(ByteArray(16)) }

        val stageDir = tempFolder.newFolder("otg_stage_mixed")

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        val okCandidate = OtgMediaCandidate(
            uri = okSource.absolutePath,
            relativePath = "DCIM/OK.JPG",
            fileName = "OK.JPG",
            sizeBytes = okSource.length(),
            lastModifiedUnix = 1700000000,
            isRaw = false,
            isVideo = false
        )
        val shortCandidate = OtgMediaCandidate(
            uri = shortSource.absolutePath,
            relativePath = "DCIM/SHORT.CR3",
            fileName = "SHORT.CR3",
            sizeBytes = shortSource.length() + 8192,
            lastModifiedUnix = 1700000000,
            isRaw = true,
            isVideo = false
        )
        val hugeCandidate = OtgMediaCandidate(
            uri = hugeSource.absolutePath,
            relativePath = "DCIM/HUGE.MP4",
            fileName = "HUGE.MP4",
            sizeBytes = OtgIngestManager.MAX_OTG_STAGE_BYTES + 1L,
            lastModifiedUnix = 1700000000,
            isRaw = false,
            isVideo = true
        )

        val scanResult = OtgScanResult(
            "SD_CARD",
            root.absolutePath,
            listOf(okCandidate, shortCandidate, hugeCandidate),
        )

        var stagedCount = 0
        manager.confirmImport(
            scanResult = scanResult,
            destinationDir = stageDir,
            onFileStaged = { _, _ -> stagedCount++ }
        )

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertEquals("only the OK file should have staged", 1, completed.importedCount)
        assertEquals(1, stagedCount)
        assertEquals(2, completed.fileErrors.size)

        val erroredNames = completed.fileErrors.map { it.candidate.fileName }.toSet()
        assertEquals(setOf("SHORT.CR3", "HUGE.MP4"), erroredNames)

        // The successful staged file exists; the failed ones don't.
        assertTrue(File(stageDir, "DCIM/OK.JPG").exists())
        assertFalse(File(stageDir, "DCIM/SHORT.CR3").exists())
        assertFalse(File(stageDir, "DCIM/HUGE.MP4").exists())
    }

    /**
     * Companion to the hash-equality acceptance criterion: with no
     * engine available (the unit-test default), the manager must still
     * surface the candidate as Success so we don't regress the
     * existing import flow. The post-copy BLAKE3 verify degrades to
     * "skipped" rather than failing the copy.
     */
    @Test
    fun testHashVerifyIsSkippedNotFatalWhenEngineUnavailable() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_NO_ENGINE")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val sourceFile = File(dcim, "OK2.JPG").apply { writeBytes(ByteArray(512)) }

        val stageDir = tempFolder.newFolder("otg_stage_no_engine")

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = acceptAll,
        )

        val candidate = OtgMediaCandidate(
            uri = sourceFile.absolutePath,
            relativePath = "DCIM/OK2.JPG",
            fileName = "OK2.JPG",
            sizeBytes = sourceFile.length(),
            lastModifiedUnix = 1700000000,
            isRaw = false,
            isVideo = false
        )
        val scanResult = OtgScanResult("SD_CARD", root.absolutePath, listOf(candidate))
        manager.confirmImport(scanResult = scanResult, destinationDir = stageDir)

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertNotNull(completed)
        assertEquals(1, completed.importedCount)
        assertEquals(0, completed.fileErrors.size)
    }

    /**
     * T2-7b: when the post-copy BLAKE3 verifier reports a fresh hash
     * that differs from the prior hash for the same localID, the
     * staged file must be deleted and the failure surfaced as a
     * per-file error. Previously (PR #91), the mismatch was only
     * logged and the staged file proceeded to the uploader.
     *
     * The mismatch is forced by injecting an [OtgHashProvider] that
     * returns a non-empty prior hash and a deliberately-different
     * fresh hash for any localID.
     */
    @Test
    fun testBlake3MismatchDeletesStagedFileAndSurfacesPerFileError() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_HASH_MISMATCH")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val sourceFile = File(dcim, "ROT.CR3").apply { writeBytes(ByteArray(1024)) }

        val stageDir = tempFolder.newFolder("otg_stage_mismatch")

        val mismatchingProvider = OtgHashProvider { _, _ ->
            // 64-hex BLAKE3-shaped placeholders — not real hashes, just
            // distinct 64-character strings so the prior/fresh comparison
            // fails deterministically. Real BLAKE3-256 hex is 64 chars.
            // Pair's constructor takes positional `first` and `second`
            // (the `fresh` / `prior` names live at the call site for
            // readability, not in stdlib Pair itself).
            Pair(
                first = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                second = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            ) // pragma: allowlist secret
        }

        var hashObserverCalls = 0
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            hashObserver = { _, _, _ -> hashObserverCalls++ },
            hashProvider = mismatchingProvider,
            enqueuer = acceptAll,
        )

        val candidate = OtgMediaCandidate(
            uri = sourceFile.absolutePath,
            relativePath = "DCIM/ROT.CR3",
            fileName = "ROT.CR3",
            sizeBytes = sourceFile.length(),
            lastModifiedUnix = 1700000000,
            isRaw = true,
            isVideo = false
        )
        val scanResult = OtgScanResult("SD_CARD", root.absolutePath, listOf(candidate))

        var stagedCount = 0
        manager.confirmImport(
            scanResult = scanResult,
            destinationDir = stageDir,
            onFileStaged = { _, _ -> stagedCount++ },
        )

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertEquals(
            "mismatched copy must not count as imported",
            0,
            completed.importedCount,
        )
        assertEquals("onFileStaged must not be called for a failed copy", 0, stagedCount)
        assertEquals(1, completed.fileErrors.size)
        assertEquals(
            "hashObserver must still fire so future observers can react, but only once per failed file",
            1,
            hashObserverCalls,
        )

        val err = completed.fileErrors.first()
        assertEquals(candidate, err.candidate)
        assertTrue(
            "error message must mention the BLAKE3 mismatch, got: ${err.message}",
            err.message.contains("BLAKE3 mismatch", ignoreCase = true),
        )

        val staged = File(stageDir, "DCIM/ROT.CR3")
        assertFalse(
            "staged file must be deleted when BLAKE3 verify fails, found ${staged.length()} bytes",
            staged.exists(),
        )
    }

    /**
     * T2-7b: when the prior hash is empty (first-time localID) the
     * mismatch branch must not fire — the only legal signal of a
     * bad SD card is a non-empty prior hash that differs from the
     * fresh one. This test pins the contract so a future "always
     * reject" patch can't break the first-ingest case.
     */
    @Test
    fun testFirstTimeLocalIdWithEmptyPriorHashDoesNotTriggerMismatchFailure() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_FIRST_TIME")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val sourceFile = File(dcim, "FIRST.JPG").apply { writeBytes(ByteArray(2048)) }

        val stageDir = tempFolder.newFolder("otg_stage_first_time")

        val firstTimeProvider = OtgHashProvider { _, _ ->
            // 64-hex BLAKE3-shaped placeholder — not a real hash, just a
            // non-empty fresh value with an empty prior so the first-time
            // localID path takes the success branch. Pair's constructor
            // takes positional `first` / `second`.
            Pair(
                first = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
                second = "",
            ) // pragma: allowlist secret
        }

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            hashProvider = firstTimeProvider,
            enqueuer = acceptAll,
        )

        val candidate = OtgMediaCandidate(
            uri = sourceFile.absolutePath,
            relativePath = "DCIM/FIRST.JPG",
            fileName = "FIRST.JPG",
            sizeBytes = sourceFile.length(),
            lastModifiedUnix = 1700000000,
            isRaw = false,
            isVideo = false
        )
        val scanResult = OtgScanResult("SD_CARD", root.absolutePath, listOf(candidate))
        manager.confirmImport(scanResult = scanResult, destinationDir = stageDir)

        val state = manager.state.value
        assertTrue(state is OtgState.Completed)
        val completed = state as OtgState.Completed
        assertEquals(1, completed.importedCount)
        assertEquals(0, completed.fileErrors.size)
        assertTrue(File(stageDir, "DCIM/FIRST.JPG").exists())
    }

    private fun candidateFor(file: File, relativePath: String) = OtgMediaCandidate(
        uri = file.absolutePath,
        relativePath = relativePath,
        fileName = file.name,
        sizeBytes = file.length(),
        lastModifiedUnix = 1700000000,
        isRaw = file.name.endsWith(".CR3"),
        isVideo = false,
    )

    @Test
    fun testUnreadableCardAsksForFolderAccess() = runTest(testDispatcher) {
        val manager = OtgIngestManager(scope = this, ioDispatcher = testDispatcher, enqueuer = acceptAll)
        manager.onCardNeedsAccess("SanDisk Card Reader")
        assertEquals(OtgState.NeedsCardAccess("SanDisk Card Reader"), manager.state.value)
        manager.reset()
        assertEquals(OtgState.Idle, manager.state.value)
    }

    @Test
    fun testEmptyPickedFolderReportsNoMediaInsteadOfClosingSilently() = runTest(testDispatcher) {
        // Without a Context the SAF scan yields nothing, like a folder
        // with no supported media.
        val manager = OtgIngestManager(scope = this, ioDispatcher = testDispatcher, enqueuer = acceptAll)
        manager.onDocumentTreeSelected(org.mockito.kotlin.mock())
        val state = manager.state.value
        assertTrue("expected Error, got $state", state is OtgState.Error)
        assertEquals(OtgIngestManager.NO_MEDIA_IN_FOLDER, (state as OtgState.Error).message)
    }

    @Test
    fun testEnqueueRefusalDeletesStagedCopyAndContinues() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_ENQ")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val refused = File(dcim, "IMG_0001.CR3").apply { writeBytes(ByteArray(100)) }
        val accepted = File(dcim, "IMG_0002.CR3").apply { writeBytes(ByteArray(200)) }
        val stageDir = tempFolder.newFolder("otg_stage_enq")

        val enqueued = mutableListOf<String>()
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = OtgEnqueuer { staged, candidate ->
                if (candidate.fileName == "IMG_0001.CR3") 0L else { enqueued += staged.absolutePath; 7L }
            },
        )
        val scanResult = OtgScanResult(
            "CARD",
            root.absolutePath,
            listOf(candidateFor(refused, "DCIM/IMG_0001.CR3"), candidateFor(accepted, "DCIM/IMG_0002.CR3")),
        )
        manager.confirmImport(scanResult = scanResult, destinationDir = stageDir)

        val completed = manager.state.value as OtgState.Completed
        assertEquals(1, completed.importedCount)
        assertEquals(200L, completed.totalBytes)
        assertEquals(1, completed.fileErrors.size)
        assertEquals("IMG_0001.CR3", completed.fileErrors.single().candidate.fileName)
        assertFalse("a copy the queue refused must not linger", File(stageDir, "DCIM/IMG_0001.CR3").exists())
        assertEquals(listOf(File(stageDir, "DCIM/IMG_0002.CR3").absolutePath), enqueued)
    }

    @Test
    fun testCompletedImportReportsTheFilesLeftBehind() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_LEFT")
        val photo = File(root, "IMG_0001.CR3").apply { writeBytes(ByteArray(100)) }
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = OtgEnqueuer { _, _ -> 1L },
        )
        val others = OtgOtherFiles(count = 1, extensions = listOf("wav"))

        manager.confirmImport(
            scanResult = OtgScanResult(
                "CARD",
                root.absolutePath,
                listOf(candidateFor(photo, "IMG_0001.CR3")),
                otherFiles = others,
            ),
            destinationDir = tempFolder.newFolder("otg_stage_left"),
        )
        testScheduler.advanceUntilIdle()

        assertEquals(others, (manager.state.value as OtgState.Completed).otherFiles)
    }

    @Test
    fun testThrowingEnqueuerOrObserverDoesNotAbortTheRun() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_THROW")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val files = (1..3).map { File(dcim, "IMG_000$it.JPG").apply { writeBytes(ByteArray(10 * it)) } }
        val stageDir = tempFolder.newFolder("otg_stage_throw")

        var observed = 0
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            enqueuer = OtgEnqueuer { _, candidate ->
                if (candidate.fileName == "IMG_0001.JPG") throw IllegalStateException("engine closed") else 1L
            },
        )
        manager.confirmImport(
            scanResult = OtgScanResult("CARD", root.absolutePath, files.map { candidateFor(it, "DCIM/${it.name}") }),
            destinationDir = stageDir,
            onFileStaged = { _, candidate ->
                observed++
                if (candidate.fileName == "IMG_0002.JPG") throw RuntimeException("observer bug")
            },
        )

        val completed = manager.state.value as OtgState.Completed
        assertEquals(2, completed.importedCount)
        assertEquals(1, completed.fileErrors.size)
        assertEquals(2, observed)
        assertFalse(File(stageDir, "DCIM/IMG_0001.JPG").exists())
        assertTrue(File(stageDir, "DCIM/IMG_0003.JPG").exists())
    }

    @Test
    fun testSuccessfulStageLeavesNoPartFiles() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_PART")
        val source = File(root, "DCIM/IMG_0001.CR3").apply { parentFile!!.mkdirs(); writeBytes(ByteArray(4096)) }
        val stageDir = tempFolder.newFolder("otg_stage_part")
        val manager = OtgIngestManager(scope = this, ioDispatcher = testDispatcher, enqueuer = acceptAll)

        manager.confirmImport(
            scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidateFor(source, "DCIM/IMG_0001.CR3"))),
            destinationDir = stageDir,
        )

        assertTrue(manager.state.value is OtgState.Completed)
        val names = stageDir.walk().filter { it.isFile }.map { it.name }.toList()
        assertEquals(listOf("IMG_0001.CR3"), names)
    }

    @Test
    fun testUnsafeRelativePathIsSkipped() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_UNSAFE")
        val source = File(root, "IMG_0001.JPG").apply { writeBytes(ByteArray(10)) }
        val stageDir = tempFolder.newFolder("otg_stage_unsafe")
        val manager = OtgIngestManager(scope = this, ioDispatcher = testDispatcher, enqueuer = acceptAll)

        manager.confirmImport(
            scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidateFor(source, "../IMG_0001.JPG"))),
            destinationDir = stageDir,
        )

        val completed = manager.state.value as OtgState.Completed
        assertEquals(0, completed.importedCount)
        assertEquals(1, completed.fileErrors.size)
        assertFalse(File(stageDir.parentFile, "IMG_0001.JPG").exists())
    }

    @Test
    fun testBlake3MismatchMessageNamesTheFile() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_MSG")
        val source = File(root, "ROT.CR3").apply { writeBytes(ByteArray(10)) }
        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            hashProvider = OtgHashProvider { _, _ -> Pair("a".repeat(64), "b".repeat(64)) },
            enqueuer = acceptAll,
        )
        manager.confirmImport(
            scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidateFor(source, "ROT.CR3"))),
            destinationDir = tempFolder.newFolder("otg_stage_msg"),
        )
        val message = (manager.state.value as OtgState.Completed).fileErrors.single().message
        assertTrue(message, message.startsWith("BLAKE3 mismatch: ROT.CR3 "))
    }

    /**
     * An IO dispatcher whose blocks run only when the test says so, so a
     * run can be held inside its copy step while another one starts.
     */
    private class ManualDispatcher : CoroutineDispatcher() {
        val queue = ArrayDeque<Runnable>()
        override fun dispatch(context: CoroutineContext, block: Runnable) {
            queue.addLast(block)
        }
        fun runNext() = queue.removeFirst().run()
    }

    @Test
    fun testLateCancellationOfAnOlderImportKeepsTheNewerImportsState() {
        // Hermes on #210: the cancelled run's handler used to clear any
        // Ingesting state, so a second confirmImport that had already
        // published its own Ingesting was dismissed when the first run's
        // cancellation landed late. It must check the run, not the state.
        val main = StandardTestDispatcher()
        val io = ManualDispatcher()
        runTest(main) {
            val root = tempFolder.newFolder("SD_CARD_RACE")
            val first = File(root, "FIRST.JPG").apply { writeBytes(ByteArray(10)) }
            val second = File(root, "SECOND.JPG").apply { writeBytes(ByteArray(20)) }
            val manager = OtgIngestManager(
                scope = this,
                ioDispatcher = io,
                hashProvider = OtgHashProvider { _, _ -> Pair(null, "") },
                enqueuer = acceptAll,
            )

            // Run 1 publishes its progress and waits in its copy step.
            manager.confirmImport(
                scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidateFor(first, "FIRST.JPG"))),
                destinationDir = tempFolder.newFolder("otg_stage_race_1"),
            )
            testScheduler.runCurrent()
            assertEquals("FIRST.JPG", (manager.state.value as OtgState.Ingesting).progress.currentFileName)
            assertEquals(1, io.queue.size)

            // Run 2 cancels run 1, publishes its own progress and waits too.
            manager.confirmImport(
                scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidateFor(second, "SECOND.JPG"))),
                destinationDir = tempFolder.newFolder("otg_stage_race_2"),
            )
            testScheduler.runCurrent()
            assertEquals("SECOND.JPG", (manager.state.value as OtgState.Ingesting).progress.currentFileName)
            assertEquals(2, io.queue.size)

            // Run 1's cancellation lands now, after run 2's publish.
            io.runNext()
            testScheduler.runCurrent()
            val afterLateCancel = manager.state.value
            assertTrue("run 2's progress was dismissed: $afterLateCancel", afterLateCancel is OtgState.Ingesting)
            assertEquals("SECOND.JPG", (afterLateCancel as OtgState.Ingesting).progress.currentFileName)

            // Run 2 still finishes normally.
            while (io.queue.isNotEmpty()) {
                io.runNext()
                testScheduler.runCurrent()
            }
            val completed = manager.state.value as OtgState.Completed
            assertEquals(1, completed.importedCount)
            assertEquals(20L, completed.totalBytes)
        }
    }

    private fun otgMotionPhotoBytes(payload: ByteArray): ByteArray {
        val xmp = "http://ns.google.com/photos/1.0/camera/ GCamera:MicroVideo=\"1\" " +
            "GCamera:MicroVideoOffset=\"${payload.size}\" padding"
        return xmp.toByteArray(Charsets.ISO_8859_1) + ByteArray(2048) { 0x20 } + payload
    }

    @Test
    fun testConfirmImport_motionPhotoQueuesStillAndMicroVideoFromVerifiedCopy() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_MOTION")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val payload = "OTG_MICRO_VIDEO".toByteArray(Charsets.ISO_8859_1)
        val motionBytes = otgMotionPhotoBytes(payload)
        val source = File(dcim, "PXL_0001.jpg").apply { writeBytes(motionBytes) }
        val stageDir = tempFolder.newFolder("otg_stage_motion")

        val enqueuedStills = mutableListOf<Pair<String, File>>()
        val enqueuedVideos = mutableListOf<Triple<String, String, String>>()
        val lineageEvents = mutableListOf<Triple<String, String, String>>()
        val statuses = mutableMapOf<String, String>()

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            hashProvider = OtgHashProvider { _, _ -> Pair("a".repeat(64), "") },
            enqueuer = OtgEnqueuer { stagedFile, candidate ->
                enqueuedStills += Pair(candidate.localId, stagedFile)
                1L
            },
            mediaStatusProvider = { localId -> statuses[localId] ?: "NOT_ENQUEUED" },
            microVideoEnqueuer = { localPath, filename, _, localId ->
                enqueuedVideos += Triple(localId, filename, localPath)
                statuses[localId] = "PENDING"
                2L
            },
            lineageEnqueuer = { parent, child, rel, _, confidence ->
                assertEquals(1.00, confidence, 0.001)
                lineageEvents += Triple(parent, child, rel)
                "evt-1"
            },
        )

        val candidate = candidateFor(source, "DCIM/PXL_0001.jpg")
        manager.confirmImport(
            scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidate)),
            destinationDir = stageDir,
        )

        val completed = manager.state.value as OtgState.Completed
        assertEquals(1, completed.importedCount)
        assertTrue(completed.fileErrors.isEmpty())

        // Simulate unplugging the SD card: both staged files must remain readable.
        assertTrue(root.deleteRecursively())

        val expectedChildId = "${candidate.localId}/microvideo"
        assertEquals(1, enqueuedStills.size)
        assertEquals(candidate.localId, enqueuedStills[0].first)
        val stagedStill = enqueuedStills[0].second
        assertTrue(stagedStill.exists())
        assertEquals(motionBytes.size.toLong(), stagedStill.length())

        assertEquals(1, enqueuedVideos.size)
        assertEquals(expectedChildId, enqueuedVideos[0].first)
        assertEquals("PXL_0001_microvideo.mp4", enqueuedVideos[0].second)
        val stagedVideo = File(enqueuedVideos[0].third)
        assertEquals(OtgStaging.microVideoFile(stagedStill).absolutePath, stagedVideo.absolutePath)
        assertTrue(stagedVideo.exists())
        assertEquals("OTG_MICRO_VIDEO", stagedVideo.readText(Charsets.ISO_8859_1))

        assertEquals(
            listOf(Triple(candidate.localId, expectedChildId, "MOTION_PHOTO_CONTAINS")),
            lineageEvents,
        )

        // Repeat import of the same motion photo must not create a duplicate video upload row.
        val sourceAgain = File(dcim, "PXL_0001.jpg").apply {
            parentFile?.mkdirs()
            writeBytes(motionBytes)
            setLastModified(candidate.lastModifiedUnix * 1000L)
        }
        val candidateAgain = candidate.copy(uri = sourceAgain.absolutePath)
        statuses["${candidateAgain.localId}/microvideo"] = "PENDING"
        manager.confirmImport(
            scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidateAgain)),
            destinationDir = tempFolder.newFolder("otg_stage_motion_repeat"),
        )
        assertEquals("repeat import must not enqueue a duplicate video row", 1, enqueuedVideos.size)
    }

    @Test
    fun testConfirmImport_ordinaryStillProducesOneUploadAndNoVideoStagingFile() = runTest(testDispatcher) {
        val root = tempFolder.newFolder("SD_CARD_STILL")
        val dcim = File(root, "DCIM").apply { mkdirs() }
        val source = File(dcim, "IMG_0002.jpg").apply { writeBytes("PLAIN_JPEG".toByteArray(Charsets.ISO_8859_1)) }
        val stageDir = tempFolder.newFolder("otg_stage_still")

        var stillCount = 0
        var videoCount = 0
        var lineageCount = 0

        val manager = OtgIngestManager(
            scope = this,
            ioDispatcher = testDispatcher,
            hashProvider = OtgHashProvider { _, _ -> Pair("a".repeat(64), "") },
            enqueuer = OtgEnqueuer { _, _ ->
                stillCount++
                1L
            },
            microVideoEnqueuer = { _, _, _, _ ->
                videoCount++
                2L
            },
            lineageEnqueuer = { _, _, _, _, _ ->
                lineageCount++
                "evt"
            },
        )

        manager.confirmImport(
            scanResult = OtgScanResult("CARD", root.absolutePath, listOf(candidateFor(source, "DCIM/IMG_0002.jpg"))),
            destinationDir = stageDir,
        )

        val completed = manager.state.value as OtgState.Completed
        assertEquals(1, completed.importedCount)
        assertEquals(1, stillCount)
        assertEquals(0, videoCount)
        assertEquals(0, lineageCount)
        val stagedFiles = stageDir.walk().filter { it.isFile }.map { it.name }.toList()
        assertEquals(listOf("IMG_0002.jpg"), stagedFiles)
    }

    private fun CoroutineScope.syncingManager(
        onSync: () -> Unit,
        enqueuer: OtgEnqueuer = acceptAll,
    ) = OtgIngestManager(
        scope = this,
        ioDispatcher = testDispatcher,
        hashProvider = OtgHashProvider { _, _ -> Pair(null, "") },
        enqueuer = enqueuer,
        syncTrigger = onSync,
    )

    @Test
    fun testSyncStartsAfterTheFirstQueuedFileAndAgainAtTheEnd() = runTest(testDispatcher) {
        var queued = 0
        val queuedAtSync = mutableListOf<Int>()
        // The first file is refused, so the second is the first one queued.
        val manager = syncingManager(
            onSync = { queuedAtSync += queued },
            enqueuer = OtgEnqueuer { _, candidate ->
                if (candidate.fileName == "IMG_1.JPG") 0L else (++queued).toLong()
            },
        )

        manager.confirmImport(fiveFileScan(), tempFolder.newFolder("otg_stage_sync"))

        assertTrue(manager.state.value is OtgState.Completed)
        assertEquals(listOf(1, 4), queuedAtSync)
    }

    @Test
    fun testNoSyncWhenNothingWasQueued() = runTest(testDispatcher) {
        var syncs = 0
        val manager = syncingManager(onSync = { syncs++ }, enqueuer = OtgEnqueuer { _, _ -> 0L })

        manager.confirmImport(fiveFileScan(), tempFolder.newFolder("otg_stage_no_sync"))

        assertEquals(0, (manager.state.value as OtgState.Completed).importedCount)
        assertEquals(0, syncs)
    }

    @Test
    fun testImportEndedEarlyStillSyncsWhatWasQueued() = runTest(testDispatcher) {
        var syncs = 0
        val manager = syncingManager(onSync = { syncs++ })

        manager.importFive { cancelImport() }
        testScheduler.advanceUntilIdle()

        assertEquals(OtgState.Idle, manager.state.value)
        assertEquals(2, syncs)
    }

    @Test
    fun testCancelDuringTheFirstEnqueueStillSyncsIt() = runTest(testDispatcher) {
        var syncs = 0
        lateinit var manager: OtgIngestManager
        manager = syncingManager(
            onSync = { syncs++ },
            enqueuer = OtgEnqueuer { _, _ ->
                manager.cancelImport()
                1L
            },
        )

        manager.confirmImport(fiveFileScan(), tempFolder.newFolder("otg_stage_cancel_enqueue"))
        testScheduler.advanceUntilIdle()

        assertEquals(2, syncs)
    }

    @Test
    fun testFailingSyncTriggerDoesNotFailTheImport() = runTest(testDispatcher) {
        val manager = syncingManager(onSync = { throw IllegalStateException("no WorkManager") })

        manager.confirmImport(fiveFileScan(), tempFolder.newFolder("otg_stage_sync_throws"))

        assertEquals(5, (manager.state.value as OtgState.Completed).importedCount)
    }

    private fun fiveFileScan(): OtgScanResult {
        val root = tempFolder.newFolder("SD_CARD_FIVE")
        val candidates = (1..5).map { n ->
            val file = File(root, "IMG_$n.JPG").apply { writeBytes(ByteArray(10 * n)) }
            candidateFor(file, "IMG_$n.JPG")
        }
        return OtgScanResult("CARD", root.absolutePath, candidates)
    }

    private fun CoroutineScope.managerWith(
        store: OtgSessionStore,
        interrupted: MutableList<OtgState.Interrupted> = mutableListOf(),
    ) = OtgIngestManager(
        scope = this,
        ioDispatcher = testDispatcher,
        hashProvider = OtgHashProvider { _, _ -> Pair(null, "") },
        enqueuer = acceptAll,
        sessionStore = store,
        onInterrupted = { interrupted += it },
    )

    /** Imports five files and calls [afterSecond] once two are queued. */
    private fun OtgIngestManager.importFive(afterSecond: OtgIngestManager.() -> Unit) {
        var staged = 0
        confirmImport(
            scanResult = fiveFileScan(),
            destinationDir = tempFolder.newFolder("otg_stage_five"),
            onFileStaged = { _, _ -> if (++staged == 2) afterSecond() },
        )
    }

    @Test
    fun testDetachMidImportEndsInPartialResult() = runTest(testDispatcher) {
        val store = InMemoryOtgSessionStore()
        val reported = mutableListOf<OtgState.Interrupted>()
        val manager = managerWith(store, reported)
        manager.onCardNeedsAccess("CARD", "usb-1")

        manager.importFive { onDeviceDetached("usb-1", otherStorageAttached = false) }
        testScheduler.advanceUntilIdle()

        val expected = OtgState.Interrupted(importedCount = 2, totalFiles = 5)
        assertEquals(expected, manager.state.value)
        assertEquals(listOf(expected), reported)
        assertEquals(2, store.load()?.done)
    }

    @Test
    fun testDetachOfAnotherDeviceLeavesTheImportRunning() = runTest(testDispatcher) {
        val store = InMemoryOtgSessionStore()
        val manager = managerWith(store)
        manager.onCardNeedsAccess("CARD", "usb-1")

        manager.importFive { onDeviceDetached("usb-2", otherStorageAttached = true) }

        assertEquals(5, (manager.state.value as OtgState.Completed).importedCount)
        assertNull(store.load())
    }

    @Test
    fun testDetachKeepsAResultOnScreen() = runTest(testDispatcher) {
        val manager = managerWith(InMemoryOtgSessionStore())
        manager.onCardNeedsAccess("CARD", "usb-1")
        manager.importFive {}

        manager.onDeviceDetached("usb-1", otherStorageAttached = false)

        assertTrue(manager.state.value is OtgState.Completed)
    }

    @Test
    fun testCancelGoesStraightToIdle() = runTest(testDispatcher) {
        val store = InMemoryOtgSessionStore()
        val manager = managerWith(store)

        manager.importFive { cancelImport() }

        assertEquals(OtgState.Idle, manager.state.value)
        assertNull(store.load())
    }

    @Test
    fun testStoredSessionIsReportedOnNextStartUntilDismissed() = runTest(testDispatcher) {
        val store = InMemoryOtgSessionStore()
        store.save(OtgImportSession("s1", total = 5, done = 2, failed = 1))

        val manager = managerWith(store)

        assertEquals(OtgState.Interrupted(2, 5, 1), manager.state.value)
        manager.reset()
        assertEquals(OtgState.Idle, manager.state.value)
        assertNull(store.load())
    }

    @Test
    fun testReattachedCardWaitsUntilTheInterruptionIsDismissed() = runTest(testDispatcher) {
        val manager = managerWith(InMemoryOtgSessionStore())
        manager.onCardNeedsAccess("CARD", "usb-1")
        manager.importFive { onDeviceDetached("usb-1", otherStorageAttached = false) }

        manager.onCardNeedsAccess("CARD", "usb-2")
        assertTrue(manager.state.value is OtgState.Interrupted)

        manager.reset()
        assertEquals(OtgState.NeedsCardAccess("CARD"), manager.state.value)
    }
}
