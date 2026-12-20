package com.branchdam.mobile.observer

import android.content.ContentUris
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log

object MediaScanner {

    private const val TAG = "MediaScanner"
    internal const val DEFAULT_BACKFILL_PAGE_SIZE = 200

    /**
     * The `ContentResolver.QUERY_ARG_*` bundle keys used by the
     * API 26+ `query(uri, projection, bundle, cancellationSignal)`
     * overload. Mirrored as local `const val`s from
     * `ContentResolver`'s public string constants (same values, see
     * AOSP `frameworks/base/core/java/android/content/ContentResolver.java`)
     * so the testable seam `buildQueryBundle` has a single
     * self-contained source of truth and the keys are visible to
     * static analysis. The platform constants are unstable to
     * reference directly across Robolectric API levels, so the
     * string literals are the safer surface.
     */
    private const val QUERY_ARG_SQL_SELECTION = "android:query-arg-sql-selection"
    private const val QUERY_ARG_SQL_SELECTION_ARGS = "android:query-arg-sql-selection-args"
    private const val QUERY_ARG_SQL_SORT_ORDER = "android:query-arg-sql-sort-order"
    private const val QUERY_ARG_LIMIT = "android:query-arg-limit"

    /**
     * The best date a row has: DATE_TAKEN (ms) when set, else DATE_ADDED
     * (s) scaled to ms. Screenshots, downloads and messenger images often
     * have a NULL or 0 DATE_TAKEN.
     */
    private const val EFFECTIVE_DATE_SQL =
        "COALESCE(NULLIF(${MediaStore.MediaColumns.DATE_TAKEN}, 0), ${MediaStore.MediaColumns.DATE_ADDED} * 1000)"

    internal const val RECENT_SORT_ORDER = "$EFFECTIVE_DATE_SQL DESC, ${MediaStore.MediaColumns._ID} DESC"

    /**
     * Filters by the effective date (taken, else added); [minDateTakenUnix] <= 0 means
     * no lower bound, so undated rows are included.
     */
    internal fun recentSelection(minDateTakenUnix: Long): Pair<String, Array<String>> =
        "(CAST(? AS INTEGER) <= 0 OR $EFFECTIVE_DATE_SQL > CAST(? AS INTEGER))" to arrayOf(minDateTakenUnix.toString(), minDateTakenUnix.toString())

    /** `IS_FAVORITE` exists from API 30; older platforms reject an unknown column. */
    internal fun favoriteColumns(sdkInt: Int = Build.VERSION.SDK_INT): Array<String> =
        if (sdkInt >= Build.VERSION_CODES.R) arrayOf(MediaStore.MediaColumns.IS_FAVORITE) else emptyArray()

    /** Newest first by effective date; a [limit] of 0 or less loads every row. */
    fun queryRecentImages(context: Context, minDateTakenUnix: Long = 0, limit: Int = 5000): List<MediaItem> {
        val projection = arrayOf(
            MediaStore.Images.Media._ID,
            MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.DATA,
            MediaStore.Images.Media.MIME_TYPE,
            MediaStore.Images.Media.SIZE,
            MediaStore.Images.Media.DATE_TAKEN,
            MediaStore.Images.Media.DATE_ADDED,
            MediaStore.Images.Media.DATE_MODIFIED,
            MediaStore.Images.Media.BUCKET_DISPLAY_NAME,
            MediaStore.Images.Media.ORIENTATION
        ) + favoriteColumns()

        val (selection, selectionArgs) = recentSelection(minDateTakenUnix)
        val sortOrder = RECENT_SORT_ORDER

        return queryMediaUri(
            context,
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            selectionArgs,
            sortOrder,
            isVideo = false,
            limit = limit
        )
    }

    fun queryRecentVideos(context: Context, minDateTakenUnix: Long = 0, limit: Int = 1000): List<MediaItem> {
        val projection = arrayOf(
            MediaStore.Video.Media._ID,
            MediaStore.Video.Media.DISPLAY_NAME,
            MediaStore.Video.Media.DATA,
            MediaStore.Video.Media.MIME_TYPE,
            MediaStore.Video.Media.SIZE,
            MediaStore.Video.Media.DATE_TAKEN,
            MediaStore.Video.Media.DATE_ADDED,
            MediaStore.Video.Media.DATE_MODIFIED,
            MediaStore.Video.Media.BUCKET_DISPLAY_NAME,
            MediaStore.Video.Media.DURATION,
        ) + favoriteColumns()

        val (selection, selectionArgs) = recentSelection(minDateTakenUnix)
        val sortOrder = RECENT_SORT_ORDER

        return queryMediaUri(
            context,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            selectionArgs,
            sortOrder,
            isVideo = true,
            limit = limit
        )
    }

    private fun addedSinceSelection(
        minDateAddedUnix: Long,
        afterDateAddedUnix: Long?,
        afterId: Long?,
    ): Pair<String, Array<String>> {
        if (afterDateAddedUnix != null && afterId != null) {
            return "(${MediaStore.MediaColumns.DATE_ADDED} > ?) OR (${MediaStore.MediaColumns.DATE_ADDED} = ? AND ${MediaStore.MediaColumns._ID} > ?)" to
                arrayOf(afterDateAddedUnix.toString(), afterDateAddedUnix.toString(), afterId.toString())
        }
        return "${MediaStore.MediaColumns.DATE_ADDED} >= ?" to arrayOf(minDateAddedUnix.toString())
    }

    fun queryImagesAddedSince(
        context: Context,
        minDateAddedUnix: Long = 0,
        limit: Int = 5000,
        afterDateAddedUnix: Long? = null,
        afterId: Long? = null,
    ): List<MediaItem> {
        val projection = arrayOf(
            MediaStore.Images.Media._ID,
            MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.DATA,
            MediaStore.Images.Media.MIME_TYPE,
            MediaStore.Images.Media.SIZE,
            MediaStore.Images.Media.DATE_TAKEN,
            MediaStore.Images.Media.DATE_ADDED,
            MediaStore.Images.Media.BUCKET_DISPLAY_NAME,
            MediaStore.Images.Media.ORIENTATION,
        )

        val (selection, selectionArgs) = addedSinceSelection(minDateAddedUnix, afterDateAddedUnix, afterId)
        val sortOrder = "${MediaStore.Images.Media.DATE_ADDED} ASC, ${MediaStore.Images.Media._ID} ASC"

        return queryMediaUri(
            context,
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            selectionArgs,
            sortOrder,
            isVideo = false,
            limit = limit,
        )
    }

    fun queryVideosAddedSince(
        context: Context,
        minDateAddedUnix: Long = 0,
        limit: Int = 1000,
        afterDateAddedUnix: Long? = null,
        afterId: Long? = null,
    ): List<MediaItem> {
        val projection = arrayOf(
            MediaStore.Video.Media._ID,
            MediaStore.Video.Media.DISPLAY_NAME,
            MediaStore.Video.Media.DATA,
            MediaStore.Video.Media.MIME_TYPE,
            MediaStore.Video.Media.SIZE,
            MediaStore.Video.Media.DATE_TAKEN,
            MediaStore.Video.Media.DATE_ADDED,
            MediaStore.Video.Media.BUCKET_DISPLAY_NAME,
        )

        val (selection, selectionArgs) = addedSinceSelection(minDateAddedUnix, afterDateAddedUnix, afterId)
        val sortOrder = "${MediaStore.Video.Media.DATE_ADDED} ASC, ${MediaStore.Video.Media._ID} ASC"

        return queryMediaUri(
            context,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            selectionArgs,
            sortOrder,
            isVideo = true,
            limit = limit,
        )
    }

    fun queryMaxImageId(context: Context): Long? =
        queryMaxMediaId(context, MediaStore.Images.Media.EXTERNAL_CONTENT_URI)

    fun queryMaxVideoId(context: Context): Long? =
        queryMaxMediaId(context, MediaStore.Video.Media.EXTERNAL_CONTENT_URI)

    private fun queryMaxMediaId(context: Context, uri: Uri): Long? {
        val projection = arrayOf(MediaStore.MediaColumns._ID)
        val bundle = buildQueryBundle("", emptyArray(), "${MediaStore.MediaColumns._ID} DESC", limit = 1)
        val cursor: Cursor = try {
            context.contentResolver.query(uri, projection, bundle, null) ?: run {
                Log.w(TAG, "queryMaxMediaId($uri) returned null cursor")
                return null
            }
        } catch (e: SecurityException) {
            Log.w(TAG, "queryMaxMediaId($uri) denied", e)
            return null
        }
        return cursor.use {
            val idCol = it.getColumnIndex(MediaStore.MediaColumns._ID)
            if (idCol != -1 && it.moveToNext()) it.getLong(idCol) else 0L
        }
    }

    internal fun backfillSelection(
        lastId: Long,
        maxId: Long,
        fromDateUnixSeconds: Long,
    ): Pair<String, Array<String>> {
        val baseSelection = "${MediaStore.MediaColumns._ID} > ? AND ${MediaStore.MediaColumns._ID} <= ?"
        if (fromDateUnixSeconds <= 0L) {
            return baseSelection to arrayOf(lastId.toString(), maxId.toString())
        }
        val fromDateMillis = fromDateUnixSeconds * 1000L
        val dateClause =
            "((${MediaStore.MediaColumns.DATE_TAKEN} IS NOT NULL AND ${MediaStore.MediaColumns.DATE_TAKEN} > 0 AND ${MediaStore.MediaColumns.DATE_TAKEN} >= ?) " +
                "OR ((${MediaStore.MediaColumns.DATE_TAKEN} IS NULL OR ${MediaStore.MediaColumns.DATE_TAKEN} <= 0) AND ${MediaStore.MediaColumns.DATE_ADDED} >= ?))"
        return "$baseSelection AND $dateClause" to arrayOf(
            lastId.toString(),
            maxId.toString(),
            fromDateMillis.toString(),
            fromDateUnixSeconds.toString(),
        )
    }

    fun queryImagesPage(
        context: Context,
        lastId: Long,
        maxId: Long,
        fromDateUnixSeconds: Long = 0L,
        limit: Int = DEFAULT_BACKFILL_PAGE_SIZE,
    ): List<MediaItem>? {
        if (maxId <= 0L || lastId >= maxId) return emptyList()
        val projection = arrayOf(
            MediaStore.Images.Media._ID,
            MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.DATA,
            MediaStore.Images.Media.MIME_TYPE,
            MediaStore.Images.Media.SIZE,
            MediaStore.Images.Media.DATE_TAKEN,
            MediaStore.Images.Media.DATE_ADDED,
            MediaStore.Images.Media.BUCKET_DISPLAY_NAME,
            MediaStore.Images.Media.ORIENTATION,
        )
        val (selection, selectionArgs) = backfillSelection(lastId, maxId, fromDateUnixSeconds)
        return queryMediaUriOrNull(
            context = context,
            uri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            projection = projection,
            selection = selection,
            selectionArgs = selectionArgs,
            sortOrder = "${MediaStore.Images.Media._ID} ASC",
            isVideo = false,
            limit = limit,
        )
    }

    fun queryVideosPage(
        context: Context,
        lastId: Long,
        maxId: Long,
        fromDateUnixSeconds: Long = 0L,
        limit: Int = DEFAULT_BACKFILL_PAGE_SIZE,
    ): List<MediaItem>? {
        if (maxId <= 0L || lastId >= maxId) return emptyList()
        val projection = arrayOf(
            MediaStore.Video.Media._ID,
            MediaStore.Video.Media.DISPLAY_NAME,
            MediaStore.Video.Media.DATA,
            MediaStore.Video.Media.MIME_TYPE,
            MediaStore.Video.Media.SIZE,
            MediaStore.Video.Media.DATE_TAKEN,
            MediaStore.Video.Media.DATE_ADDED,
            MediaStore.Video.Media.BUCKET_DISPLAY_NAME,
        )
        val (selection, selectionArgs) = backfillSelection(lastId, maxId, fromDateUnixSeconds)
        return queryMediaUriOrNull(
            context = context,
            uri = MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            projection = projection,
            selection = selection,
            selectionArgs = selectionArgs,
            sortOrder = "${MediaStore.Video.Media._ID} ASC",
            isVideo = true,
            limit = limit,
        )
    }

    /**
     * Counts eligible items in [selectedFolders] up to [imageMaxId] and [videoMaxId],
     * or returns null if a MediaStore query fails or is denied.
     */
    fun countBackfillItems(
        context: Context,
        imageMaxId: Long,
        videoMaxId: Long,
        fromDateUnixSeconds: Long,
        selectedFolders: Set<String>,
        pageSize: Int = DEFAULT_BACKFILL_PAGE_SIZE,
    ): Int? {
        if (selectedFolders.isEmpty()) return 0
        val images = countCollectionItems(
            context,
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            imageMaxId,
            fromDateUnixSeconds,
            selectedFolders,
            pageSize,
        ) ?: return null
        val videos = countCollectionItems(
            context,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            videoMaxId,
            fromDateUnixSeconds,
            selectedFolders,
            pageSize,
        ) ?: return null
        return images + videos
    }

    private fun countCollectionItems(
        context: Context,
        uri: Uri,
        maxId: Long,
        fromDateUnixSeconds: Long,
        selectedFolders: Set<String>,
        pageSize: Int,
    ): Int? {
        if (maxId <= 0L) return 0
        val projection = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.BUCKET_DISPLAY_NAME,
            MediaStore.MediaColumns.DATA,
        )
        var lastId = 0L
        var total = 0
        while (lastId < maxId) {
            val (selection, selectionArgs) = backfillSelection(lastId, maxId, fromDateUnixSeconds)
            val bundle = buildQueryBundle(
                selection = selection,
                selectionArgs = selectionArgs,
                sortOrder = "${MediaStore.MediaColumns._ID} ASC",
                limit = pageSize,
            )
            val cursor: Cursor = try {
                context.contentResolver.query(uri, projection, bundle, null) ?: run {
                    Log.w(TAG, "countCollectionItems($uri) returned null cursor")
                    return null
                }
            } catch (e: SecurityException) {
                Log.w(TAG, "countCollectionItems($uri) denied", e)
                return null
            }
            var pageCount = 0
            var pageLastId = lastId
            cursor.use {
                val idCol = it.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val bucketCol = it.getColumnIndex(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
                val dataCol = it.getColumnIndex(MediaStore.MediaColumns.DATA)
                while (it.moveToNext() && (pageSize <= 0 || pageCount < pageSize)) {
                    val id = it.getLong(idCol)
                    val bucket = if (bucketCol != -1) it.getString(bucketCol) else null
                    val data = if (dataCol != -1) it.getString(dataCol) ?: "" else ""
                    val folder = extractFolderName(bucket, data)
                    // Build a minimal MediaItem so BackupFolderPrefs.includes is the sole predicate.
                    val folderItem = MediaItem(
                        id = id,
                        contentUri = "",
                        filePath = data,
                        displayName = "",
                        mimeType = "",
                        sizeBytes = 0L,
                        dateTakenUnix = 0L,
                        isRaw = false,
                        folderName = folder,
                    )
                    if (BackupFolderPrefs.includes(selectedFolders, folderItem)) {
                        total++
                    }
                    pageLastId = id
                    pageCount++
                }
            }
            if (pageCount == 0 || pageLastId <= lastId) break
            lastId = pageLastId
        }
        return total
    }

    fun extractFolderName(bucketDisplayName: String?, filePath: String): String {
        if (!bucketDisplayName.isNullOrBlank()) {
            return bucketDisplayName
        }
        if (filePath.isNotBlank()) {
            val parent = if (filePath.contains('/')) {
                filePath.substringBeforeLast('/').substringAfterLast('/')
            } else ""
            if (parent.isNotBlank() && parent != "0" && parent != "emulated") {
                return parent
            }
        }
        return "Camera"
    }

    fun queryAvailableFolders(context: Context): List<String> {
        val folders = mutableSetOf<String>()
        folders.add("Camera")
        val projection = arrayOf(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME, MediaStore.MediaColumns.DATA)
        val bundle = buildQueryBundle("", arrayOf(), "", 2000)

        for (uri in listOf(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, MediaStore.Video.Media.EXTERNAL_CONTENT_URI)) {
            try {
                context.contentResolver.query(uri, projection, bundle, null)?.use { cursor ->
                    val bucketCol = cursor.getColumnIndex(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
                    val dataCol = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                    while (cursor.moveToNext()) {
                        val bucket = if (bucketCol != -1) cursor.getString(bucketCol) else null
                        val data = if (dataCol != -1) cursor.getString(dataCol) ?: "" else ""
                        val folder = extractFolderName(bucket, data)
                        if (folder.isNotBlank()) {
                            folders.add(folder)
                        }
                    }
                }
            } catch (e: SecurityException) {
                Log.w(TAG, "queryAvailableFolders denied", e)
            }
        }
        return folders.sorted()
    }

    private fun queryMediaUri(
        context: Context,
        uri: Uri,
        projection: Array<String>,
        selection: String,
        selectionArgs: Array<String>,
        sortOrder: String,
        isVideo: Boolean,
        limit: Int
    ): List<MediaItem> = queryMediaUriOrNull(
        context = context,
        uri = uri,
        projection = projection,
        selection = selection,
        selectionArgs = selectionArgs,
        sortOrder = sortOrder,
        isVideo = isVideo,
        limit = limit,
    ) ?: emptyList()

    private fun queryMediaUriOrNull(
        context: Context,
        uri: Uri,
        projection: Array<String>,
        selection: String,
        selectionArgs: Array<String>,
        sortOrder: String,
        isVideo: Boolean,
        limit: Int
    ): List<MediaItem>? {
        val items = mutableListOf<MediaItem>()

        val bundle = buildQueryBundle(selection, selectionArgs, sortOrder, limit)

        val cursor: Cursor = try {
            context.contentResolver.query(uri, projection, bundle, null) ?: run {
                Log.w(TAG, "queryMediaUriOrNull($uri) returned null cursor")
                return null
            }
        } catch (e: SecurityException) {
            // Cold-launch permission race: when app starts up before READ_MEDIA_IMAGES permission is granted by the system, query throws SecurityException.
            Log.w(TAG, "queryMediaUriOrNull($uri) denied", e)
            return null
        }

        cursor.use {
            val idColumn = it.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
            val nameColumn = it.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
            val dataColumn = it.getColumnIndex(MediaStore.MediaColumns.DATA)
            val mimeColumn = it.getColumnIndexOrThrow(MediaStore.MediaColumns.MIME_TYPE)
            val sizeColumn = it.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
            val dateColumn = it.getColumnIndexOrThrow(MediaStore.MediaColumns.DATE_TAKEN)
            val dateAddedColumn = it.getColumnIndex(MediaStore.MediaColumns.DATE_ADDED)
            val dateModifiedColumn = it.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
            val bucketColumn = it.getColumnIndex(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME)
            val orientationColumn = it.getColumnIndex(MediaStore.Images.Media.ORIENTATION)
            val durationColumn = if (isVideo) it.getColumnIndex(MediaStore.Video.Media.DURATION) else -1
            val favoriteColumn = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                it.getColumnIndex(MediaStore.MediaColumns.IS_FAVORITE)
            } else -1

            while (it.moveToNext() && (limit <= 0 || items.size < limit)) {
                val id = it.getLong(idColumn)
                val displayName = it.getString(nameColumn) ?: "unknown"
                val filePath = if (dataColumn != -1) it.getString(dataColumn) ?: "" else ""
                val mimeType = it.getString(mimeColumn) ?: if (isVideo) "video/mp4" else "image/jpeg"
                val sizeBytes = it.getLong(sizeColumn)
                val dateTakenMillis = it.getLong(dateColumn)
                val dateAddedUnix = if (dateAddedColumn != -1) it.getLong(dateAddedColumn) else 0L
                val dateModifiedUnix = if (dateModifiedColumn != -1) it.getLong(dateModifiedColumn) else 0L
                val rawBucket = if (bucketColumn != -1) it.getString(bucketColumn) else null
                val folderName = extractFolderName(rawBucket, filePath)
                val orientation = if (orientationColumn != -1) it.getInt(orientationColumn) else 0
                val isFavorite = favoriteColumn != -1 && it.getInt(favoriteColumn) == 1

                val itemUri = ContentUris.withAppendedId(uri, id).toString()
                val isRaw = displayName.endsWith(".dng", ignoreCase = true) || mimeType == "image/x-adobe-dng"

                items.add(
                    MediaItem(
                        id = id,
                        contentUri = itemUri,
                        filePath = filePath,
                        displayName = displayName,
                        mimeType = mimeType,
                        sizeBytes = sizeBytes,
                        dateTakenUnix = dateTakenMillis / 1000L,
                        isRaw = isRaw,
                        folderName = folderName,
                        orientationDegrees = orientation,
                        dateTakenMillis = dateTakenMillis,
                        dateAddedUnix = dateAddedUnix,
                        isFavorite = isFavorite,
                        dateModifiedUnix = dateModifiedUnix,
                        durationMillis = if (durationColumn != -1) it.getLong(durationColumn) else 0L,
                    )
                )
            }
        }
        return items
    }

    /**
     * Builds the `Bundle` of `ContentResolver.QUERY_ARG_*` keys used by
     * the API 26+ `query(uri, projection, bundle, cancellationSignal)`
     * overload. Extracted from [queryMediaUri] so unit tests can
     * exercise the bundle contract (selection, args, sort order,
     * limit) without needing a real `ContentResolver` or Robolectric.
     *
     * The pre-API-34 sortOrder interpolation (`... DESC LIMIT $limit`)
     * silently broke on Android 14+ because the system rejects the
     * legacy `query(uri, projection, selection, selectionArgs,
     * sortOrder)` overload with an `IllegalArgumentException` that
     * surfaced verbatim as the "invalid token limit" red error on
     * Lineage Audit and Gallery. See PR #130.
     *
     * Returns the `Bundle` directly rather than a wrapper data class
     * so the resolver call site is a single allocation. The test seam
     * is the key string literals: any regression that drops the limit
     * out of `QUERY_ARG_LIMIT` and into the sortOrder string surfaces
     * as the "invalid token limit" IAE on a real device.
     */
    internal fun buildQueryBundle(
        selection: String,
        selectionArgs: Array<String>,
        sortOrder: String,
        limit: Int,
    ): android.os.Bundle = android.os.Bundle().apply {
        if (selection.isNotBlank()) {
            putString(QUERY_ARG_SQL_SELECTION, selection)
            if (selectionArgs.isNotEmpty()) {
                putStringArray(QUERY_ARG_SQL_SELECTION_ARGS, selectionArgs)
            }
        }
        if (sortOrder.isNotBlank()) {
            putString(QUERY_ARG_SQL_SORT_ORDER, sortOrder)
        }
        if (limit > 0) {
            putInt(QUERY_ARG_LIMIT, limit)
        }
    }
}
