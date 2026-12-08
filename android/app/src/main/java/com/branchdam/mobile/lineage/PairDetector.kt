package com.branchdam.mobile.lineage

import android.util.Log
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.observer.MediaItem
import kotlin.math.abs

data class LineagePair(
    val masterRaw: MediaItem,
    val derivativeJpeg: MediaItem,
    val confidence: Double = 1.00,
    val resolver: String = "android_camera_pair"
)

object PairDetector {

    private const val TAG = "PairDetector"

    private val STEM_SUFFIX_REGEX = Regex(
        """(\.(RAW(-\d+)?|ORIGINAL|COVER|MP|ACTION|PORTRAIT|NIGHT|BURST\d*|TS(-\d+)*))+$""",
        RegexOption.IGNORE_CASE
    )

    /**
     * Finds companion RAW (DNG) and JPEG pairs from recent media items.
     * Google Pixel and Android flagships shoot companion DNG and JPEG files sharing
     * the timestamp stem (e.g., PXL_20260829_051500.dng & PXL_20260829_051500.jpg)
     * or created within 2 seconds of each other.
     */
    fun findPairs(items: List<MediaItem>): List<LineagePair> {
        val raws = items.filter { it.isDng || it.isRaw }
        val jpegs = items.filter { !it.isDng && !it.isRaw && !it.isVideo }

        val pairs = mutableListOf<LineagePair>()
        val matchedJpegs = mutableSetOf<Long>()

        for (raw in raws) {
            val rawStem = extractStem(raw.displayName)

            // Exact stem match
            val exactMatch = jpegs.firstOrNull { jpeg ->
                !matchedJpegs.contains(jpeg.id) && extractStem(jpeg.displayName) == rawStem
            }

            if (exactMatch != null) {
                pairs.add(LineagePair(masterRaw = raw, derivativeJpeg = exactMatch, confidence = 1.00))
                matchedJpegs.add(exactMatch.id)
                continue
            }

            // Timestamp proximity match (within 2 seconds); skip undated items (dateTakenUnix <= 0)
            val timeMatch = if (raw.dateTakenUnix > 0L) {
                jpegs.firstOrNull { jpeg ->
                    !matchedJpegs.contains(jpeg.id) &&
                        jpeg.dateTakenUnix > 0L &&
                        abs(jpeg.dateTakenUnix - raw.dateTakenUnix) <= 2
                }
            } else {
                null
            }

            if (timeMatch != null) {
                pairs.add(LineagePair(masterRaw = raw, derivativeJpeg = timeMatch, confidence = 0.95))
                matchedJpegs.add(timeMatch.id)
            }
        }

        return pairs
    }

    /**
     * Enqueues the lineage edges the device may send on its own: the exact
     * (1.00) stem-match pairs. A timestamp-proximity pair (0.95) is only a
     * guess and is NOT sent here; it waits in the lineage review screen
     * for the user to confirm or reject it (see [LineageReview]). Returns
     * the number of edges enqueued. An edge the engine refused (it is not
     * open yet) is not counted.
     */
    fun registerPairLineage(pairs: List<LineagePair>): Int {
        var count = 0
        for (pair in pairs) {
            if (!LineageReview.isAutomatic(pair.confidence)) continue
            val eventId = EngineHolder.enqueueLineageEvent(
                parentLocalID = pair.masterRaw.contentUri,
                childLocalID = pair.derivativeJpeg.contentUri,
                relationshipType = "DERIVED_FROM",
                resolver = pair.resolver,
                confidence = pair.confidence
            )
            if (eventId.isEmpty()) {
                // The edge was not recorded (the engine is not open yet):
                // it is neither counted nor silently forgotten.
                Log.w(
                    TAG,
                    "pair lineage not recorded: ${pair.masterRaw.contentUri} -> ${pair.derivativeJpeg.contentUri}"
                )
                continue
            }
            count++
        }
        return count
    }

    internal fun extractStem(filename: String): String {
        val stem = if (filename.contains('.')) filename.substringBeforeLast('.') else filename
        return stem.replace(STEM_SUFFIX_REGEX, "").trim()
    }
}
