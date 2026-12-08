package com.remo.app

import android.content.Context
import android.provider.Settings

/** Identifies the current boot, or null when the device does not tell: such records are never corrected. */
internal fun bootSession(context: Context): String? =
    runCatching { Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT).toString() }.getOrNull()
