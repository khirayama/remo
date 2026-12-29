package com.remo.app

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

data class AuthUiState(
    val initialized: Boolean = false,
    val signedIn: Boolean = false,
    val user: RemoUser? = null,
    val signUp: Boolean = false,
    val email: String = "",
    val password: String = "",
    val isSubmitting: Boolean = false,
    val error: String? = null,
)

class AuthViewModel : ViewModel() {
    private val mutableState = MutableStateFlow(AuthUiState())
    val state = mutableState.asStateFlow()

    init {
        viewModelScope.launch(Dispatchers.IO) {
            val stored = SecureTokenStore.read()
            var clearStoredSession = stored == TokenResult.Missing
            val revision = Preferences.revision
            var account: Account? = null
            val user = when (stored) {
                TokenResult.Missing -> null
                // A transient Keystore failure must not delete a valid token or sign the user out.
                TokenResult.Unavailable -> SecureTokenStore.cachedAccount()
                is TokenResult.Available -> try {
                    ApiClient.account(stored.token).also { account = it }.user
                } catch (error: Exception) {
                    // Only the server rejecting the session signs the user out. Starting
                    // offline (or during an outage) keeps the session and its backup.
                    if (isSessionRejected(error)) {
                        clearStoredSession = true
                        null
                    } else SecureTokenStore.cachedAccount()
                }
            }
            if (clearStoredSession) {
                SecureTokenStore.clear()
                SecureTokenStore.clearAccountId()
            }
            if (user != null) SecureTokenStore.setAccount(user)
            mutableState.update { it.copy(initialized = true, signedIn = user != null, user = user) }
            account?.let { settle(it, revision) }
        }
    }

    /** Reads the account details again. Only the server rejecting the session signs the user out. */
    fun refreshAccount() {
        if (!state.value.signedIn) return
        viewModelScope.launch {
            val revision = Preferences.revision
            val account = try {
                ApiClient.account()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (isSessionRejected(error) && state.value.signedIn) sessionExpired()
                return@launch
            }
            if (state.value.user?.id != account.user.id) return@launch
            withContext(Dispatchers.IO) { SecureTokenStore.setAccount(account.user) }
            mutableState.update { it.copy(user = account.user) }
            settle(account, revision)
        }
    }

    /** Applies at once. Without a connection the account gets the choice the next time its details are read. */
    fun chooseDisplaySettings(choice: DisplaySettings) {
        val accountId = state.value.user?.id
        Preferences.choose(choice, accountId)
        if (accountId != null) viewModelScope.launch { saveDisplaySettings(choice) }
    }

    private suspend fun settle(account: Account, since: Int) {
        val settings = account.settings ?: return
        val missing = withContext(Dispatchers.Main) {
            if (Preferences.revision == since) Preferences.settle(settings, account.user.id) else DisplaySettings()
        }
        if (missing != DisplaySettings()) saveDisplaySettings(missing)
    }

    private suspend fun saveDisplaySettings(settings: DisplaySettings) {
        val revision = Preferences.revision
        try {
            ApiClient.saveSettings(settings)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return
        }
        withContext(Dispatchers.Main) { if (Preferences.revision == revision) Preferences.markSaved(settings) }
    }

    /** Returns an error message, or null once the confirmation mail is on its way. */
    suspend fun changeEmail(newEmail: String, password: String): String? =
        changeAccount { ApiClient.changeEmail(newEmail, password) }

    /** Returns an error message, or null once the password has changed. */
    suspend fun changePassword(currentPassword: String, newPassword: String): String? =
        changeAccount { ApiClient.changePassword(currentPassword, newPassword) }

    private suspend fun changeAccount(change: suspend () -> Unit): String? = try {
        change()
        null
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        if (isSessionRejected(error)) sessionExpired()
        accountChangeErrorMessage(error)
    }

    /** The server no longer accepts the stored session: sign out and ask to log in again. */
    fun sessionExpired() {
        viewModelScope.launch {
            withContext(Dispatchers.IO) { SecureTokenStore.clear() }
            SecureTokenStore.clearAccountId()
            BackupCoordinator.resetSession()
            BackupWorker.cancel(RemoApplication.context)
            mutableState.value = AuthUiState(initialized = true)
        }
    }

    fun setEmail(value: String) = mutableState.update { it.copy(email = value, error = null) }
    fun setPassword(value: String) = mutableState.update { it.copy(password = value, error = null) }
    fun toggleMode() = mutableState.update { it.copy(signUp = !it.signUp, error = null) }

    fun submit() {
        val current = state.value
        // The keyboard's action reaches this while the button is disabled.
        if (current.isSubmitting) return
        if (current.email.isBlank() || current.password.length < 8) {
            mutableState.update { it.copy(error = if (current.email.isBlank()) tr("メールアドレスを入力してください") else tr("パスワードは8文字以上で入力してください")) }
            return
        }
        mutableState.update { it.copy(isSubmitting = true, error = null) }
        viewModelScope.launch {
            val revision = Preferences.revision
            runCatching {
                val token = ApiClient.authenticate(current.email.trim(), current.password, current.signUp)
                withContext(Dispatchers.IO) { SecureTokenStore.set(token) }
                ApiClient.account(token).also { SecureTokenStore.setAccount(it.user) }
            }.onSuccess { account ->
                mutableState.update { it.copy(isSubmitting = false, signedIn = true, user = account.user, password = "") }
                settle(account, revision)
            }.onFailure { error ->
                withContext(Dispatchers.IO) { SecureTokenStore.clear() }
                SecureTokenStore.clearAccountId()
                mutableState.update { it.copy(isSubmitting = false, error = authErrorMessage(error, current.signUp)) }
            }
        }
    }

    /** Returns an error message, or null once the account has been deleted and signed out. */
    suspend fun deleteAccount(password: String): String? {
        val result = runCatching { ApiClient.deleteAccount(password) }
        result.exceptionOrNull()?.let { error ->
            return (error as? ApiException)?.message ?: tr("アカウントを削除できませんでした。通信環境を確認してください")
        }
        BackupCoordinator.forgetAccount(RemoApplication.context)
        withContext(Dispatchers.IO) { SecureTokenStore.clear() }
        SecureTokenStore.clearAccountId()
        BackupWorker.cancel(RemoApplication.context)
        mutableState.value = AuthUiState(initialized = true)
        return null
    }

    fun signOut() {
        viewModelScope.launch {
            ApiClient.signOut()
            withContext(Dispatchers.IO) { SecureTokenStore.clear() }
            SecureTokenStore.clearAccountId()
            BackupCoordinator.resetSession()
            BackupWorker.cancel(RemoApplication.context)
            mutableState.value = AuthUiState(initialized = true)
        }
    }
}

/** True when the API answered that the session token is not valid (as opposed to being unreachable). */
internal fun isSessionRejected(error: Throwable): Boolean = (error as? ApiException)?.statusCode == 401

/** Why the email address or the password was not changed. */
internal fun accountChangeErrorMessage(error: Throwable): String {
    val api = error as? ApiException
    return when {
        isSessionRejected(error) -> tr("ログインの有効期限が切れました。設定からもう一度ログインしてください")
        api?.statusCode == 429 -> tr("試行回数が多すぎます。しばらくしてから再度お試しください")
        api?.code == "invalid_password" -> tr("パスワードが正しくありません")
        api?.code == "same_email" -> tr("現在と同じメールアドレスです")
        api?.code == "invalid_email" -> tr("メールアドレスの形式を確認してください")
        api?.code == "password_too_short" -> tr("パスワードは8文字以上で入力してください")
        else -> tr("変更できませんでした。通信環境を確認してください")
    }
}

/** Maps API and network failures to messages a person can act on. */
internal fun authErrorMessage(error: Throwable, signUp: Boolean): String {
    val api = error as? ApiException
    val code = api?.code?.uppercase()
    return when {
        api == null && error is java.io.IOException -> tr("サーバーに接続できません。通信環境を確認してください")
        // The server may require a confirmed address before the first sign-in.
        code == "MISSING_AUTH_TOKEN" && signUp -> tr("確認メールを送信しました。メール内のリンクを開いてからログインしてください")
        code == "EMAIL_NOT_VERIFIED" -> tr("メールアドレスの確認が必要です。届いた確認メールのリンクを開いてから、もう一度ログインしてください")
        code == "USER_ALREADY_EXISTS" || (signUp && api?.statusCode in setOf(409, 422)) -> tr("このメールアドレスはすでに登録されています")
        code == "INVALID_EMAIL" -> tr("メールアドレスの形式を確認してください")
        code == "PASSWORD_TOO_SHORT" -> tr("パスワードは8文字以上で入力してください")
        code == "INVALID_EMAIL_OR_PASSWORD" || (!signUp && api?.statusCode in setOf(400, 401, 403)) -> tr("メールアドレスまたはパスワードが正しくありません")
        api?.statusCode == 429 -> tr("試行回数が多すぎます。しばらくしてから再度お試しください")
        api != null && api.statusCode >= 500 -> tr("サーバーで問題が発生しました。時間をおいて再度お試しください")
        api != null && api.statusCode == 404 -> tr("サーバーに接続できませんでした（接続先を確認してください）")
        api != null -> if (signUp) tr("登録できませんでした（エラー {0}）", api.statusCode) else tr("ログインできませんでした（エラー {0}）", api.statusCode)
        signUp -> tr("登録できませんでした。時間をおいて再度お試しください")
        else -> tr("ログインできませんでした。時間をおいて再度お試しください")
    }
}
