package com.remo.app

import android.os.SystemClock
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder

data class RemoUser(val id: String, val email: String, val name: String)

/** `GET /api/v1/me`. [settings] is null from an API that predates them. */
data class Account(val user: RemoUser, val settings: DisplaySettings?)

/** The session token exists but the Keystore is temporarily unreadable; do not treat this as a 401. */
class TokenUnavailableException : Exception(tr("端末の保存領域を一時的に読み取れません。もう一度お試しください"))

data class ApiToken(val id: String, val name: String, val createdAt: Long, val expiresAt: Long? = null, val scope: String = "read") {
    val canWrite: Boolean get() = scope == "write"
}

data class CreatedApiToken(val token: ApiToken, val plainToken: String)

data class SyncCursor(val updatedAt: Long, val id: String) {
    fun token(): String = "$updatedAt|$id"

    companion object {
        fun parse(value: String?): SyncCursor? {
            if (value.isNullOrBlank()) return null
            val separator = value.indexOf('|')
            if (separator <= 0) return null
            val updatedAt = value.substring(0, separator).toLongOrNull() ?: return null
            val id = value.substring(separator + 1).takeIf(String::isNotEmpty) ?: return null
            return updatedAt.takeIf { it >= 0L }?.let { SyncCursor(it, id) }
        }
    }
}

data class SyncPageCursor(val snapshotAt: Long, val updatedAt: Long, val id: String) {
    fun token(): String = "$snapshotAt|$updatedAt|$id"

    companion object {
        fun parse(value: String?): SyncPageCursor? {
            if (value.isNullOrBlank()) return null
            val first = value.indexOf('|')
            val second = value.indexOf('|', first + 1)
            if (first <= 0 || second <= first + 1) return null
            val snapshotAt = value.substring(0, first).toLongOrNull() ?: return null
            val updatedAt = value.substring(first + 1, second).toLongOrNull() ?: return null
            val id = value.substring(second + 1).takeIf(String::isNotEmpty) ?: return null
            return if (snapshotAt >= 0L && updatedAt >= 0L) SyncPageCursor(snapshotAt, updatedAt, id) else null
        }
    }
}

/** One response of the download: the records and deletions to apply and where to continue. */
data class EventPage(
    val events: List<LogEntry>,
    val deletions: List<RemoteDeletion>,
    val cursor: SyncCursor?,
    val nextPage: String?,
    val nextCursorToken: String?,
)

/**
 * An item the server refused while still answering 2xx. [index] is its position
 * in the batch; [id] is null when the server could not read one.
 */
data class BatchRejection(val kind: String, val index: Int, val id: String?, val message: String?)

object ApiClient {
    private val baseUrl = BuildConfig.API_BASE_URL.trimEnd('/')

    /** Told the server time of every response, to anchor the monotonic clock (docs/DEVICE-CLOCK.md). */
    fun interface ServerTimeListener {
        suspend fun onResponse(sentElapsedMs: Long, receivedElapsedMs: Long, serverTimeHeader: String?, dateHeaderMs: Long)
    }

    @Volatile var serverTimeListener: ServerTimeListener? = null

    suspend fun authenticate(email: String, password: String, signUp: Boolean): String = withContext(Dispatchers.IO) {
        val endpoint = if (signUp) "sign-up" else "sign-in"
        val body = JSONObject()
            .put("email", email)
            .put("password", password)
            .put("name", email.substringBefore('@').ifBlank { "Remo user" })
        val response = request("POST", "/api/auth/$endpoint/email", body.toString())
        requireSuccess(response)
        response.headers["set-auth-token"]?.takeIf(String::isNotBlank)
            ?: throw ApiException(
                response.statusCode,
                tr("ログインには成功しましたが、認証トークンを取得できませんでした（set-auth-tokenヘッダーなし）"),
                code = "MISSING_AUTH_TOKEN",
            )
    }

    suspend fun account(token: String? = null): Account = withContext(Dispatchers.IO) {
        val response = request("GET", "/api/v1/me", token = token ?: requireToken())
        requireSuccess(response)
        val user = JSONObject(response.body).getJSONObject("data")
        Account(
            RemoUser(user.getString("id"), user.getString("email"), user.getString("name")),
            user.optJSONObject("settings")?.let(DisplaySettings::of),
        )
    }

    suspend fun signOut() {
        withContext(Dispatchers.IO) {
            // The local sign-out goes ahead regardless. A transient Keystore
            // failure would leave the server session alive, so retry the read
            // briefly before giving up on revoking it.
            var stored = SecureTokenStore.read()
            repeat(2) {
                if (stored == TokenResult.Unavailable) {
                    delay(300)
                    stored = SecureTokenStore.read()
                }
            }
            val token = (stored as? TokenResult.Available)?.token ?: return@withContext
            runCatching { request("POST", "/api/auth/sign-out", "{}", token) }
        }
    }

    /** The server takes up to 500 records per request. */
    const val BATCH_SIZE = 400

    fun compareCursors(first: SyncCursor, second: SyncCursor): Int = when {
        first.updatedAt != second.updatedAt -> first.updatedAt.compareTo(second.updatedAt)
        first.id < second.id -> -1
        first.id > second.id -> 1
        else -> 0
    }

    suspend fun fetchEventHead(token: String?): SyncCursor? = withContext(Dispatchers.IO) {
        val response = request("GET", "/api/v1/events/head", token = token)
        requireSuccess(response)
        val data = JSONObject(response.body).optJSONObject("data") ?: return@withContext null
        val cursor = if (data.isNull("cursor")) null else data.optString("cursor").takeIf(String::isNotBlank)
        SyncCursor.parse(cursor)
    }

    /**
     * One page of the download: everything (paged with [page]) when there is
     * no [cursor], otherwise the changes after it.
     */
    suspend fun fetchEventPage(token: String?, cursor: SyncCursor?, page: String?): EventPage = withContext(Dispatchers.IO) {
        val path = buildString {
            append("/api/v1/events?v=2")
            when {
                page != null -> append("&page=").append(URLEncoder.encode(page, Charsets.UTF_8.name()))
                cursor != null -> append("&cursor=").append(URLEncoder.encode(cursor.token(), Charsets.UTF_8.name()))
            }
        }
        val response = request("GET", path, token = token)
        requireSuccess(response)
        val payload = JSONObject(response.body)
        val values = payload.getJSONArray("data")
        val meta = payload.optJSONObject("meta")
        val deleted = meta?.optJSONArray("deletions")
        fun text(name: String) = meta?.let { if (it.isNull(name)) null else it.optString(name).takeIf(String::isNotBlank) }
        EventPage(
            // One record the client cannot read must not fail the whole page
            // and stall the cursor for every other record.
            events = (0 until values.length()).mapNotNull { index ->
                runCatching { decodeEvent(values.getJSONObject(index)) }.getOrNull()
            },
            // Only records deleted one by one are listed; "delete everything"
            // on another device never removes this device's records.
            deletions = (0 until (deleted?.length() ?: 0)).mapNotNull { index ->
                val item = deleted?.optJSONObject(index) ?: return@mapNotNull null
                val id = item.optString("id").takeIf(String::isNotBlank) ?: return@mapNotNull null
                RemoteDeletion(id, item.optLong("deletedAt"))
            },
            cursor = SyncCursor.parse(text("cursor")),
            nextPage = text("nextPage"),
            nextCursorToken = text("nextCursorToken"),
        )
    }

    internal fun eventPayload(entry: LogEntry): JSONObject = JSONObject()
            .put("id", entry.id)
            .put("startedAt", entry.startedAt)
            .put("latitude", entry.latitude ?: JSONObject.NULL)
            .put("longitude", entry.longitude ?: JSONObject.NULL)
            .put("originalLatitude", entry.originalLatitude ?: JSONObject.NULL)
            .put("originalLongitude", entry.originalLongitude ?: JSONObject.NULL)
            .put("locationSource", entry.locationSource?.wireValue ?: JSONObject.NULL)
            .put("photoLocationAutoPlacementDisabled", entry.photoLocationAutoPlacementDisabled)
            .put("accuracyMeters", entry.accuracyMeters ?: JSONObject.NULL)
            .put("mediaType", entry.mediaType?.wireValue ?: JSONObject.NULL)
            .put("photoCount", entry.photoCount)
            .put("source", entry.source.wireValue)
            .put("updatedAt", entry.updatedAt)
            .apply { entry.deviceStartedAt?.let { put("deviceStartedAt", it) } }

    /**
     * A 2xx response means the server handled the request, but individual
     * records can still be refused as invalid. Those are returned in the list
     * and must not be marked as backed up: one malformed record cannot be sent,
     * and the user has to see that it is not.
     */
    suspend fun pushEvents(entries: List<LogEntry>, token: String? = SecureTokenStore.get()): List<BatchRejection> = withContext(Dispatchers.IO) {
        require(entries.isNotEmpty() && entries.size <= BATCH_SIZE)
        postBatch(JSONObject().put("events", JSONArray().apply { entries.forEach { put(eventPayload(it)) } }), token)
    }

    /**
     * `deletedAt` is this device's clock, the same clock as `updatedAt`, so the
     * server resolves a deletion against edits from other devices. The start
     * time and kind tell the server where the record is stored.
     */
    suspend fun pushDeletions(deletions: List<PendingDeletion>, token: String? = SecureTokenStore.get()): List<BatchRejection> = withContext(Dispatchers.IO) {
        require(deletions.isNotEmpty() && deletions.size <= BATCH_SIZE)
        postBatch(JSONObject().put("deletions", JSONArray().apply {
            deletions.forEach {
                put(JSONObject().put("id", it.id).put("deletedAt", it.deletedAt)
                    .put("startedAt", it.startedAt ?: JSONObject.NULL)
                    .put("source", it.source?.wireValue ?: JSONObject.NULL))
            }
        }), token)
    }

    /** Sleep sessions are keyed by start time; the later end wins on the server, so `updatedAt` is `endedAt`. */
    suspend fun pushSleepSessions(sessions: List<SleepSession>, token: String? = SecureTokenStore.get()) = withContext(Dispatchers.IO) {
        require(sessions.isNotEmpty() && sessions.size <= BATCH_SIZE)
        val body = JSONObject().put("sessions", JSONArray().apply {
            sessions.forEach {
                put(JSONObject().put("id", "sleep:${it.startedAt}").put("startedAt", it.startedAt)
                    .put("endedAt", it.endedAt).put("updatedAt", it.endedAt))
            }
        })
        requireSuccess(request("POST", "/api/v1/sleep/batch", body.toString(), token))
    }

    private suspend fun postBatch(body: JSONObject, token: String?): List<BatchRejection> {
        val response = request("POST", "/api/v1/events/batch", body.toString(), token)
        requireSuccess(response)
        return parseBatchRejections(response.body)
    }

    /** The items of `data.rejected`, empty when the response carries none. */
    internal fun parseBatchRejections(body: String): List<BatchRejection> = runCatching {
        val array = JSONObject(body).optJSONObject("data")?.optJSONArray("rejected") ?: return emptyList()
        (0 until array.length()).mapNotNull { index ->
            val item = array.optJSONObject(index) ?: return@mapNotNull null
            BatchRejection(
                kind = item.optString("kind"),
                index = item.optInt("index", -1),
                // An id the server could not read says nothing about a local record.
                id = if (item.isNull("id")) null else item.optString("id").takeIf(String::isNotBlank),
                message = if (item.isNull("message")) null else item.optString("message").takeIf(String::isNotBlank),
            )
        }
    }.getOrElse { emptyList() }

    suspend fun fetchPlaces(token: String?): List<NamedPlace> = withContext(Dispatchers.IO) {
        val response = request("GET", "/api/v1/places", token = token)
        requireSuccess(response)
        val values = JSONObject(response.body).optJSONArray("data") ?: JSONArray()
        List(values.length()) { index -> decodePlace(values.getJSONObject(index)) }
    }

    suspend fun pushPlaces(places: List<NamedPlace>, token: String?): List<BatchRejection> = withContext(Dispatchers.IO) {
        val body = JSONObject().put("places", JSONArray().apply {
            places.forEach { put(placePayload(it)) }
        })
        val response = request("PUT", "/api/v1/places", body.toString(), token)
        requireSuccess(response)
        // The server can answer 2xx and still refuse items, like /events/batch.
        parseBatchRejections(response.body)
    }

    private fun placePayload(place: NamedPlace): JSONObject = JSONObject()
        .put("id", place.id).put("name", place.name).put("latitude", place.latitude).put("longitude", place.longitude)
        .put("updatedAt", place.updatedAt).put("deleted", place.deleted)
        // An item left out keeps the server's value; an edited place sends all of
        // them, so an empty anchor list removes the anchors added before.
        .apply {
            place.radiusMeters?.let { put("radiusMeters", it) }
            put("anchors", JSONArray().apply {
                place.anchors.forEach { put(JSONObject().put("latitude", it.latitude).put("longitude", it.longitude).put("radiusMeters", it.radiusMeters)) }
            })
            place.mergedInto?.let { put("mergedInto", it) }
        }

    private fun decodePlace(value: JSONObject): NamedPlace {
        val anchors = value.optJSONArray("anchors")?.let { array ->
            List(array.length()) { index ->
                array.getJSONObject(index).let {
                    PlaceAnchor(
                        it.optDouble("latitude", 0.0),
                        it.optDouble("longitude", 0.0),
                        it.optDouble("radiusMeters", DEFAULT_PLACE_RADIUS_METERS).coerceIn(MIN_PLACE_RADIUS_METERS, MAX_PLACE_RADIUS_METERS),
                    )
                }
            }
        }.orEmpty()
        return NamedPlace(
            id = value.getString("id"),
            name = value.optString("name"),
            latitude = value.optDouble("latitude", 0.0),
            longitude = value.optDouble("longitude", 0.0),
            updatedAt = value.optLong("updatedAt"),
            deleted = value.optBoolean("deleted"),
            radiusMeters = if (value.isNull("radiusMeters")) null else value.optDouble("radiusMeters").coerceIn(MIN_PLACE_RADIUS_METERS, MAX_PLACE_RADIUS_METERS),
            anchors = anchors.take(MAX_PLACE_ANCHORS),
            mergedInto = if (value.isNull("mergedInto")) null else value.optString("mergedInto").takeIf(String::isNotBlank),
        )
    }

    /** One page of the correction download: what changed and where to continue. */
    data class CorrectionPage(val corrections: List<TimelineCorrection>, val cursor: Long, val hasMore: Boolean)

    /** The server takes up to 200 corrections per request. */
    const val CORRECTION_BATCH_SIZE = 200

    suspend fun pushCorrections(corrections: List<TimelineCorrection>, token: String?): List<BatchRejection> = withContext(Dispatchers.IO) {
        require(corrections.isNotEmpty() && corrections.size <= CORRECTION_BATCH_SIZE)
        val body = JSONObject().put("corrections", JSONArray().apply {
            corrections.forEach { correction ->
                put(JSONObject()
                    .put("id", correction.id)
                    .put("kind", correction.kind.wireValue)
                    .put("startedAt", correction.startedAt)
                    .put("endedAt", correction.endedAt)
                    .put("createdAt", correction.createdAt)
                    .put("source", correction.source.wireValue)
                    .put("deleted", correction.deleted))
            }
        })
        val response = request("PUT", "/api/v1/corrections", body.toString(), token)
        requireSuccess(response)
        // The server can answer 2xx and still refuse items, like /events/batch.
        parseBatchRejections(response.body)
    }

    /** Writes after [after], in the order they were written; follow up while [CorrectionPage.hasMore]. */
    suspend fun fetchCorrections(after: Long, token: String?): CorrectionPage = withContext(Dispatchers.IO) {
        val response = request("GET", "/api/v1/corrections?after=$after", token = token)
        requireSuccess(response)
        val data = JSONObject(response.body).getJSONObject("data")
        val values = data.optJSONArray("corrections") ?: JSONArray()
        CorrectionPage(
            corrections = (0 until values.length()).mapNotNull { index -> decodeCorrection(values.getJSONObject(index)) },
            cursor = data.optLong("cursor", after),
            hasMore = data.optBoolean("hasMore"),
        )
    }

    fun decodeCorrection(value: JSONObject): TimelineCorrection? {
        val kind = timelineCorrectionKind(value.optString("kind")) ?: return null
        val startedAt = value.optLong("startedAt", Long.MIN_VALUE)
        val parsedEnd = value.optLong("endedAt", Long.MIN_VALUE)
        if (startedAt == Long.MIN_VALUE || parsedEnd == Long.MIN_VALUE) return null
        return TimelineCorrection(
            id = value.optString("id").takeIf(String::isNotBlank) ?: return null,
            kind = kind,
            startedAt = startedAt,
            endedAt = parsedEnd.coerceIn(startedAt, startedAt + MAX_CORRECTION_SPAN_MS),
            createdAt = value.optLong("createdAt", 0L),
            source = correctionSource(value.optString("source")),
            deleted = value.optBoolean("deleted"),
        )
    }

    suspend fun deleteAllData() = withContext(Dispatchers.IO) {
        requireSuccess(request("DELETE", "/api/v1/data", token = requireToken()))
    }

    /** Deletes the account and its cloud backup. The server always requires the current password. */
    suspend fun deleteAccount(password: String) = withContext(Dispatchers.IO) {
        val body = JSONObject().put("password", password).toString()
        val response = request("POST", "/api/v1/account/delete", body, requireToken())
        if (response.statusCode !in 200..299) {
            val code = runCatching { JSONObject(response.body).optJSONObject("error")?.optString("code") }.getOrNull()
            val message = when {
                code == "invalid_password" -> tr("パスワードが正しくありません")
                response.statusCode == 429 -> tr("試行回数が多すぎます。しばらくしてから再度お試しください")
                else -> tr("アカウントを削除できませんでした [HTTP {0}]", response.statusCode)
            }
            throw ApiException(response.statusCode, message, code)
        }
    }

    /** The server mails a link to the new address; opening it completes the change. */
    suspend fun changeEmail(newEmail: String, password: String) =
        changeAccount("email", JSONObject().put("newEmail", newEmail).put("password", password))

    /** Signs out every other device. */
    suspend fun changePassword(currentPassword: String, newPassword: String) =
        changeAccount("password", JSONObject().put("currentPassword", currentPassword).put("newPassword", newPassword))

    private suspend fun changeAccount(path: String, body: JSONObject): Unit = withContext(Dispatchers.IO) {
        requireSuccess(request("POST", "/api/v1/account/$path", body.toString(), requireToken()))
    }

    /** Only the settings that are not null are written. */
    suspend fun saveSettings(settings: DisplaySettings): Unit = withContext(Dispatchers.IO) {
        val body = JSONObject().putOpt("theme", settings.theme?.value).putOpt("language", settings.language?.value)
        requireSuccess(request("PUT", "/api/v1/account/settings", body.toString(), requireToken()))
    }

    /** Tokens for the external API (MCP). The plain token is only returned when it is issued. */
    suspend fun listApiTokens(): List<ApiToken> = withContext(Dispatchers.IO) {
        val response = request("GET", "/api/v1/api-tokens", token = requireToken())
        requireSuccess(response)
        val values = JSONObject(response.body).optJSONArray("data") ?: JSONArray()
        List(values.length()) { decodeApiToken(values.getJSONObject(it)) }
    }

    suspend fun createApiToken(name: String, canWrite: Boolean): CreatedApiToken = withContext(Dispatchers.IO) {
        val response = request("POST", "/api/v1/api-tokens", JSONObject().put("name", name).put("scope", if (canWrite) "write" else "read").toString(), requireToken())
        requireSuccess(response)
        val data = JSONObject(response.body).getJSONObject("data")
        CreatedApiToken(decodeApiToken(data), data.getString("token"))
    }

    suspend fun deleteApiToken(id: String) = withContext(Dispatchers.IO) {
        requireSuccess(request("DELETE", "/api/v1/api-tokens/${URLEncoder.encode(id, Charsets.UTF_8.name())}", token = requireToken()))
    }

    private fun requireToken(): String = when (val stored = SecureTokenStore.read()) {
        is TokenResult.Available -> stored.token
        TokenResult.Missing -> throw ApiException(401, tr("ログインが必要です"), "missing_token")
        TokenResult.Unavailable -> throw TokenUnavailableException()
    }

    private fun decodeApiToken(value: JSONObject) = ApiToken(
        value.getString("id"),
        value.optString("name"),
        value.optLong("createdAt"),
        value.optLong("expiresAt").takeIf { value.has("expiresAt") && !value.isNull("expiresAt") },
        value.optString("scope", "read").ifBlank { "read" },
    )

    internal fun decodeEvent(value: JSONObject): LogEntry {
        val latitude = value.optDouble("latitude").takeUnless(Double::isNaN)
        val longitude = value.optDouble("longitude").takeUnless(Double::isNaN)
        val coordinates = if (hasUsableCoordinates(latitude, longitude)) latitude to longitude else null
        val originalLatitude = value.optDouble("originalLatitude").takeUnless(Double::isNaN)
        val originalLongitude = value.optDouble("originalLongitude").takeUnless(Double::isNaN)
        val originalCoordinates = if (hasUsableCoordinates(originalLatitude, originalLongitude)) originalLatitude to originalLongitude else null
        val accuracyMeters = value.optDouble("accuracyMeters").takeIf { it.isFinite() && it >= 0.0 && it <= 1_000_000.0 }
        val source = eventSource(value.optString("source"))
        return LogEntry(
            id = value.getString("id"),
            startedAt = value.getLong("startedAt"),
            latitude = coordinates?.first,
            longitude = coordinates?.second,
            originalLatitude = originalCoordinates?.first,
            originalLongitude = originalCoordinates?.second,
            locationSource = photoLocationSource(value.optString("locationSource")),
            photoLocationAutoPlacementDisabled = value.optBoolean("photoLocationAutoPlacementDisabled", false),
            accuracyMeters = accuracyMeters,
            mediaType = mediaType(value.optString("mediaType")) ?: if (source == EventSource.PHOTO) MediaType.PHOTO else null,
            photoCount = value.optInt("photoCount", 0).coerceAtLeast(0),
            source = source,
            updatedAt = value.optLong("updatedAt", value.getLong("startedAt")),
            deviceStartedAt = (value.opt("deviceStartedAt") as? Number)?.toLong(),
        )
    }

    private suspend fun request(method: String, path: String, body: String? = null, token: String? = null): Response {
        val connection = (URL(baseUrl + path).openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = 15_000
            readTimeout = 30_000
            useCaches = false
            // A redirect would carry the bearer token to another URL.
            instanceFollowRedirects = false
            setRequestProperty("Accept", "application/json")
            // The language of the mails the request may send.
            setRequestProperty("Accept-Language", Preferences.language.value)
            if (!token.isNullOrBlank()) setRequestProperty("Authorization", "Bearer $token")
            if (body != null) {
                doOutput = true
                setRequestProperty("Content-Type", "application/json")
            }
        }
        return try {
            // Connecting first keeps the handshake out of the timed round trip.
            connection.connect()
            val sentAt = SystemClock.elapsedRealtime()
            if (body != null) connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            connection.responseCode
            val receivedAt = SystemClock.elapsedRealtime()
            serverTimeListener?.onResponse(sentAt, receivedAt, connection.getHeaderField("X-Remo-Server-Time"), connection.getHeaderFieldDate("Date", 0L))
            Response(
                statusCode = connection.responseCode,
                body = (if (connection.responseCode in 200..299) connection.inputStream else connection.errorStream)
                    ?.bufferedReader()?.use { it.readText() }.orEmpty(),
                headers = connection.headerFields.entries
                    .filter { it.key != null }
                    .associate { (name, values) -> name!!.lowercase() to values.firstOrNull() }
            )
        } finally {
            connection.disconnect()
        }
    }

    private fun requireSuccess(response: Response) {
        if (response.statusCode !in 200..299) {
            throw ApiException(response.statusCode, "${errorMessage(response.body)} [HTTP ${response.statusCode}]", errorCode(response.body))
        }
    }

    private fun errorMessage(body: String): String = runCatching {
        val payload = JSONObject(body)
        val error = payload.optJSONObject("error")
        val message = error?.optString("message")?.takeIf(String::isNotBlank)
            ?: payload.optString("message").takeIf(String::isNotBlank)
            ?: tr("通信に失敗しました")
        val code = error?.optString("code")?.takeIf(String::isNotBlank)
            ?: payload.optString("code").takeIf(String::isNotBlank)
        if (code == null) message else "$message ($code)"
    }.getOrElse { tr("通信に失敗しました（APIレスポンスを解析できませんでした）") }

    internal fun errorCode(body: String): String? = runCatching {
        val payload = JSONObject(body)
        payload.optJSONObject("error")?.optString("code")?.takeIf(String::isNotBlank)
            ?: payload.optString("code").takeIf(String::isNotBlank)
    }.getOrNull()

    private data class Response(
        val statusCode: Int,
        val body: String,
        val headers: Map<String, String?>,
    )
}

class ApiException(
    val statusCode: Int,
    override val message: String,
    val code: String? = null,
) : Exception(message) {
    /** The account is full for the kind of data that was sent; the server is working. */
    val isStorageLimit: Boolean get() = statusCode == 507 && code == "storage_limit"
}

/**
 * Runs an upload. False when the server answered that this kind of data is
 * full, so the caller leaves it pending and goes on with the other kinds.
 * Every other failure is thrown.
 */
internal inline fun withinStorageLimit(block: () -> Unit): Boolean = try {
    block()
    true
} catch (error: ApiException) {
    if (!error.isStorageLimit) throw error
    false
}
