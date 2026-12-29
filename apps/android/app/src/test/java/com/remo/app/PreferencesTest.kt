package com.remo.app

import android.content.Context
import android.content.res.Configuration
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PreferencesTest {
    private val store = RuntimeEnvironment.getApplication().getSharedPreferences("test", Context.MODE_PRIVATE)

    @Before
    fun start() = Preferences.open(store, File("../../../shared/locales/en.json").readText())

    /** The other tests expect the Japanese texts. */
    @After
    fun restore() {
        store.edit().clear().commit()
        Preferences.open(store, "{}")
    }

    @Test
    fun `keeps the choice on the device`() {
        val choice = DisplaySettings(AppTheme.DARK, AppLanguage.JA)
        Preferences.choose(choice, null)
        Preferences.open(store, "{}")
        assertEquals(choice, Preferences.chosen)
    }

    @Test
    fun `takes over the account's settings and returns what it lacks`() {
        Preferences.choose(DisplaySettings(AppTheme.DARK, AppLanguage.JA), null)
        val missing = Preferences.settle(DisplaySettings(language = AppLanguage.EN), "a")
        assertEquals(DisplaySettings(AppTheme.DARK, AppLanguage.EN), Preferences.chosen)
        assertEquals(DisplaySettings(theme = AppTheme.DARK), missing)
    }

    @Test
    fun `an unsaved choice wins for its account only`() {
        val account = DisplaySettings(AppTheme.LIGHT, AppLanguage.JA)
        val dark = DisplaySettings(theme = AppTheme.DARK)
        Preferences.settle(account, "a")
        Preferences.choose(dark, "a")
        assertEquals(dark, Preferences.settle(account, "a"))
        Preferences.markSaved(dark)
        assertEquals(DisplaySettings(), Preferences.settle(account, "a"))
        assertEquals(AppTheme.LIGHT, Preferences.theme)

        Preferences.choose(dark, "a")
        assertEquals(DisplaySettings(), Preferences.settle(account, "b"))
        assertEquals(AppTheme.LIGHT, Preferences.theme)
    }

    @Test
    fun `translates, formats dates and configures the activity`() {
        Preferences.choose(DisplaySettings(AppTheme.DARK, AppLanguage.EN), null)
        assertEquals("Settings", tr("設定"))
        assertEquals("Tue, Sep 1, 2026", formatDate("2026-09-01"))
        assertEquals(Configuration.UI_MODE_NIGHT_YES, Preferences.configuration().uiMode)
        Preferences.choose(DisplaySettings(language = AppLanguage.JA), null)
        assertEquals("設定", tr("設定"))
        assertEquals("2026年9月1日（火）", formatDate("2026-09-01"))
    }
}
