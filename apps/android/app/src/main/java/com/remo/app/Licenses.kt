package com.remo.app

import android.content.Context
import org.json.JSONArray

/** One notice in Settings, under 「法的情報」. */
data class License(val name: String, val license: String?, val source: String?, val text: String)

object Licenses {
    /** The libraries in the app, as the oss-licenses Gradle plugin lists them. A debug build only has its placeholder. */
    fun openSource(context: Context): List<License> = parseOpenSource(
        metadata = context.resources.openRawResource(R.raw.third_party_license_metadata).use { it.readBytes() }.decodeToString(),
        texts = context.resources.openRawResource(R.raw.third_party_licenses).use { it.readBytes() },
    )

    /** Fonts and icons that are copied into the app (`shared/licenses/manual-licenses.json`). */
    fun bundledAssets(context: Context): List<License> {
        val assets = JSONArray(context.assets.open("manual-licenses.json").use { it.readBytes() }.decodeToString())
        return (0 until assets.length()).map(assets::getJSONObject)
            .map { License(it.getString("name"), it.getString("license"), it.getString("source"), it.getString("text")) }
    }

    /** Each line of [metadata] is `<offset>:<length> <library>`, in bytes of [texts]. */
    internal fun parseOpenSource(metadata: String, texts: ByteArray): List<License> = metadata.lines()
        .filter(String::isNotBlank)
        .map { line ->
            val (range, name) = line.split(' ', limit = 2)
            val (offset, length) = range.split(':').map(String::toInt)
            License(name, license = null, source = null, text = texts.decodeToString(offset, offset + length).trim())
        }
        .sortedBy { it.name.lowercase() }
}
