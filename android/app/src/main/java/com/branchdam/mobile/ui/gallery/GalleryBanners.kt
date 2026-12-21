package com.branchdam.mobile.ui.gallery

import android.net.Uri
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.grid.*
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import coil.decode.VideoFrameDecoder
import coil.request.ImageRequest
import com.branchdam.mobile.R
import com.branchdam.mobile.triage.PendingServerTrash
import com.branchdam.mobile.ui.components.*
import com.branchdam.mobile.ui.theme.*

internal const val PENDING_SERVER_TRASH_BANNER_TAG = "pending_server_trash_banner"

internal const val DELETE_PHONE_ONLY_TAG = "delete_phone_only"
internal const val DELETE_ALSO_SERVER_TAG = "delete_also_server"

internal const val PENDING_REMOVALS_BANNER_TAG = "pending_removals_banner"

/** "N photos deleted on phone. Also trash on server?" with Trash on server, Keep on server and Review. */
@Composable
internal fun PendingServerTrashBanner(count: Int, onTrash: () -> Unit, onKeep: () -> Unit, onReview: () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.secondaryContainer,
        modifier = Modifier.fillMaxWidth().testTag(PENDING_SERVER_TRASH_BANNER_TAG),
    ) {
        Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp)) {
            Text(
                text = pluralStringResource(R.plurals.gallery_pending_trash_banner, count, count),
                style = MaterialTheme.typography.bodyMedium,
            )
            Row(horizontalArrangement = Arrangement.End, modifier = Modifier.fillMaxWidth()) {
                TextButton(onClick = onReview) { Text(stringResource(R.string.gallery_pending_trash_review)) }
                TextButton(onClick = onKeep) { Text(stringResource(R.string.gallery_pending_trash_keep)) }
                TextButton(onClick = onTrash) { Text(stringResource(R.string.gallery_pending_trash_trash)) }
            }
        }
    }
}

/**
 * The delete dialog's two actions: "Delete from phone only" always, and
 * "Also move to server trash" only when [offerServerTrash] (a backed-up
 * original exists). Shared by the grid and detail dialogs.
 */
@Composable
internal fun DeleteChoiceButtons(
    enabled: Boolean,
    offerServerTrash: Boolean,
    onPhoneOnly: () -> Unit,
    onAlsoServer: () -> Unit,
) {
    Column(horizontalAlignment = Alignment.End) {
        Button(
            enabled = enabled,
            onClick = onPhoneOnly,
            modifier = Modifier.testTag(DELETE_PHONE_ONLY_TAG),
            colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
        ) {
            Text(stringResource(R.string.gallery_delete_phone_only))
        }
        if (offerServerTrash) {
            Button(
                onClick = onAlsoServer,
                modifier = Modifier.testTag(DELETE_ALSO_SERVER_TAG),
                colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
            ) {
                Text(stringResource(R.string.gallery_delete_also_server))
            }
        }
    }
}

/**
 * The review list: a thumbnail and a trash/keep choice per item. Items start
 * undecided; [onApply] gets the URIs chosen for each scope, and undecided
 * ones stay pending.
 */
@Composable
internal fun PendingServerTrashReviewDialog(
    items: List<PendingServerTrash>,
    onDismiss: () -> Unit,
    onApply: (trash: Set<String>, keep: Set<String>) -> Unit,
) {
    val context = LocalContext.current
    val choices = remember { mutableStateMapOf<String, Boolean>() }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.gallery_pending_trash_review_title)) },
        text = {
            Column {
                Text(
                    stringResource(R.string.gallery_pending_trash_review_hint),
                    style = MaterialTheme.typography.bodySmall,
                )
                Spacer(Modifier.height(8.dp))
                LazyColumn(modifier = Modifier.heightIn(max = 360.dp)) {
                    items(items, key = { it.contentUri }) { item ->
                        val request = remember(item.contentUri) {
                            ImageRequest.Builder(context)
                                .data(Uri.parse(item.contentUri))
                                .size(160, 160)
                                .decoderFactory(VideoFrameDecoder.Factory())
                                .build()
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AsyncImage(
                                model = request,
                                contentDescription = item.displayName,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.size(56.dp),
                            )
                            Text(
                                text = item.displayName,
                                style = MaterialTheme.typography.bodyMedium,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                            )
                            Column {
                                FilterChip(
                                    selected = choices[item.contentUri] == true,
                                    onClick = { choices[item.contentUri] = true },
                                    label = { Text(stringResource(R.string.gallery_pending_trash_item_trash)) },
                                )
                                FilterChip(
                                    selected = choices[item.contentUri] == false,
                                    onClick = { choices[item.contentUri] = false },
                                    label = { Text(stringResource(R.string.gallery_pending_trash_item_keep)) },
                                )
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(
                enabled = choices.isNotEmpty(),
                onClick = {
                    onApply(
                        choices.filterValues { it }.keys.toSet(),
                        choices.filterValues { !it }.keys.toSet(),
                    )
                },
            ) { Text(stringResource(R.string.gallery_pending_trash_apply)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.gallery_removals_cancel)) }
        },
    )
}

/** "Server trashed N photos. Remove from phone?" with Remove (all) and Review (pick per item). */
@Composable
internal fun PendingRemovalsBanner(count: Int, onRemove: () -> Unit, onReview: () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.secondaryContainer,
        modifier = Modifier.fillMaxWidth().testTag(PENDING_REMOVALS_BANNER_TAG),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = pluralStringResource(R.plurals.gallery_removals_banner, count, count),
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.weight(1f),
            )
            TextButton(onClick = onReview) { Text(stringResource(R.string.gallery_removals_review)) }
            TextButton(onClick = onRemove) { Text(stringResource(R.string.gallery_removals_remove)) }
        }
    }
}

/** The review list: a thumbnail and a keep/remove choice per item; everything starts as remove. */
@Composable
internal fun PendingRemovalsReviewDialog(
    items: List<PendingRemovalItem>,
    onDismiss: () -> Unit,
    onConfirm: (Set<Long>) -> Unit,
) {
    val context = LocalContext.current
    val keep = remember { mutableStateListOf<Long>() }
    val removeIds = items.map { it.id }.filter { it !in keep }.toSet()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.gallery_removals_review_title)) },
        text = {
            Column {
                Text(
                    stringResource(R.string.gallery_removals_review_hint),
                    style = MaterialTheme.typography.bodySmall,
                )
                Spacer(Modifier.height(8.dp))
                LazyColumn(modifier = Modifier.heightIn(max = 360.dp)) {
                    items(items, key = { it.id }) { item ->
                        val removing = item.id !in keep
                        val request = remember(item.contentUri) {
                            ImageRequest.Builder(context)
                                .data(Uri.parse(item.contentUri))
                                .size(160, 160)
                                .decoderFactory(VideoFrameDecoder.Factory())
                                .build()
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AsyncImage(
                                model = request,
                                contentDescription = item.fileName,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.size(56.dp),
                            )
                            Text(
                                text = item.fileName,
                                style = MaterialTheme.typography.bodyMedium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f).padding(horizontal = 12.dp),
                            )
                            FilterChip(
                                selected = removing,
                                onClick = { if (removing) keep.add(item.id) else keep.remove(item.id) },
                                label = {
                                    Text(
                                        stringResource(
                                            if (removing) R.string.gallery_removals_item_remove else R.string.gallery_removals_item_keep,
                                        ),
                                    )
                                },
                            )
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(onClick = { onConfirm(removeIds) }) {
                Text(
                    if (removeIds.isEmpty()) {
                        stringResource(R.string.gallery_removals_keep_all)
                    } else {
                        pluralStringResource(R.plurals.gallery_removals_confirm, removeIds.size, removeIds.size)
                    },
                )
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.gallery_removals_cancel)) }
        },
    )
}
