package com.branchdam.mobile.observer

import android.content.SharedPreferences
import com.branchdam.mobile.BranchDamKeys
import org.json.JSONException
import org.json.JSONObject

internal object BackupFolderPrefs {
    private val defaultFolders = mapOf("Camera" to Long.MIN_VALUE)

    /**
     * Maps each selected folder to the time it was enabled. A missing or
     * unreadable preference defaults to Camera. An empty object means no folders.
     */
    fun read(prefs: SharedPreferences): Map<String, Long> {
        return try {
            val stored = prefs.getString(BranchDamKeys.BACKUP_FOLDERS, null) ?: return defaultFolders
            val folders = JSONObject(stored)
            folders.keys().asSequence().associateWith(folders::getLong)
        } catch (_: JSONException) {
            defaultFolders
        } catch (_: ClassCastException) {
            defaultFolders
        }
    }

    fun setEnabled(prefs: SharedPreferences, folder: String, enabled: Boolean): Set<String> {
        val folders = read(prefs)
        if (enabled == (folder in folders)) return folders.keys
        val updated = if (enabled) folders + (folder to System.currentTimeMillis()) else folders - folder
        prefs.edit().putString(BranchDamKeys.BACKUP_FOLDERS, JSONObject(updated).toString()).apply()
        return updated.keys
    }

    /** Folder membership for both new intake and backfill. */
    fun includes(folders: Set<String>, item: MediaItem): Boolean = item.folderName in folders

    /** A capture is eligible for new intake only if its folder was enabled at the time. */
    fun admitsNewCapture(folders: Map<String, Long>, item: MediaItem): Boolean =
        includes(folders.keys, item) && item.dateTakenMillis >= folders.getValue(item.folderName)
}
