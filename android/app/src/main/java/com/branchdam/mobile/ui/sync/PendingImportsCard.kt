package com.branchdam.mobile.ui.sync

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.branchdam.mobile.PendingImport
import com.branchdam.mobile.R
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.ui.components.quantityStringResource

const val PENDING_IMPORTS_CARD_TAG = "sync_pending_imports_card"

/**
 * The photos waiting for an import decision, with the notification's
 * three actions; nothing when there are none. [onAction] gets exactly the
 * rows this card counted.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun PendingImportsCard(
    pending: List<PendingImport>,
    busy: Boolean,
    onAction: (action: String, shown: List<PendingImport>) -> Unit,
) {
    if (pending.isEmpty()) return
    Card(
        modifier = Modifier.fillMaxWidth().testTag(PENDING_IMPORTS_CARD_TAG),
        shape = MaterialTheme.shapes.medium,
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.secondaryContainer),
    ) {
        Column(
            modifier = Modifier.padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                text = quantityStringResource(R.plurals.sync_pending_imports, pending.size, pending.size),
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold,
            )
            Text(
                text = stringResource(R.string.sync_pending_imports_hint),
                style = MaterialTheme.typography.bodySmall,
            )
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(
                    onClick = { onAction(ImportConfirmationNotifier.ACTION_IMPORT_NOW, pending) },
                    enabled = !busy,
                ) { Text(stringResource(R.string.import_notification_import_now)) }
                TextButton(
                    onClick = { onAction(ImportConfirmationNotifier.ACTION_LATER, pending) },
                    enabled = !busy,
                ) { Text(stringResource(R.string.import_notification_later)) }
                TextButton(
                    onClick = { onAction(ImportConfirmationNotifier.ACTION_SKIP, pending) },
                    enabled = !busy,
                ) { Text(stringResource(R.string.import_notification_skip)) }
            }
        }
    }
}
