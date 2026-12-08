package com.branchdam.mobile.observer

import android.content.SharedPreferences
import com.branchdam.mobile.BranchDamKeys
import org.json.JSONObject

internal object BackupFolderPrefs {
    /**
     * Maps each selected folder to the time it was enabled. A missing preference
     * defaults to Camera, while a stored empty object means no folders.
     */
    fun read(prefs: SharedPreferences): Map<String, Long> {
        val stored = prefs.getString(BranchDamKeys.BACKUP_FOLDERS, null)
            ?: return mapOf("Camera" to Long.MIN_VALUE)
        val folders = JSONObject(stored)
        return folders.keys().asSequence().associateWith(folders::getLong)
    }

    fun setEnabled(prefs: SharedPreferences, folder: String, enabled: Boolean): Set<String> {
        val folders = read(prefs)
        if (enabled == (folder in folders)) return folders.keys
        val updated = if (enabled) folders + (folder to System.currentTimeMillis()) else folders - folder
        prefs.edit().putString(BranchDamKeys.BACKUP_FOLDERS, JSONObject(updated).toString()).apply()
        return updated.keys
    }

    /** A capture is eligible only if its folder was enabled at the time. */
    fun includes(folders: Map<String, Long>, item: MediaItem): Boolean {
        val enabledAt = folders[item.folderName] ?: return false
        return item.dateTakenMillis >= enabledAt
    }
}
