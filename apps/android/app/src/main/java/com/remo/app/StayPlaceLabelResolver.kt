package com.remo.app

import android.content.Context
import android.location.Geocoder
import android.net.ConnectivityManager
import android.os.SystemClock
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import com.google.android.gms.maps.model.LatLng
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.text.Normalizer
import java.util.Locale

private data class CachedPlaceLabel(val label: StayPlaceLabel?, val expiresAt: Long)
private val labelMutex = Mutex()
private val labelCache = object : LinkedHashMap<String, CachedPlaceLabel>(256, 0.75f, true) {
    override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, CachedPlaceLabel>): Boolean = size > 256
}

/** Bumped when failed lookups become worth retrying, so visible rows resolve again. */
internal var placeLabelRevision by mutableIntStateOf(0)
    private set

/** Clears failed lookups so the next display retries them after connectivity returns. */
internal suspend fun invalidatePlaceLabelFailures() {
    labelMutex.withLock {
        labelCache.entries.removeAll { it.value.label == null }
    }
    placeLabelRevision++
}

/** Coordinates this close (~11 m) share a label, like the photo grouping does. */
internal fun placeLabelCacheKey(locale: Locale, latitude: Double, longitude: Double): String =
    "${locale.language}|${String.format(Locale.US, "%.4f,%.4f", latitude, longitude)}"

data class StayPlaceLabel(
    val placeName: String?,
    val address: String?,
) {
    val primary: String get() = placeName ?: address ?: tr("滞在ポイント")

    /**
     * A name to offer when the user names the place: a building or shop. The
     * geocoder also answers with the street or town, which the address repeats.
     */
    val suggestedName: String? get() = placeName?.takeIf { address != null && !address.contains(it) }
}

/** The names the user gave to places, kept current by the home screen. */
object NamedPlaces {
    var places: List<NamedPlace> by androidx.compose.runtime.mutableStateOf(emptyList())

    /** The named place at [coordinate], from any of its anchors. */
    fun at(coordinate: LatLng): NamedPlace? = matchPlace(places, coordinate)?.place
}

/** The label to show for a place: the user's name for it when there is one, over the geocoder's. */
fun StayPlaceLabel?.named(coordinate: LatLng): StayPlaceLabel? {
    val name = NamedPlaces.at(coordinate)?.name ?: return this
    return StayPlaceLabel(name, this?.address ?: this?.placeName)
}

/** Resolve labels locally through the device's configured geocoder. */
@Suppress("DEPRECATION")
suspend fun resolveStayPlaceLabel(context: Context, coordinate: LatLng): StayPlaceLabel? = withContext(Dispatchers.IO) {
    // The geocoder needs the network. Skip the request while offline instead of
    // waiting for a timeout on every visible row.
    if (!context.getSystemService(ConnectivityManager::class.java).isOnline()) return@withContext null
    labelMutex.withLock {
        val key = placeLabelCacheKey(Locale.getDefault(), coordinate.latitude, coordinate.longitude)
        val now = SystemClock.elapsedRealtime()
        labelCache[key]?.takeIf { it.expiresAt > now }?.let { return@withLock it.label }
        val label = lookupStayPlaceLabel(context, coordinate)
        labelCache[key] = CachedPlaceLabel(label, now + if (label == null) 60_000L else 24 * 60 * 60_000L)
        label
    }
}

@Suppress("DEPRECATION")
private fun lookupStayPlaceLabel(context: Context, coordinate: LatLng): StayPlaceLabel? {
    if (!Geocoder.isPresent()) return null
    val address = runCatching {
        Geocoder(context, Locale.getDefault()).getFromLocation(coordinate.latitude, coordinate.longitude, 1)
            ?.firstOrNull()
    }.getOrNull() ?: return null

    val addressLine = displayAddress(address.getAddressLine(0), address.countryName, address.adminArea)
    // Geocoders often return a bare house number ("13") as the feature name;
    // that reads as noise, so fall through to the next meaningful name.
    val placeName = listOf(address.premises, address.featureName, address.thoroughfare, address.subLocality, address.locality)
        .map { it?.let { name -> Normalizer.normalize(name, Normalizer.Form.NFKC).trim() } }
        .firstOrNull { !it.isNullOrEmpty() && !isHouseNumber(it) && it != addressLine }
    // The address line often repeats the building name at its end.
    val shortAddress = placeName?.let { name -> addressLine?.removeSuffix(name)?.trim()?.takeIf(String::isNotEmpty) } ?: addressLine
    return if (placeName == null && shortAddress == null) null else StayPlaceLabel(placeName, shortAddress)
}

private val houseNumberPattern = Regex("^[0-9０-９\\s\\-－−‐ー丁目番地号の]+$")
private val postalCodePattern = Regex("^〒?\\s*[0-9０-９]{3}[-－−]?[0-9０-９]{4}\\s*")

internal fun isHouseNumber(value: String): Boolean = houseNumberPattern.matches(value)

/**
 * Shortens a geocoder address line for display: drops the country, postal code
 * and prefecture, and normalizes full-width digits.
 * "日本、〒100-0005 東京都千代田区丸の内１丁目" → "千代田区丸の内1丁目"
 */
internal fun displayAddress(line: String?, countryName: String?, adminArea: String? = null): String? {
    var value = line?.let { Normalizer.normalize(it, Normalizer.Form.NFKC) }?.trim() ?: return null
    listOfNotNull(countryName, "日本").forEach { country ->
        value = value.removePrefix("$country、").removePrefix("$country, ").removePrefix(country).trim()
    }
    value = value.replace(postalCodePattern, "").trim()
    adminArea?.let { area -> value.removePrefix(Normalizer.normalize(area, Normalizer.Form.NFKC)).trim().takeIf(String::isNotEmpty)?.let { value = it } }
    return value.takeIf(String::isNotEmpty)
}
