package com.branchdam.mobile.servergallery

import org.json.JSONArray

/**
 * Data item representing a server-backed media asset parsed from
 * `BindingListServerAssets` JSON (the server's `/api/v1/agent/assets` rows
 * merged with this device's local state).
 */
data class ServerAsset(
    val localId: String = "",
    val nodeUuid: String = "",
    val blake3Hash: String = "",
    val filename: String = "",
    val sizeBytes: Long = 0L,
    val capturedAtUnix: Long = 0L,
    val isOffloaded: Boolean = false,
    val lifecycleState: String = "ACTIVE",
)

/** Parses `BindingListServerAssets`'s JSON array into [ServerAsset] objects. */
fun parseServerAssets(json: String?): List<ServerAsset> {
    if (json.isNullOrBlank()) return emptyList()
    val array = JSONArray(json)
    val out = ArrayList<ServerAsset>(array.length())
    for (i in 0 until array.length()) {
        val obj = array.optJSONObject(i) ?: continue
        out += ServerAsset(
            localId = obj.optString("localId", ""),
            nodeUuid = obj.optString("nodeUuid", ""),
            blake3Hash = obj.optString("blake3Hash", ""),
            filename = obj.optString("filename", ""),
            sizeBytes = obj.optLong("sizeBytes", 0L),
            capturedAtUnix = obj.optLong("capturedAtUnix", 0L),
            isOffloaded = obj.optBoolean("isOffloaded", false),
            lifecycleState = obj.optString("lifecycleState", "ACTIVE"),
        )
    }
    return out
}
