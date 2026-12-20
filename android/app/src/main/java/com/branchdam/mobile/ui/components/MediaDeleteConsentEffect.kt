package com.branchdam.mobile.ui.components

import android.app.Activity
import android.content.Context
import android.util.Log
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.R
import com.branchdam.mobile.triage.MediaManagement
import com.branchdam.mobile.triage.PendingDeleteConsent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/**
 * Launches the system "allow branchDAM to delete these items?" dialog
 * whenever a ViewModel exposes a [PendingDeleteConsent], and reports the
 * answer back. Launches each request at most once: [onLaunched] claims it
 * (returning false if it was already claimed) so a recomposition, a second
 * screen observing the same ViewModel, or a recreated Activity (whose
 * result is still delivered to this re-registered launcher) does not show
 * it twice.
 */
@Composable
fun MediaDeleteConsentEffect(
    pending: PendingDeleteConsent?,
    onLaunched: (id: Long) -> Boolean,
    onResult: (approved: Boolean) -> Unit,
) {
    val currentOnResult by rememberUpdatedState(onResult)
    val launcher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartIntentSenderForResult(),
    ) { result ->
        currentOnResult(result.resultCode == Activity.RESULT_OK)
    }

    LaunchedEffect(pending?.id) {
        val request = pending ?: return@LaunchedEffect
        if (request.launched || !onLaunched(request.id)) return@LaunchedEffect
        try {
            launcher.launch(IntentSenderRequest.Builder(request.intentSender).build())
        } catch (e: Exception) {
            // ActivityNotFoundException / a cancelled PendingIntent: treat
            // as declined so the caller rolls back instead of waiting.
            Log.w("MediaDeleteConsent", "could not launch delete confirmation", e)
            currentOnResult(false)
        }
    }
}

/**
 * Shows the one-time snackbar offering Android 12+ Media management access
 * after the user approves a system delete dialog while access is not granted.
 */
fun maybeShowManageMediaHint(
    context: Context,
    snackbarHostState: SnackbarHostState,
    scope: CoroutineScope,
    approved: Boolean,
) {
    val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
    if (!MediaManagement.consumeHintIfEligible(prefs, approved) { MediaManagement.canManage(context) }) {
        return
    }
    scope.launch {
        val result = snackbarHostState.showSnackbar(
            message = context.getString(R.string.media_manage_hint_message),
            actionLabel = context.getString(R.string.media_manage_hint_action),
            duration = SnackbarDuration.Long,
        )
        if (result == SnackbarResult.ActionPerformed) {
            MediaManagement.openSettings(context)
        }
    }
}
