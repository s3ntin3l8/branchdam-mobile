package com.branchdam.mobile.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.branchdam.mobile.R

@Composable
fun ConnectionActionPrompt(
    message: String,
    onPairDevice: () -> Unit,
    paired: Boolean,
    modifier: Modifier = Modifier,
    outlined: Boolean = false,
    textColor: Color = MaterialTheme.colorScheme.onSurfaceVariant,
) {
    Column(
        modifier = modifier.fillMaxWidth(),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text(
            text = message,
            style = MaterialTheme.typography.bodyMedium,
            color = textColor,
            textAlign = TextAlign.Center,
        )
        val buttonText = stringResource(
            if (paired) R.string.repair_notification_title else R.string.unpaired_action,
        )
        if (outlined) {
            OutlinedButton(
                onClick = onPairDevice,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(buttonText)
            }
        } else {
            FilledTonalButton(onClick = onPairDevice) {
                Text(buttonText)
            }
        }
    }
}
