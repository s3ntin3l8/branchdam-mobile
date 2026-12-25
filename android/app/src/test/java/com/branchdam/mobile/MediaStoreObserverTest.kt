package com.branchdam.mobile

import android.Manifest
import android.app.Application
import android.content.ContentResolver
import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import android.database.MatrixCursor
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.observer.BackupFolderPrefs
import com.branchdam.mobile.observer.MediaStoreObserver
import com.branchdam.mobile.service.ImportConfirmationNotifier
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.any
import org.mockito.kotlin.anyOrNull
import org.mockito.kotlin.eq
import org.mockito.kotlin.mock
import org.mockito.kotlin.whenever
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * Tests for MediaStoreObserver structural contract. With
 * isReturnDefaultValues=true in testOptions, the test JVM returns
 * default values (null, 0, false) for Android framework methods
 * instead of throwing RuntimeException. This lets us construct a
 * MediaStoreObserver with a mock Context and verify its public
 * surface.
 *
 * These tests verify the structural contract: the observer is
 * constructable, its public methods exist with the correct
 * signatures, and the singleton is stable.
 *
 * The F plan item "HandlerThread is used; callback is not on main
 * thread" requires Robolectric or instrumentation tests to verify
 * the actual thread affinity. With isReturnDefaultValues=true,
 * HandlerThread() returns a stub and start() is a no-op, so the
 * thread-affinity assertion cannot be made in this unit-test
 * environment. The structural tests here verify that the observer
 * is constructed with the correct parent class and exposes the
 * expected public API; the thread behavior is covered by
 * integration tests on a real device.
 */
class MediaStoreObserverTest {

    /**
     * Creates a mock Context that returns a mock SharedPreferences
     * for the branchdam prefs. The mock SharedPreferences returns
     * 0L for getLong (matching the default timestamp path).
     */
    private fun createContext(): Context {
        val context: Context = mock()
        val prefs: SharedPreferences = mock()
        val editor: SharedPreferences.Editor = mock()
        whenever(prefs.edit()).thenReturn(editor)
        whenever(editor.putLong(org.mockito.kotlin.any(), org.mockito.kotlin.any())).thenReturn(editor)
        whenever(context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)).thenReturn(prefs)
        return context
    }

    @Test
    fun testObserverIsConstructable() {
        val context = createContext()
        val observer = MediaStoreObserver(context)
        assertNotNull(observer)
    }

    @Test
    fun testObserverExtendsContentObserver() {
        val context = createContext()
        val observer: android.database.ContentObserver = MediaStoreObserver(context)
        assertTrue(
            "MediaStoreObserver must extend android.database.ContentObserver",
            observer is MediaStoreObserver
        )
    }

    @Test
    fun testRegisterUnregisterMethodsExist() {
        val observerClass = Class.forName("com.branchdam.mobile.observer.MediaStoreObserver")
        val registerMethod = observerClass.getMethod("register")
        val unregisterMethod = observerClass.getMethod("unregister")
        assertNotNull(registerMethod)
        assertNotNull(unregisterMethod)
    }

    @Test
    fun testObserverUsesDefaultContext() {
        val context = createContext()
        val observer = MediaStoreObserver(context)
        val field = observer.javaClass.getDeclaredField("context")
        field.isAccessible = true
        assertEquals(context, field.get(observer))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class MediaStoreObserverBackupFoldersTest {
    private lateinit var context: Context
    private lateinit var prefs: SharedPreferences
    private lateinit var observer: MediaStoreObserver
    private val rows = mutableListOf<Row>()
    private val enqueued = mutableListOf<String>()

    @Before
    fun setUp() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        WorkManagerTestInitHelper.initializeTestWorkManager(app, Configuration.Builder().build())
        EngineHolder.mockPendingImports.clear()
        EngineHolder.mockMediaStatusMap.clear()
        shadowOf(app).grantPermissions(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)

        val resolver: ContentResolver = mock()
        context = object : ContextWrapper(app) {
            override fun getContentResolver(): ContentResolver = resolver
        }
        prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 0).apply()
        observer = MediaStoreObserver(context, Handler(Looper.getMainLooper()))

        for (uri in listOf(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, MediaStore.Video.Media.EXTERNAL_CONTENT_URI)) {
            whenever(resolver.query(eq(uri), any(), any<Bundle>(), anyOrNull())).thenAnswer { invocation ->
                val minimum = invocation.getArgument<Bundle>(2)
                    .getStringArray("android:query-arg-sql-selection-args")!!.single().toLong()
                MatrixCursor(invocation.getArgument<Array<String>>(1)).apply {
                    val matching = rows.filter { it.uri == uri && it.addedUnix >= minimum }
                    for (row in matching.sortedWith(compareBy<Row>({ it.addedUnix }, { it.id }))) {
                        val values = listOf(
                            row.id, "IMG_${row.id}", "/storage/${row.folder}/IMG_${row.id}",
                            row.mimeType, 100L, row.takenMillis, row.addedUnix, row.folder,
                        )
                        addRow(if (row.isVideo) values else values + 0)
                    }
                }
            }
        }
    }

    @After
    fun tearDown() {
        observer.unregister()
        EngineHolder.mockPendingImports.clear()
        EngineHolder.mockMediaStatusMap.clear()
    }

    @Test
    fun defaultAutoImportQueuesCameraAndAdvancesPastExcludedItems() {
        ImportConfirmationNotifier.setAutoImportEnabled(context, true)
        val excluded = Row(1, "Download", 1000, isVideo = true)
        rows += excluded
        scan()

        assertTrue(enqueued.isEmpty())
        assertTrue(ImportConfirmationNotifier.getPendingItems().isEmpty())
        assertFalse(ImportConfirmationNotifier.isItemSuppressed(excluded.localId))
        assertEquals(1L, prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, 0))

        val camera = Row(2, "Camera", 2000)
        rows += camera
        scan()

        assertEquals(listOf(camera.localId), enqueued)
    }

    @Test
    fun defaultConfirmationOffersOnlyCamera() {
        val camera = Row(1, "Camera", 1000)
        val excluded = Row(2, "Messages", 2000)
        rows += listOf(camera, excluded)
        scan()

        assertTrue(enqueued.isEmpty())
        assertEquals(listOf(camera.localId), ImportConfirmationNotifier.getPendingItems().map { it.localId })
        assertEquals(setOf(camera.localId), ImportConfirmationNotifier.announcedIds(context))
        assertFalse(ImportConfirmationNotifier.isItemSuppressed(excluded.localId))
    }

    @Test
    fun enablingFolderQueuesOverlapAndNewItemsWithoutBackfillingOlderMedia() {
        ImportConfirmationNotifier.setAutoImportEnabled(context, true)
        BackupFolderPrefs.setEnabled(prefs, "Download", true)
        val enabledAt = BackupFolderPrefs.read(prefs).getValue("Download")
        val cursorSec = enabledAt / 1000L
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, cursorSec).commit()
        val tooOld = Row(1, "Download", enabledAt - 200_000_000L, isVideo = true, addedUnix = cursorSec - 200_000L)
        val withinOverlap = Row(2, "Download", enabledAt - 1, isVideo = true, addedUnix = cursorSec - 60L)
        val newer = Row(3, "Download", enabledAt + 1, isVideo = true, addedUnix = cursorSec + 1L)
        rows += listOf(tooOld, withinOverlap, newer)
        scan()

        assertEquals(listOf(withinOverlap.localId, newer.localId), enqueued)
        assertFalse(ImportConfirmationNotifier.isItemSuppressed(tooOld.localId))
    }

    @Test
    fun emptySelectionExcludesCamera() {
        BackupFolderPrefs.setEnabled(prefs, "Camera", false)
        rows += Row(1, "Camera", 1000)
        scan()

        assertTrue(enqueued.isEmpty())
        assertTrue(ImportConfirmationNotifier.getPendingItems().isEmpty())
        assertEquals(1L, prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, 0))
    }

    @Test
    fun selectPhotosAccessKeepsTheCursorsUntilFullAccessReturns() {
        ImportConfirmationNotifier.setAutoImportEnabled(context, true)
        val known = Row(1, "Camera", 0, addedUnix = 100 * DAY)
        rows += known
        scan()

        // "Select photos": one recent and one old item are visible.
        setAccess(images = false, videos = false, selected = true)
        val recent = Row(2, "Camera", 0, addedUnix = 110 * DAY)
        val old = Row(3, "Camera", 0, addedUnix = 50 * DAY)
        rows.clear()
        // The already-queued item stays visible and must not be queued again.
        rows += listOf(known, recent, old)
        enqueued.clear()
        scan()

        assertEquals(listOf(old.localId, recent.localId), enqueued)
        assertEquals(100 * DAY, imagesCursor())
        assertEquals(100 * DAY, videosCursor())

        setAccess(images = true, videos = true, selected = true)
        val hidden = (101L..108L).map { Row(it, "Camera", 0, isVideo = it % 2 == 0L, addedUnix = it * DAY) }
        rows += hidden
        enqueued.clear()
        scan()

        assertEquals(hidden.map { it.localId }, enqueued)
        assertEquals(110 * DAY, imagesCursor())
        assertEquals(110 * DAY, videosCursor())
    }

    @Test
    fun missingVideoPermissionKeepsOnlyTheVideoCursor() {
        ImportConfirmationNotifier.setAutoImportEnabled(context, true)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 100 * DAY).commit()

        setAccess(images = true, videos = false)
        rows += Row(1, "Camera", 0, addedUnix = 110 * DAY)
        scan()

        assertEquals(110 * DAY, imagesCursor())
        assertEquals(100 * DAY, videosCursor())

        setAccess(images = true, videos = true)
        val video = Row(2, "Camera", 0, isVideo = true, addedUnix = 101 * DAY)
        rows += video
        enqueued.clear()
        scan()

        assertEquals(listOf(video.localId), enqueued)
        assertEquals(110 * DAY, videosCursor())
    }

    private fun setAccess(images: Boolean, videos: Boolean, selected: Boolean = false) {
        val shadow = shadowOf(ApplicationProvider.getApplicationContext<Application>())
        mapOf(
            Manifest.permission.READ_MEDIA_IMAGES to images,
            Manifest.permission.READ_MEDIA_VIDEO to videos,
            Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED to selected,
        ).forEach { (permission, granted) ->
            if (granted) shadow.grantPermissions(permission) else shadow.denyPermissions(permission)
        }
    }

    private fun imagesCursor() = prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, -1)

    private fun videosCursor() = prefs.getLong(BranchDamKeys.OBSERVER_VIDEOS_ADDED_CURSOR, -1)

    private fun scan() = runBlocking {
        observer.scanAndEnqueueNewMedia { item ->
            enqueued += item.contentUri
            EngineHolder.mockMediaStatusMap[item.contentUri] = "PENDING"
            1L
        }
    }

    private companion object {
        const val DAY = 86_400L
    }

    private data class Row(
        val id: Long,
        val folder: String,
        val takenMillis: Long,
        val isVideo: Boolean = false,
        val addedUnix: Long = takenMillis / 1000L,
    ) {
        val mimeType get() = if (isVideo) "video/mp4" else "image/jpeg"
        val uri get() = if (isVideo) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val localId get() = "$uri/$id"
    }
}
