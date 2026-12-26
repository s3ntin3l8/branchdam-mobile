package com.branchdam.mobile.otg

import java.util.Locale

data class OtgMediaCandidate(
    val uri: String,
    val relativePath: String,
    val fileName: String,
    val sizeBytes: Long,
    val lastModifiedUnix: Long,
    val isRaw: Boolean,
    val isVideo: Boolean
) {
    /**
     * The engine's local ID for this card file: its URI plus size and
     * modification time. A reformatted card reuses names like
     * DCIM/100CANON/IMG_0001.CR3 for new shots; folding size and mtime in
     * keeps those from being compared against the old file's hash, while a
     * re-read of the same file that yields different bytes still is.
     */
    val localId: String
        get() = "$uri#$sizeBytes-$lastModifiedUnix"

    companion object {
        private val RAW_EXTENSIONS = setOf(
            "dng", "cr3", "cr2", "arw", "nef", "nrw",
            "orf", "rw2", "pef", "raf", "3fr", "srw"
        )

        private val IMAGE_EXTENSIONS = setOf(
            "jpg", "jpeg", "heic", "heif", "png", "webp", "tif", "tiff", "gif", "bmp"
        )

        private val VIDEO_EXTENSIONS = setOf(
            "mp4", "mov", "m4v", "avi", "mkv", "webm", "wmv", "mts", "m2ts", "ts",
            "3gp", "flv", "mpg", "mpeg", "lrf", "braw", "r3d", "crm", "ari", "mxf"
        )

        /**
         * Files cameras write next to the media (thumbnails, proxies, index
         * and playlist files). Not imported, and not worth telling the user about.
         */
        private val HOUSEKEEPING_EXTENSIONS = setOf(
            "thm", "lrv", "ctg", "bdm", "cpi", "mpl", "dat", "idx"
        )

        fun isHousekeepingFile(fileName: String): Boolean {
            val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            return ext in HOUSEKEEPING_EXTENSIONS
        }

        fun isRawExtension(fileName: String): Boolean {
            val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            return ext in RAW_EXTENSIONS
        }

        fun isVideoExtension(fileName: String): Boolean {
            val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            return ext in VIDEO_EXTENSIONS
        }

        fun isSupportedMedia(fileName: String): Boolean {
            val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            return ext in RAW_EXTENSIONS || ext in IMAGE_EXTENSIONS || ext in VIDEO_EXTENSIONS
        }

        fun formatBytes(bytes: Long): String {
            if (bytes <= 0) return "0 B"
            if (bytes < 1024) return "$bytes B"
            val exp = (Math.log(bytes.toDouble()) / Math.log(1024.0)).toInt()
            val unit = "KMGTPE"[exp - 1]
            return String.format(Locale.US, "%.1f %cB", bytes / Math.pow(1024.0, exp.toDouble()), unit)
        }
    }
}

/**
 * The files a scan found but will not import, so the user does not format
 * a card believing everything on it was copied.
 */
data class OtgOtherFiles(
    val count: Int = 0,
    /** Distinct lowercased extensions, sorted, without the dot. */
    val extensions: List<String> = emptyList()
) {
    /** The extensions as shown to the user, e.g. ".wav, .xyz". */
    val extensionList: String
        get() = extensions.joinToString(", ") { ".$it" }
}

data class OtgScanResult(
    val deviceLabel: String,
    val rootUri: String,
    val candidates: List<OtgMediaCandidate>,
    val totalSizeBytes: Long = candidates.sumOf { it.sizeBytes },
    val rawCount: Int = candidates.count { it.isRaw },
    val videoCount: Int = candidates.count { it.isVideo },
    val jpegCount: Int = candidates.count { !it.isRaw && !it.isVideo },
    val otherFiles: OtgOtherFiles = OtgOtherFiles()
) {
    val totalCount: Int
        get() = candidates.size

    val formattedTotalSize: String
        get() = OtgMediaCandidate.formatBytes(totalSizeBytes)
}
