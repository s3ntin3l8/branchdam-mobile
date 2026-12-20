package com.branchdam.mobile.triage

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.Settings
import androidx.annotation.RequiresApi
import com.branchdam.mobile.BranchDamKeys

/**
 * Helper for Android 12+ (API 31) Media management special app access
 * (`MANAGE_MEDIA`). When granted in system settings,
 * `MediaStore.createDeleteRequest` completes without showing Android's
 * confirmation dialog; branchDAM's own confirmation dialog stays.
 */
object MediaManagement {

    /** Returns true when Media management access is supported (API 31+) and granted. */
    fun canManage(
        context: Context,
        sdkInt: Int = Build.VERSION.SDK_INT,
        checker: () -> Boolean = {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && canManageApi31(context)
        },
    ): Boolean = canManageFor(sdkInt, checker)

    /**
     * Pure decision matching [deleteStrategyFor]: returns false below API 31
     * without calling [checker], and [checker]'s result on API 31+.
     */
    fun canManageFor(sdkInt: Int, checker: () -> Boolean): Boolean =
        sdkInt >= Build.VERSION_CODES.S && checker()

    /**
     * Pure decision for the one-time hint shown after an approved system delete
     * dialog. Returns true at most once: only when [approved] is true, [sdkInt]
     * is API 31+, access is not granted, and the hint has not already been shown.
     */
    fun shouldShowHint(
        approved: Boolean,
        sdkInt: Int,
        alreadyShown: Boolean,
        canManage: () -> Boolean,
    ): Boolean {
        if (!approved || sdkInt < Build.VERSION_CODES.S || alreadyShown) return false
        return !canManage()
    }

    /**
     * Checks whether to show the one-time hint after a system delete result and,
     * if so, records it in [prefs] and returns true.
     */
    fun consumeHintIfEligible(
        prefs: SharedPreferences,
        approved: Boolean,
        sdkInt: Int = Build.VERSION.SDK_INT,
        canManage: () -> Boolean,
    ): Boolean {
        val alreadyShown = prefs.getBoolean(BranchDamKeys.MEDIA_MANAGE_HINT_SHOWN, false)
        if (!shouldShowHint(approved, sdkInt, alreadyShown, canManage)) return false
        prefs.edit().putBoolean(BranchDamKeys.MEDIA_MANAGE_HINT_SHOWN, true).apply()
        return true
    }

    /** Intent opening the system Media management access screen for this app. */
    @RequiresApi(Build.VERSION_CODES.S)
    fun settingsIntent(packageName: String): Intent =
        Intent(
            Settings.ACTION_REQUEST_MANAGE_MEDIA,
            Uri.fromParts("package", packageName, null),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    /** Opens the system Media management settings screen for [context] on API 31+. */
    fun openSettings(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        context.startActivity(settingsIntent(context.packageName))
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private fun canManageApi31(context: Context): Boolean =
        MediaStore.canManageMedia(context)
}
