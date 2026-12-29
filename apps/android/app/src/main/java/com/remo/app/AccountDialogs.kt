package com.remo.app

import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.error
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.MailOutline
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

private const val MIN_PASSWORD_LENGTH = 8

/** The server mails a link to the new address; opening it completes the change. [onChange] returns an error message or null. */
@Composable
internal fun EmailChangeDialog(currentEmail: String, onDismiss: () -> Unit, onChange: suspend (String, String) -> String?) {
    var newEmail by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    val address = newEmail.trim()
    AccountChangeDialog(
        icon = Icons.Outlined.MailOutline,
        title = tr("メールアドレスを変更"),
        doneTitle = tr("確認メールを送信しました"),
        doneText = tr("{0} に届いたメールのリンクを開くと、変更が完了します。", address),
        submitLabel = tr("確認メールを送信"),
        canSubmit = address.isNotEmpty() && password.isNotEmpty(),
        onDismiss = onDismiss,
        onSubmit = { onChange(address, password) },
    ) { saving, submit ->
        DialogText(tr("現在のメールアドレス: {0}", currentEmail))
        DialogField(tr("新しいメールアドレス"), newEmail, !saving, KeyboardType.Email) { newEmail = it }
        DialogField(tr("現在のパスワード"), password, !saving, onDone = submit) { password = it }
    }
}

/** Signs out every other device. [onChange] returns an error message or null. */
@Composable
internal fun PasswordChangeDialog(onDismiss: () -> Unit, onChange: suspend (String, String) -> String?) {
    var currentPassword by remember { mutableStateOf("") }
    var newPassword by remember { mutableStateOf("") }
    var confirmation by remember { mutableStateOf("") }
    AccountChangeDialog(
        icon = Icons.Outlined.Lock,
        title = tr("パスワードを変更"),
        doneTitle = tr("パスワードを変更しました"),
        doneText = tr("ほかの端末からはログアウトされます。"),
        submitLabel = tr("変更する"),
        canSubmit = currentPassword.isNotEmpty() && newPassword.length >= MIN_PASSWORD_LENGTH && confirmation == newPassword,
        onDismiss = onDismiss,
        onSubmit = { onChange(currentPassword, newPassword) },
    ) { saving, submit ->
        DialogText(tr("変更すると、ほかの端末からはログアウトされます。"))
        DialogField(tr("現在のパスワード"), currentPassword, !saving) { currentPassword = it }
        DialogField(
            tr("新しいパスワード"), newPassword, !saving,
            problem = if (newPassword.isNotEmpty() && newPassword.length < MIN_PASSWORD_LENGTH) tr("パスワードは8文字以上で入力してください") else null,
        ) { newPassword = it }
        DialogField(
            tr("新しいパスワード（確認）"), confirmation, !saving,
            problem = if (confirmation.isNotEmpty() && confirmation != newPassword) tr("確認用のパスワードが一致しません") else null,
            onDone = submit,
        ) { confirmation = it }
    }
}

/** A form that stays open while the change is being saved, then says what happened. */
@Composable
private fun AccountChangeDialog(
    icon: ImageVector,
    title: String,
    doneTitle: String,
    doneText: String,
    submitLabel: String,
    canSubmit: Boolean,
    onDismiss: () -> Unit,
    onSubmit: suspend () -> String?,
    fields: @Composable (saving: Boolean, submit: () -> Unit) -> Unit,
) {
    val scope = rememberCoroutineScope()
    var saving by remember { mutableStateOf(false) }
    var done by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    fun submit() {
        if (!canSubmit || saving) return
        saving = true
        error = null
        scope.launch {
            error = onSubmit()
            done = error == null
            saving = false
        }
    }
    AlertDialog(
        onDismissRequest = { if (!saving) onDismiss() },
        icon = { Icon(icon, null, tint = AppColors.inkSecondary) },
        title = { DialogTitle(if (done) doneTitle else title, TextAlign.Center) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (done) DialogText(doneText, Modifier.semantics { liveRegion = LiveRegionMode.Polite }) else fields(saving, ::submit)
                error?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = AppColors.danger, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
            }
        },
        confirmButton = {
            if (done) {
                TextButton(onClick = onDismiss) { Text(tr("閉じる")) }
            } else {
                // Stays enabled while saving, which submit() ignores: disabling it would lose the keyboard's place.
                TextButton(
                    enabled = canSubmit,
                    onClick = ::submit,
                ) { Text(if (saving) tr("送信中…") else submitLabel) }
            }
        },
        dismissButton = if (done) null else ({ TextButton(enabled = !saving, onClick = onDismiss) { Text(tr("キャンセル")) } }),
    )
}

@Composable
private fun DialogText(text: String, modifier: Modifier = Modifier) = Text(text, style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary, modifier = modifier)

@Composable
private fun DialogField(
    label: String,
    value: String,
    enabled: Boolean,
    keyboardType: KeyboardType = KeyboardType.Password,
    problem: String? = null,
    /** Set on the last field, where Enter submits; on the others it moves on. */
    onDone: (() -> Unit)? = null,
    onChange: (String) -> Unit,
) {
    OutlinedTextField(
        value = value,
        onValueChange = onChange,
        label = { Text(label) },
        singleLine = true,
        // Not disabled, which would take the focus away.
        readOnly = !enabled,
        isError = problem != null,
        supportingText = problem?.let { { Text(it) } },
        visualTransformation = if (keyboardType == KeyboardType.Password) PasswordVisualTransformation() else VisualTransformation.None,
        keyboardOptions = KeyboardOptions(keyboardType = keyboardType, imeAction = if (onDone != null) ImeAction.Done else ImeAction.Next),
        keyboardActions = KeyboardActions(onDone = { onDone?.invoke() }),
        modifier = Modifier.fillMaxWidth().then(problem?.let { message -> Modifier.semantics { error(message) } } ?: Modifier),
    )
}
