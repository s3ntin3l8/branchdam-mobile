import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import androidx.arch.core.executor.testing.InstantTaskExecutorRule
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.triage.GalleryDeleteJournal
import com.branchdam.mobile.triage.mediaMayExist
import com.branchdam.mobile.triage.mediaStoreStamp
import com.branchdam.mobile.triage.mediaVolumeName
import com.branchdam.mobile.triage.MediaStoreDeleter
import com.branchdam.mobile.ui.gallery.GalleryBackupStatus
import com.branchdam.mobile.ui.gallery.ServerCollection
import com.branchdam.mobile.ui.gallery.GalleryItem
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import com.branchdam.mobile.service.SyncScheduler
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Before
import org.junit.Rule
import org.mockito.kotlin.anyOrNull
import org.mockito.kotlin.eq
import org.mockito.kotlin.mock
import org.mockito.kotlin.whenever

@OptIn(ExperimentalCoroutinesApi::class)
internal abstract class GalleryViewModelTestSupport {

    @get:Rule
    val instantTaskExecutorRule = InstantTaskExecutorRule()

    internal val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        GalleryViewModel.ioDispatcher = testDispatcher
        GalleryViewModel.defaultDispatcher = testDispatcher

        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val config = Configuration.Builder()
            .setMinimumLoggingLevel(android.util.Log.DEBUG)
            .build()
        WorkManagerTestInitHelper.initializeTestWorkManager(context, config)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        GalleryViewModel.ioDispatcher = Dispatchers.IO
        GalleryViewModel.defaultDispatcher = Dispatchers.Default
        GalleryViewModel.deleterFactory = { MediaStoreDeleter.forContext(it) }
        GalleryViewModel.enqueueMedia = EngineHolder::enqueueMedia
        GalleryViewModel.requestReupload = EngineHolder::requestReupload
        GalleryViewModel.enqueueLineageEvent = EngineHolder::enqueueLineageEvent
        GalleryViewModel.mediaStatusProvider = EngineHolder::getMediaStatus
        GalleryViewModel.isDownloadedCopy = EngineHolder::isDownloadedCopy
        GalleryViewModel.enqueueDeleteEvent = EngineHolder::enqueueDeleteEvent
        GalleryViewModel.forgetDownloadedMedia = EngineHolder::forgetDownloadedMedia
        GalleryViewModel.appScope = null
        GalleryViewModel.triggerImmediateSync = SyncScheduler::triggerImmediateSync
        GalleryViewModel.enqueueItemSuspending = null
        GalleryViewModel.deletedMediaMayExist = ::mediaMayExist
        GalleryViewModel.currentMediaStoreStamp = ::mediaStoreStamp
        GalleryViewModel.deletedMediaVolume = ::mediaVolumeName
        GalleryDeleteJournal.forgetInFlightForTesting()
        galleryPrefs().edit().remove(BranchDamKeys.GALLERY_DELETE_JOURNAL).commit()
        EngineHolder.mockMediaStatusMap.clear()
    }

    internal fun galleryItem(id: Long) = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://images/$id",
            filePath = "/sdcard/DCIM/PXL_$id.jpg", displayName = "PXL_$id.jpg",
            mimeType = "image/jpeg", sizeBytes = 1000L,
            dateTakenUnix = 1000L, isRaw = false
        )
    )

    internal fun contextDeleting(vararg ids: Long): Context {
        val resolver = mock<ContentResolver>()
        for (id in ids) {
            whenever(resolver.delete(eq(Uri.parse("content://images/$id")), anyOrNull(), anyOrNull())).thenReturn(1)
        }
        val ctx = mock<Context>()
        whenever(ctx.contentResolver).thenReturn(resolver)
        return ctx
    }

    internal fun folderItem(id: Long, folder: String) = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://images/$id",
            filePath = "/sdcard/$folder/IMG_$id.jpg", displayName = "IMG_$id.jpg",
            mimeType = "image/jpeg", sizeBytes = 1_000L,
            dateTakenUnix = id, isRaw = false, folderName = folder
        )
    )

    internal fun galleryPrefs() = ApplicationProvider.getApplicationContext<Context>()
        .getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)

    internal fun typedItem(id: Long, folder: String, mime: String = "image/jpeg", isRaw: Boolean = false, name: String = "IMG_$id.jpg") = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://media/$id",
            filePath = "/sdcard/$folder/$name", displayName = name,
            mimeType = mime, sizeBytes = 1_000L,
            dateTakenUnix = id, isRaw = isRaw, folderName = folder
        )
    )

    internal fun statusItem(id: Long, status: String) = typedItem(id, "Camera").let {
        it.copy(backupStatus = status, isOffloaded = status == "OFFLOADED")
    }

    internal suspend fun kotlinx.coroutines.test.TestScope.idsFor(
        vararg statuses: GalleryBackupStatus,
    ): Set<Long> {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.setItemsForTesting(
            listOf(
                statusItem(1L, "NOT_ENQUEUED"),
                statusItem(2L, "PENDING"),
                statusItem(3L, "IN_PROGRESS"),
                statusItem(4L, "FAILED"),
                statusItem(5L, "COMPLETED"),
                statusItem(6L, "OFFLOADED"),
            ),
        )
        statuses.forEach { viewModel.toggleStatus(it) }
        advanceUntilIdle()
        return viewModel.displayedItems.value.map { it.mediaItem.id }.toSet()
    }

    internal fun dayItem(id: Long, takenMillis: Long, addedUnix: Long = 0L) = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://images/$id",
            filePath = "/sdcard/IMG_$id.jpg", displayName = "IMG_$id.jpg",
            mimeType = "image/jpeg", sizeBytes = 1L,
            dateTakenUnix = takenMillis / 1000L, isRaw = false,
            dateTakenMillis = takenMillis, dateAddedUnix = addedUnix,
        )
    )

    internal fun motionPhotoBytes(payload: ByteArray): ByteArray {
        val xmp = "http://ns.google.com/photos/1.0/camera/ GCamera:MicroVideo=\"1\" " +
            "GCamera:MicroVideoOffset=\"${payload.size}\" padding"
        return xmp.toByteArray(Charsets.ISO_8859_1) + ByteArray(2048) { 0x20 } + payload
    }

    internal fun contextWithMockResolver(
        files: Map<Uri, ByteArray>,
    ): Context {
        val app = ApplicationProvider.getApplicationContext<Context>()
        val resolver: ContentResolver = mock()
        for ((uri, bytes) in files) {
            whenever(resolver.query(eq(uri), anyOrNull(), anyOrNull(), anyOrNull(), anyOrNull()))
                .thenAnswer {
                    val cursor: android.database.Cursor = mock()
                    whenever(cursor.moveToFirst()).thenReturn(true)
                    whenever(cursor.getLong(0)).thenReturn(bytes.size.toLong())
                    cursor
                }
            whenever(resolver.openInputStream(eq(uri))).thenAnswer { java.io.ByteArrayInputStream(bytes) }
        }
        val spyContext = org.mockito.Mockito.spy(app)
        whenever(spyContext.contentResolver).thenReturn(resolver)
        whenever(spyContext.applicationContext).thenReturn(spyContext)
        return spyContext
    }

    // ---- Server collections -------------------------------------------------

    internal val berlinZone = java.time.ZoneId.of("Europe/Berlin")

    internal fun berlinMillis(month: Int, day: Int, hour: Int = 12, minute: Int = 0) =
        java.time.LocalDateTime.of(2026, month, day, hour, minute).atZone(berlinZone).toInstant().toEpochMilli()

    internal fun collection(
        from: String = "2026-08-10T00:00:00+02:00",
        to: String = "2026-08-25T00:00:00+02:00",
        id: Long = 7L,
        hasOtherFilters: Boolean = true,
        queryValid: Boolean = true,
    ) = ServerCollection(id, "Lisbon trip", true, from, to, hasOtherFilters, queryValid)

    internal fun statusItem(id: Long, takenMillis: Long, status: String, offloaded: Boolean = false) =
        dayItem(id, takenMillis).copy(backupStatus = status, isOffloaded = offloaded)

    internal suspend fun kotlinx.coroutines.test.TestScope.freshViewModel(): GalleryViewModel {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        return viewModel
    }

    internal fun trashedItem(id: Long, takenMillis: Long, serverState: String) =
        statusItem(id, takenMillis, "COMPLETED").copy(serverState = serverState)

    internal fun collectionFolderItem(id: Long, folder: String, status: String = "NOT_ENQUEUED") =
        statusItem(id, berlinMillis(8, 11), status).let {
            it.copy(primaryMediaItem = it.primaryMediaItem.copy(folderName = folder))
        }
}
