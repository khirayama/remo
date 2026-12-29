package com.remo.app

import android.content.Context
import android.content.SharedPreferences
import android.content.res.Configuration
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import org.json.JSONObject
import java.util.Locale

enum class AppTheme(val value: String) {
    SYSTEM("system"),
    LIGHT("light"),
    DARK("dark"),
    ;

    val label: String
        get() = when (this) {
            SYSTEM -> tr("システム")
            LIGHT -> tr("ライト")
            DARK -> tr("ダーク")
        }

    companion object {
        fun of(value: String?): AppTheme? = entries.firstOrNull { it.value == value }
    }
}

/** [label] is the language's own name, the same in every language. */
enum class AppLanguage(val value: String, val label: String) {
    JA("ja", "日本語"),
    EN("en", "English"),
    ;

    companion object {
        fun of(value: String?): AppLanguage? = entries.firstOrNull { it.value == value }
    }
}

/** Null until chosen on this device or on another one of the account. */
data class DisplaySettings(val theme: AppTheme? = null, val language: AppLanguage? = null) {
    companion object {
        fun of(value: JSONObject) = DisplaySettings(AppTheme.of(value.optString("theme")), AppLanguage.of(value.optString("language")))
    }
}

/**
 * The theme and the language. They work without an account; while signed in
 * they follow it to its other devices ([AuthViewModel]).
 */
object Preferences {
    var chosen by mutableStateOf(DisplaySettings())
        private set

    /** Moves with every choice and every save, so an older answer from the API is not applied over it. */
    @Volatile
    var revision = 0
        private set

    val theme: AppTheme get() = chosen.theme ?: AppTheme.SYSTEM
    val language: AppLanguage
        get() = chosen.language ?: if (Locale.getDefault().language == "ja") AppLanguage.JA else AppLanguage.EN

    internal var english: Map<String, String> = emptyMap()
        private set
    private var store: SharedPreferences? = null

    private const val THEME = "theme"
    private const val LANGUAGE = "language"
    // These hold the id of the account a choice still has to be saved to.
    private const val UNSAVED_THEME = "theme_unsaved"
    private const val UNSAVED_LANGUAGE = "language_unsaved"

    /** Call before anything is drawn. */
    fun start(context: Context) {
        if (store != null) return
        open(
            context.getSharedPreferences("rem_preferences", Context.MODE_PRIVATE),
            context.assets.open("en.json").bufferedReader().use { it.readText() },
        )
    }

    internal fun open(store: SharedPreferences, english: String) {
        this.store = store
        chosen = DisplaySettings(AppTheme.of(store.getString(THEME, null)), AppLanguage.of(store.getString(LANGUAGE, null)))
        val json = JSONObject(english)
        this.english = json.keys().asSequence().associateWith(json::getString)
    }

    private fun apply(settings: DisplaySettings) {
        chosen = settings
        store?.edit {
            putString(THEME, settings.theme?.value)
            putString(LANGUAGE, settings.language?.value)
        }
    }

    fun choose(choice: DisplaySettings, accountId: String?) {
        revision += 1
        store?.edit {
            if (choice.theme != null) putString(UNSAVED_THEME, accountId)
            if (choice.language != null) putString(UNSAVED_LANGUAGE, accountId)
        }
        apply(DisplaySettings(choice.theme ?: chosen.theme, choice.language ?: chosen.language))
    }

    /**
     * Takes over what the account holds and returns what it lacks: a choice
     * made here before signing in, or one that could not be saved.
     */
    fun settle(account: DisplaySettings, accountId: String): DisplaySettings {
        val missing = DisplaySettings(
            chosen.theme.takeIf { account.theme == null || store?.getString(UNSAVED_THEME, null) == accountId },
            chosen.language.takeIf { account.language == null || store?.getString(UNSAVED_LANGUAGE, null) == accountId },
        )
        apply(DisplaySettings(missing.theme ?: account.theme, missing.language ?: account.language))
        return missing
    }

    fun markSaved(settings: DisplaySettings) {
        revision += 1
        store?.edit {
            if (settings.theme != null) remove(UNSAVED_THEME)
            if (settings.language != null) remove(UNSAVED_LANGUAGE)
        }
    }

    /** What an Activity adds to the device's configuration, so that resources, views and dialogs follow the settings too. */
    fun configuration() = Configuration().apply {
        fontScale = 0f // Not set: the device's stays.
        when (theme) {
            AppTheme.SYSTEM -> Unit
            AppTheme.LIGHT -> uiMode = Configuration.UI_MODE_NIGHT_NO
            AppTheme.DARK -> uiMode = Configuration.UI_MODE_NIGHT_YES
        }
        // Left alone while it follows the device, which also keeps its region.
        chosen.language?.let { setLocale(Locale.forLanguageTag(it.value)) }
    }
}

/**
 * The Japanese text is the key; `shared/locales/en.json` holds the English for
 * every platform. `{0}`, `{1}`… stand for the arguments. A composable that
 * calls this is drawn again when the language changes.
 */
fun tr(text: String, vararg arguments: Any): String {
    val translated = if (Preferences.language == AppLanguage.EN) Preferences.english[text] ?: text else text
    return arguments.foldIndexed(translated) { index, result, argument ->
        result.replace("{$index}", argument.toString())
    }
}
