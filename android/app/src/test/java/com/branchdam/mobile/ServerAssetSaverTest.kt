package com.branchdam.mobile

import android.net.Uri
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.NewMediaIntake
import com.branchdam.mobile.servergallery.SaveEngine
import com.branchdam.mobile.servergallery.SaveMediaSink
import com.branchdam.mobile.servergallery.SaveRequest
import com.branchdam.mobile.servergallery.SaveResult
import com.branchdam.mobile.servergallery.ServerAssetSaver
import com.branchdam.mobile.triage.LocalFileState
import com.branchdam.mobile.ui.servergallery.parseDownloadProgress
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ServerAssetSaverTest {

    private val nodeUuid = "11111111-2222-3333-4444-555555555555"
    private val blake3 = "a".repeat(64)
    private val uri = Uri.parse("content://media/external/images/media/77")
    private lateinit var cacheDir: File
    private val log = mutableListOf<String>()

    private val request = SaveRequest(nodeUuid, blake3, "IMG_1.jpg", "image/jpeg", 1_700_000_000L)

    @Before
    fun setUp() {
        cacheDir = java.nio.file.Files.createTempDirectory("saver").toFile()
    }

    @After
    fun tearDown() {
        cacheDir.deleteRecursively()
    }

    private inner class FakeEngine : SaveEngine {
        var downloadError: Throwable? = null
        var failRecordCall: Int = -1
        var recordCalls = 0
        var cancelCalls = 0
        val records = mutableListOf<List<Any>>()
        val cancelled = CountDownLatch(1)
        var blockUntilCancelled = false

        override fun download(nodeUuid: String, blake3: String, destPath: String) {
            log += "download"
            if (blockUntilCancelled) {
                File("$destPath.part").writeText("partial")
                cancelled.await(5, TimeUnit.SECONDS)
                throw RuntimeException("branchdam: CONTEXT_CANCELED: canceled")
            }
            downloadError?.let { throw it }
            File(destPath).writeText("bytes")
        }

        override fun cancelDownload() {
            cancelCalls++
            cancelled.countDown()
        }

        override fun record(localId: String, nodeUuid: String, blake3: String, sizeBytes: Long, modifiedUnix: Long) {
            val n = recordCalls++
            log += "record($sizeBytes,$modifiedUnix)"
            if (n == failRecordCall) throw RuntimeException("branchdam: DB_ERROR: boom")
            records += listOf(localId, sizeBytes, modifiedUnix)
        }

        override fun forget(localId: String) {
            log += "forget:$localId"
        }
    }

    private inner class FakeSink : SaveMediaSink {
        var insertResult: Uri? = uri
        var copyOk = true
        var publishOk = true
        var state = LocalFileState(5L, 1_700_000_100L)
        var readAfterPublish = true
        var published = false

        override fun insertPending(request: SaveRequest): Uri? {
            log += "insert"
            return insertResult
        }

        override fun copyInto(uri: Uri, source: File): Boolean {
            log += "copy"
            return copyOk
        }

        override fun publish(uri: Uri): Boolean {
            log += "publish"
            published = publishOk
            return publishOk
        }

        override fun readState(uri: Uri): LocalFileState {
            readAfterPublish = published
            log += "read"
            return state
        }

        override fun delete(uri: Uri) {
            log += "delete"
        }
    }

    private fun saver(engine: SaveEngine, sink: SaveMediaSink) = ServerAssetSaver(engine, sink) { cacheDir }

    @Test
    fun savesInOrderInsertRecordZeroPublishRecordBaseline() {
        val sink = FakeSink()
        val result = saver(FakeEngine(), sink).save(request)

        assertEquals(
            listOf("download", "insert", "copy", "record(0,0)", "publish", "read", "record(5,1700000100)"),
            log,
        )
        assertTrue(sink.readAfterPublish)
        assertEquals(SaveResult.Saved(uri, baselineRecorded = true), result)
        assertFalse("cache file is removed after a save", File(cacheDir, "server_downloads/$nodeUuid").exists())
    }

    @Test
    fun insertFailureDeletesNothingRecordedAndTheTempFile() {
        val sink = FakeSink().apply { insertResult = null }
        val engine = FakeEngine()
        val result = saver(engine, sink).save(request)

        assertEquals(SaveResult.Failed(null, SaveResult.Reason.INSERT), result)
        assertEquals(0, engine.recordCalls)
        assertFalse(File(cacheDir, "server_downloads/$nodeUuid").exists())
    }

    @Test
    fun copyFailureDeletesThePendingRowAndRecordsNothing() {
        val sink = FakeSink().apply { copyOk = false }
        val engine = FakeEngine()
        val result = saver(engine, sink).save(request)

        assertEquals(SaveResult.Failed(null, SaveResult.Reason.COPY), result)
        assertEquals(listOf("download", "insert", "copy", "delete"), log)
        assertEquals(0, engine.recordCalls)
        assertFalse(File(cacheDir, "server_downloads/$nodeUuid").exists())
    }

    @Test
    fun publishFailureDeletesThePendingRowAndForgetsTheRecord() {
        val sink = FakeSink().apply { publishOk = false }
        val result = saver(FakeEngine(), sink).save(request)

        assertEquals(SaveResult.Failed(null, SaveResult.Reason.PUBLISH), result)
        assertEquals(
            listOf("download", "insert", "copy", "record(0,0)", "publish", "delete", "forget:$uri"),
            log,
        )
    }

    @Test
    fun failedBaselineRecordLeavesTheItemSavedWithNoSecondRecord() {
        val engine = FakeEngine().apply { failRecordCall = 1 }
        val result = saver(engine, FakeSink()).save(request)

        assertEquals(SaveResult.Saved(uri, baselineRecorded = false), result)
        assertEquals(2, engine.recordCalls)
        assertEquals(1, engine.records.size) // only the (0,0) record landed
        assertFalse(log.any { it.startsWith("forget") || it == "delete" })
    }

    @Test
    fun unreadableBaselineIsNeverInvented() {
        val sink = FakeSink().apply { state = LocalFileState.UNKNOWN }
        val engine = FakeEngine()
        val result = saver(engine, sink).save(request)

        assertEquals(SaveResult.Saved(uri, baselineRecorded = false), result)
        assertEquals(1, engine.recordCalls)
    }

    @Test
    fun cancelCallsTheCoreAndKeepsThePartFile() {
        val engine = FakeEngine().apply { blockUntilCancelled = true }
        val saver = saver(engine, FakeSink())
        var result: SaveResult? = null
        val t = Thread { result = saver.save(request) }
        t.start()
        while (!File(cacheDir, "server_downloads/$nodeUuid.part").exists()) Thread.sleep(5)
        saver.cancel()
        t.join(5_000)

        assertEquals(1, engine.cancelCalls)
        assertEquals(SaveResult.Cancelled, result)
        assertTrue(File(cacheDir, "server_downloads/$nodeUuid.part").exists())
        assertEquals(listOf("download"), log) // nothing inserted or recorded
    }

    @Test
    fun downloadFailureReportsTheCoreCode() {
        val engine = FakeEngine().apply { downloadError = RuntimeException("branchdam: HASH_MISMATCH: x") }
        val result = saver(engine, FakeSink()).save(request)

        assertEquals(SaveResult.Failed("HASH_MISMATCH", SaveResult.Reason.DOWNLOAD), result)
    }

    @Test
    fun apiLevel28HidesTheAction() {
        assertFalse(ServerAssetSaver.isSupported(28))
        assertTrue(ServerAssetSaver.isSupported(29))
    }

    @Test
    fun aSavedCopyIsKnownToTheIntakeAndStagesNothing() {
        // The fake status map reports the saved URI as COMPLETED, as the core does
        // once BindingRecordDownloadedMedia ran.
        val statuses = mapOf(uri.toString() to "COMPLETED")
        val item = MediaItem(
            id = 77L,
            contentUri = uri.toString(),
            filePath = "/storage/emulated/0/Pictures/branchDAM/IMG_1.jpg",
            displayName = "IMG_1.jpg",
            mimeType = "image/jpeg",
            sizeBytes = 5L,
            dateTakenUnix = 1_700_000_000L,
            isRaw = false,
            dateAddedUnix = 1_700_000_100L,
        )
        val persisted = mutableListOf<MediaItem>()
        val result = NewMediaIntake.commit(
            startCursor = 0L,
            scanned = listOf(item),
            isKnown = { (statuses[it.contentUri] ?: "NOT_ENQUEUED") != "NOT_ENQUEUED" },
            persist = { persisted += it; NewMediaIntake.Outcome.STAGED },
            saveCursor = {},
        )

        assertTrue(persisted.isEmpty())
        assertTrue(result.staged.isEmpty())
        assertTrue(result.enqueued.isEmpty())
    }

    @Test
    fun progressIsReadOnlyForTheDownloadingAsset() {
        assertEquals(10L to 100L, parseDownloadProgress("""{"nodeUuid":"$nodeUuid","bytes":10,"total":100}""", nodeUuid))
        assertEquals(0L to 0L, parseDownloadProgress("""{"nodeUuid":"other","bytes":10,"total":100}""", nodeUuid))
        assertEquals(0L to 0L, parseDownloadProgress("{}", nodeUuid))
    }
}
