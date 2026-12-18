package com.branchdam.mobile.servergallery

import org.json.JSONArray
import org.json.JSONObject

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
    val mimeType: String = "",
    val verified: Boolean = false,
    val tier: String = "",
    /** No local_media_state row matched: this phone never had the asset. */
    val serverOnly: Boolean = false,
)

/**
 * The server's asset list. [truncated] is true when the server holds more
 * than the core's page cap returned, so [assets] is only the newest part.
 */
data class ServerAssetList(
    val assets: List<ServerAsset>,
    val truncated: Boolean = false,
)

/** Parses `BindingListServerAssetsPage`'s `{"truncated":..,"assets":[..]}`. */
fun parseServerAssetList(json: String?): ServerAssetList {
    if (json.isNullOrBlank()) return ServerAssetList(emptyList())
    val obj = JSONObject(json)
    return ServerAssetList(
        assets = parseServerAssetArray(obj.optJSONArray("assets")),
        truncated = obj.optBoolean("truncated", false),
    )
}

/** Parses `BindingListServerAssets`'s JSON array into [ServerAsset] objects. */
fun parseServerAssets(json: String?): List<ServerAsset> {
    if (json.isNullOrBlank()) return emptyList()
    return parseServerAssetArray(JSONArray(json))
}

private fun parseServerAssetArray(array: JSONArray?): List<ServerAsset> {
    if (array == null) return emptyList()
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
            mimeType = obj.optString("mimeType", ""),
            verified = obj.optBoolean("verified", false),
            tier = obj.optString("tier", ""),
            serverOnly = obj.optBoolean("serverOnly", false),
        )
    }
    return out
}
