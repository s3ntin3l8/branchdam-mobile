package com.branchdam.mobile.servergallery

import org.json.JSONObject
import java.time.OffsetDateTime
import java.time.format.DateTimeFormatter
import java.time.format.DateTimeParseException
import java.util.Locale

/**
 * What `BindingGetServerAssetDetail` returns for one server asset: the
 * camera, dimensions and tags the list rows do not carry. A field the server
 * has no value for is "" (strings) or 0 (numbers); [tags] is then empty.
 */
data class ServerAssetDetail(
    val nodeUuid: String = "",
    /** RFC 3339 with the capture offset, e.g. `2025-10-09T08:06:40+02:00`. */
    val capturedAt: String = "",
    val captureTimeSource: String = "",
    val cameraMake: String = "",
    val cameraModel: String = "",
    val lensModel: String = "",
    val width: Int = 0,
    val height: Int = 0,
    val durationMs: Long = 0L,
    val thumbState: String = "",
    val tags: List<String> = emptyList(),
)

/** Parses `BindingGetServerAssetDetail`'s JSON object. */
fun parseServerAssetDetail(json: String?): ServerAssetDetail? {
    if (json.isNullOrBlank()) return null
    val obj = JSONObject(json)
    val tags = obj.optJSONArray("tags")
    return ServerAssetDetail(
        nodeUuid = obj.optString("nodeUuid", ""),
        capturedAt = obj.optString("capturedAt", ""),
        captureTimeSource = obj.optString("captureTimeSource", ""),
        cameraMake = obj.optString("cameraMake", ""),
        cameraModel = obj.optString("cameraModel", ""),
        lensModel = obj.optString("lensModel", ""),
        width = obj.optInt("width", 0),
        height = obj.optInt("height", 0),
        durationMs = obj.optLong("durationMs", 0L),
        thumbState = obj.optString("thumbState", ""),
        tags = buildList {
            if (tags != null) {
                for (i in 0 until tags.length()) {
                    val t = tags.optString(i, "")
                    if (t.isNotBlank()) add(t)
                }
            }
        },
    )
}

/** "4032 × 3024", or null when either side is unknown. */
fun formatDimensions(width: Int, height: Int): String? =
    if (width > 0 && height > 0) "$width × $height" else null

/** "12.2 MP" (one decimal), or null when either side is unknown. */
fun formatMegapixels(width: Int, height: Int): String? =
    if (width > 0 && height > 0) {
        String.format(Locale.US, "%.1f MP", width.toLong() * height / 1_000_000.0)
    } else {
        null
    }

/** "0:12" or "1:02:03" (rounded down to the second), or null for no duration. */
fun formatDuration(durationMs: Long): String? {
    if (durationMs <= 0) return null
    val total = durationMs / 1000
    val h = total / 3600
    val m = (total % 3600) / 60
    val s = total % 60
    return if (h > 0) {
        String.format(Locale.US, "%d:%02d:%02d", h, m, s)
    } else {
        String.format(Locale.US, "%d:%02d", m, s)
    }
}

/** "Canon EOS R5"; the make is dropped when the model already starts with it. */
fun formatCamera(make: String, model: String): String? {
    val mk = make.trim()
    val md = model.trim()
    return when {
        mk.isEmpty() && md.isEmpty() -> null
        mk.isEmpty() -> md
        md.isEmpty() -> mk
        md.startsWith(mk, ignoreCase = true) -> md
        else -> "$mk $md"
    }
}

private val CAPTURED_AT_FORMAT = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ss 'UTC'xxx", Locale.US)

/**
 * The capture time in the offset the server recorded it in (not the phone's
 * zone), e.g. "2025-10-09 08:06:40 UTC+02:00". Null for "" ; an unparsable
 * value is returned as-is rather than hidden.
 */
fun formatCapturedAt(rfc3339: String): String? {
    if (rfc3339.isBlank()) return null
    return try {
        OffsetDateTime.parse(rfc3339).format(CAPTURED_AT_FORMAT)
    } catch (_: DateTimeParseException) {
        rfc3339
    }
}
