package com.branchdam.mobile

import android.content.Context
import android.content.SharedPreferences
import com.branchdam.mobile.triage.MediaManagement
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.mockito.kotlin.any
import org.mockito.kotlin.eq
import org.mockito.kotlin.mock
import org.mockito.kotlin.never
import org.mockito.kotlin.verify
import org.mockito.kotlin.whenever

/**
 * Unit tests for Android 12+ (API 31) Media management access checks and the
 * one-time hint shown after an approved system delete dialog.
 */
class MediaManagementTest {

    @Test
    fun canManageIsFalseBelowApi31WithoutCallingChecker() {
        val context: Context = mock()
        var called = false
        val result30 = MediaManagement.canManage(context = context, sdkInt = 30) {
            called = true
            true
        }
        val result28 = MediaManagement.canManage(context = context, sdkInt = 28) {
            called = true
            true
        }

        assertFalse(result30)
        assertFalse(result28)
        assertFalse("checker must not be invoked below API 31", called)
    }

    @Test
    fun canManageDelegatesToCheckerOnApi31AndAbove() {
        val context: Context = mock()
        assertTrue(MediaManagement.canManage(context = context, sdkInt = 31) { true })
        assertFalse(MediaManagement.canManage(context = context, sdkInt = 31) { false })
        assertTrue(MediaManagement.canManage(context = context, sdkInt = 35) { true })
    }

    @Test
    fun hintShowsOnceOnApprovedDeleteWithoutAccessAndNeverAgain() {
        var stored = false
        val editor: SharedPreferences.Editor = mock()
        val prefs: SharedPreferences = mock()
        whenever(prefs.getBoolean(eq(BranchDamKeys.MEDIA_MANAGE_HINT_SHOWN), eq(false)))
            .thenAnswer { stored }
        whenever(prefs.edit()).thenReturn(editor)
        whenever(editor.putBoolean(eq(BranchDamKeys.MEDIA_MANAGE_HINT_SHOWN), any()))
            .thenAnswer { invocation ->
                stored = invocation.getArgument(1)
                editor
            }

        assertTrue(
            "first approved delete on API 31+ without access shows the hint",
            MediaManagement.consumeHintIfEligible(prefs, approved = true, sdkInt = 31) { false },
        )
        assertEquals(true, stored)

        assertFalse(
            "hint must never show a second time",
            MediaManagement.consumeHintIfEligible(prefs, approved = true, sdkInt = 31) { false },
        )
    }

    @Test
    fun hintNeverShowsWhenAccessIsAlreadyGranted() {
        val prefs: SharedPreferences = mock()
        whenever(prefs.getBoolean(eq(BranchDamKeys.MEDIA_MANAGE_HINT_SHOWN), eq(false)))
            .thenReturn(false)

        assertFalse(
            MediaManagement.consumeHintIfEligible(prefs, approved = true, sdkInt = 34) { true },
        )
        verify(prefs, never()).edit()
    }

    @Test
    fun hintNeverShowsWhenDeclinedOrBelowApi31() {
        val prefs: SharedPreferences = mock()
        whenever(prefs.getBoolean(eq(BranchDamKeys.MEDIA_MANAGE_HINT_SHOWN), eq(false)))
            .thenReturn(false)

        assertFalse(
            MediaManagement.consumeHintIfEligible(prefs, approved = false, sdkInt = 34) { false },
        )
        assertFalse(
            MediaManagement.consumeHintIfEligible(prefs, approved = true, sdkInt = 30) { false },
        )
        verify(prefs, never()).edit()
    }
}
