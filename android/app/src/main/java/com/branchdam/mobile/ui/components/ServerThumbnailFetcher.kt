package com.branchdam.mobile.ui.components

import coil.ImageLoader
import coil.decode.DataSource
import coil.decode.ImageSource
import coil.fetch.FetchResult
import coil.fetch.Fetcher
import coil.fetch.SourceResult
import coil.key.Keyer
import coil.request.Options
import com.branchdam.mobile.EngineHolder
import java.io.File
import java.io.FileNotFoundException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okio.FileSystem
import okio.Path.Companion.toOkioPath

/**
 * Coil model for a picture the server holds for [nodeUuid] but this phone may
 * not. The request needs the device key, so the bytes come through the Go core
 * ([EngineHolder.fetchServerThumbnail]), not a URL.
 */
data class ServerThumbnail(val nodeUuid: String)

/** Resolves a [ServerThumbnail] to its cached JPEG, fetching it on a miss. */
class ServerThumbnailFetcher(
    private val data: ServerThumbnail,
    private val options: Options,
    private val resolve: (String) -> File?,
) : Fetcher {

    override suspend fun fetch(): FetchResult {
        // Throwing (not null) lets AsyncImage show its error content.
        val file = withContext(Dispatchers.IO) { resolve(data.nodeUuid) }
            ?: throw FileNotFoundException("no server thumbnail for ${data.nodeUuid}")
        return SourceResult(
            source = ImageSource(file.toOkioPath(), FileSystem.SYSTEM),
            mimeType = "image/jpeg",
            dataSource = DataSource.DISK,
        )
    }

    class Factory(
        private val resolve: (String) -> File? = EngineHolder::fetchServerThumbnail,
    ) : Fetcher.Factory<ServerThumbnail> {
        override fun create(data: ServerThumbnail, options: Options, imageLoader: ImageLoader): Fetcher =
            ServerThumbnailFetcher(data, options, resolve)
    }

    class ThumbnailKeyer : Keyer<ServerThumbnail> {
        override fun key(data: ServerThumbnail, options: Options): String = "server-thumb:${data.nodeUuid}"
    }
}
