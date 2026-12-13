package com.branchdam.mobile.ui.lineage

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.DeleteSweep
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.material3.windowsizeclass.WindowSizeClass
import androidx.compose.material3.windowsizeclass.WindowWidthSizeClass
import androidx.compose.material3.windowsizeclass.calculateWindowSizeClass
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.branchdam.mobile.R
import com.branchdam.mobile.rememberIsPaired
import com.branchdam.mobile.ui.AuditQueueScreen
import com.branchdam.mobile.ui.theme.BranchDamTheme

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LineageScreen(
    windowSizeClass: WindowSizeClass,
    onNavigateToSafeSpace: () -> Unit = {},
    onPairDevice: () -> Unit = {},
    modifier: Modifier = Modifier,
    viewModel: LineageViewModel = viewModel(),
) {
    val paired by rememberIsPaired()
    val candidates by viewModel.candidates.collectAsStateWithLifecycle()
    val isLoading by viewModel.isLoading.collectAsStateWithLifecycle()
    val loadError by viewModel.loadError.collectAsStateWithLifecycle()
    val actionError by viewModel.actionError.collectAsStateWithLifecycle()

    val scrollBehavior = TopAppBarDefaults.pinnedScrollBehavior()

    val isExpanded = windowSizeClass.widthSizeClass == WindowWidthSizeClass.Expanded

    Scaffold(
        topBar = {
            if (!isExpanded) {
                CenterAlignedTopAppBar(
                    title = { Text(stringResource(R.string.lineage_title)) },
                    actions = {
                        IconButton(onClick = { viewModel.loadCandidates() }) {
                            Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.lineage_refresh_candidates))
                        }
                    },
                    scrollBehavior = scrollBehavior
                )
            }
        },
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        modifier = modifier.nestedScroll(scrollBehavior.nestedScrollConnection),
    ) { padding ->
        if (isExpanded) {
            Row(modifier = Modifier.fillMaxSize()) {
                // Left Panel: Title and Actions
                Column(
                    modifier = Modifier
                        .width(300.dp)
                        .fillMaxHeight()
                        .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.3f))
                        .padding(24.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp)
                ) {
                    Text(
                        stringResource(R.string.lineage_title),
                        style = MaterialTheme.typography.headlineMedium,
                        fontWeight = FontWeight.Bold,
                        color = MaterialTheme.colorScheme.onSurface
                    )
                    Text(
                        stringResource(R.string.lineage_subtitle),
                        style = MaterialTheme.typography.bodyLarge,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Spacer(Modifier.weight(1f))
                    Button(
                        onClick = { viewModel.loadCandidates() },
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Icon(Icons.Filled.Refresh, contentDescription = null)
                        Spacer(Modifier.width(8.dp))
                        Text(stringResource(R.string.lineage_refresh_list))
                    }
                    OutlinedButton(
                        onClick = onNavigateToSafeSpace,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Icon(Icons.Filled.DeleteSweep, contentDescription = null)
                        Spacer(Modifier.width(8.dp))
                        Text(stringResource(R.string.lineage_safe_space))
                    }
                }

                // Right Panel: Audit Queue
                Box(modifier = Modifier.weight(1f).padding(padding)) {
                    LineageContent(
                        isLoading = isLoading,
                        loadError = loadError,
                        actionError = actionError,
                        candidates = candidates,
                        onConfirm = viewModel::confirm,
                        onReject = viewModel::reject,
                        paired = paired,
                        onPairDevice = onPairDevice,
                        modifier = Modifier.fillMaxSize()
                    )
                }
            }
        } else {
            LineageContent(
                isLoading = isLoading,
                loadError = loadError,
                actionError = actionError,
                candidates = candidates,
                onConfirm = viewModel::confirm,
                onReject = viewModel::reject,
                paired = paired,
                onPairDevice = onPairDevice,
                modifier = Modifier.padding(padding)
            )
        }
    }
}

@Composable
private fun LineageContent(
    isLoading: Boolean,
    loadError: String?,
    actionError: String?,
    candidates: List<com.branchdam.mobile.ui.AuditCandidate>,
    onConfirm: (com.branchdam.mobile.ui.AuditCandidate) -> Unit,
    onReject: (com.branchdam.mobile.ui.AuditCandidate) -> Unit,
    paired: Boolean,
    onPairDevice: () -> Unit,
    modifier: Modifier = Modifier,
) {
    when {
        isLoading -> {
            Box(
                modifier = modifier.fillMaxSize(),
                contentAlignment = Alignment.Center,
            ) {
                CircularProgressIndicator()
            }
        }
        !paired -> {
            Box(
                modifier = modifier.fillMaxSize().padding(16.dp),
                contentAlignment = Alignment.Center,
            ) {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    Text(
                        stringResource(R.string.unpaired_lineage_body),
                        style = MaterialTheme.typography.titleMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        textAlign = TextAlign.Center,
                    )
                    FilledTonalButton(onClick = onPairDevice) {
                        Text(stringResource(R.string.unpaired_action))
                    }
                }
            }
        }
        loadError != null -> {
            val engineUnavailable = loadError.contains("engine is not open", ignoreCase = true) ||
                loadError.contains("not initialized", ignoreCase = true)
            Box(
                modifier = modifier.fillMaxSize().padding(16.dp),
                contentAlignment = Alignment.Center,
            ) {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    Text(
                        loadError,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.error,
                        textAlign = TextAlign.Center,
                    )
                    if (engineUnavailable) {
                        FilledTonalButton(onClick = onPairDevice) {
                            Text(stringResource(R.string.repair_notification_title))
                        }
                    }
                }
            }
        }
        candidates.isEmpty() -> {
            Box(
                modifier = modifier.fillMaxSize().padding(16.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    stringResource(R.string.lineage_empty),
                    style = MaterialTheme.typography.titleMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                )
            }
        }
        else -> {
            Column(modifier = modifier) {
                if (actionError != null) {
                    Text(
                        actionError,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.error,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                    )
                }
                AuditQueueScreen(
                    candidates = candidates,
                    onConfirm = onConfirm,
                    onReject = onReject,
                    modifier = Modifier.weight(1f),
                )
            }
        }
    }
}

@OptIn(androidx.compose.material3.windowsizeclass.ExperimentalMaterial3WindowSizeClassApi::class)
@Preview(showBackground = true)
@Composable
fun LineageScreenPreview() {
    val context = LocalContext.current
    val activity = context as? android.app.Activity
    val windowSizeClass = if (activity != null) calculateWindowSizeClass(activity) else {
        WindowSizeClass.calculateFromSize(androidx.compose.ui.unit.DpSize(400.dp, 800.dp))
    }
    BranchDamTheme {
        LineageScreen(
            windowSizeClass = windowSizeClass,
            onNavigateToSafeSpace = {}
        )
    }
}
