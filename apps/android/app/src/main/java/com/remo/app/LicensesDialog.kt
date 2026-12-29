package com.remo.app

import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

enum class LicenseKind { OpenSource, BundledAssets }

/** The licenses of what the app ships. */
@Composable
fun LicensesDialog(kind: LicenseKind, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val licenses by produceState<List<License>?>(null, kind) {
        value = withContext(Dispatchers.IO) {
            when (kind) {
                LicenseKind.OpenSource -> Licenses.openSource(context)
                LicenseKind.BundledAssets -> Licenses.bundledAssets(context)
            }
        }
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { DialogTitle(if (kind == LicenseKind.OpenSource) tr("オープンソースライセンス") else tr("同梱アセット")) },
        text = {
            LazyColumn(Modifier.heightIn(max = 480.dp)) {
                if (licenses == null) item { Text(tr("読み込み中…"), style = MaterialTheme.typography.bodySmall) }
                items(licenses.orEmpty()) { license ->
                    HorizontalDivider(color = AppColors.outline)
                    LicenseRow(license)
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(tr("閉じる")) } },
    )
}

@Composable
private fun LicenseRow(license: License) {
    var expanded by rememberSaveable(license.name) { mutableStateOf(false) }
    val uriHandler = LocalUriHandler.current
    Column(
        Modifier
            .fillMaxWidth()
            .clickable(role = Role.Button) { expanded = !expanded }
            .semantics { stateDescription = if (expanded) tr("展開中") else tr("折りたたみ中") }
            .heightIn(min = 48.dp)
            .padding(vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterVertically),
    ) {
        Text(license.name, style = MaterialTheme.typography.bodyMedium, color = AppColors.ink)
        license.license?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary) }
        if (expanded) {
            license.source?.let { source ->
                Text(
                    source,
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.inkSecondary,
                    textDecoration = TextDecoration.Underline,
                    modifier = Modifier.minimumInteractiveComponentSize().clickable(onClickLabel = tr("リンクを開く"), role = Role.Button) { uriHandler.openUri(source) }.padding(vertical = 4.dp),
                )
            }
            Text(license.text, style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary)
        }
    }
}
