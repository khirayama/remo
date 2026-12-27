package com.remo.app

import android.content.Context
import android.os.SystemClock
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.core.content.edit
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.IOException
import java.util.concurrent.TimeUnit

/** The stored session is no longer accepted: the user has to sign in again. */
class SessionExpiredException : Exception("セッションの有効期限が切れました")

/** A restore of a long history needs ~1,700 pages; this only stops a server that never advances. */
private const val MAX_PULL_PAGES = 10_000
private const val SLEEP_BACKUP_OVERLAP_MS = 7 * 24 * 60 * 60 * 1000L
private const val SLEEP_BACKUP_AHEAD_MS = 24 * 60 * 60 * 1000L

/** The time range to back up: everything on the first run, otherwise from a week before the [cursor]. */
internal fun sleepBackupRange(cursor: Long?, now: Long): Pair<Long, Long> =
    (if (cursor == null) 0L else maxOf(0L, cursor - SLEEP_BACKUP_OVERLAP_MS)) to now + SLEEP_BACKUP_AHEAD_MS

/** The newest end time that was sent, or [now] when there was nothing to send. */
internal fun sleepBackupCursor(sessions: List<SleepSession>, now: Long): Long = sessions.maxOfOrNull(SleepSession::endedAt) ?: now

/** The sessions already sent, by start time: the end time is what changes. */
internal fun decodeSentSleep(value: String?): Map<Long, Long> = runCatching {
    val json = JSONObject(value ?: return emptyMap())
    buildMap {
        json.keys().forEach { key -> key.toLongOrNull()?.let { put(it, json.optLong(key)) } }
    }
}.getOrElse { emptyMap() }

/** The ids of the refused items of a batch; an id the server could not read is found by its position. */
internal fun refusedIds(rejected: List<BatchRejection>, sentIds: List<String>): Set<String> =
    rejected.mapNotNullTo(HashSet()) { it.id ?: sentIds.getOrNull(it.index) }

internal fun encodeSentSleep(sent: Map<Long, Long>): String = JSONObject().apply {
    sent.forEach { (startedAt, endedAt) -> put(startedAt.toString(), endedAt) }
}.toString()

/**
 * Only sessions that are new or whose end time changed. The server rewrites
 * every row it receives, so re-sending the re-read week on each sync costs a
 * write per night for nothing.
 */
internal fun sleepSessionsToSend(sessions: List<SleepSession>, sent: Map<Long, Long>): List<SleepSession> =
    sessions.filter { sent[it.startedAt] != it.endedAt }

/** A single gate shared by foreground refreshes and durable background backup. */
object BackupCoordinator {
    const val STATUS_LOCAL = "端末に保存済み"
    const val STATUS_WAITING = "バックアップ待ち"
    const val STATUS_DONE = "バックアップ済み"
    const val STATUS_PHOTOS_WAITING = "写真バックアップ待ち"
    const val STATUS_STORAGE_LIMIT = "保存上限に達しました · 端末に保存済み"
    const val STATUS_OTHER_ACCOUNT = "別のアカウントの記録があります"

    private val mutex = Mutex()
    private var lastAttemptAt: Long? = null
    private var lastSuccessAt: Long? = null
    private var lastPullAt: Long? = null
    private var lastSleepAt: Long? = null
    private var syncedRevision = -1L
    private var accountToken: String? = null
    private var status = STATUS_WAITING

    private const val PULL_INTERVAL_MS = 2 * 60_000L
    /** Sleep changes a few times a day; reading Health Connect every minute is wasted work. */
    private const val SLEEP_SYNC_INTERVAL_MS = 15 * 60_000L

    private fun preferences(context: Context) = context.getSharedPreferences("rem_sync", Context.MODE_PRIVATE)

    suspend fun lastSuccessAt(context: Context): Long? = withContext(Dispatchers.IO) {
        val accountToken = SecureTokenStore.get() ?: return@withContext null
        val stableKey = "sync_last_success_${accountKey(accountToken)}"
        val legacyKey = "sync_last_success_${accountToken.hashCode()}"
        preferences(context).getLong(stableKey, preferences(context).getLong(legacyKey, -1L))
            .takeIf { it > 0L }
    }

    fun resetSession() {
        accountToken = null
        lastAttemptAt = null
        lastSuccessAt = null
        lastPullAt = null
        lastSleepAt = null
        syncedRevision = -1L
        status = STATUS_LOCAL
    }

    /**
     * Forgets the sync state of the signed-in account after that account has been deleted:
     * its download position and last backup time. The records stay and count as not backed
     * up, so a later account receives all of them.
     */
    suspend fun forgetAccount(context: Context) {
        val token = SecureTokenStore.get() ?: return
        preferences(context).edit {
            remove(cursorKey(token))
            remove(legacyCursorKey(token))
            remove(fullPageKey(token))
            remove(correctionCursorKey(token))
            remove(sleepCursorKey(token))
            remove(sleepSentKey(token))
            remove("sync_last_success_${accountKey(token)}")
            remove("sync_last_success_${token.hashCode()}")
        }
        SecureTokenStore.accountId()?.let { ignoringDatabaseError(Unit) { LogStore.get(context).releaseOwner(it) } }
        resetSession()
    }

    private fun accountKey(token: String): String = SecureTokenStore.accountId()?.let { "account_$it" } ?: "token_${token.hashCode()}"

    private fun legacyCursorKey(token: String): String = "sync_cursor_${token.hashCode()}"
    private fun cursorKey(token: String): String = "sync_cursor_${accountKey(token)}"
    /** Where an interrupted full download continues. */
    private fun fullPageKey(token: String): String = "sync_full_page_${accountKey(token)}"
    /** How far the account's corrections have been read; kept per account. */
    private fun correctionCursorKey(token: String): String = "sync_correction_cursor_${accountKey(token)}"

    /** How far sleep has been backed up; kept per account. */
    private fun sleepCursorKey(token: String): String = "sleep_synced_until_${accountKey(token)}"

    /** The sleep sessions already sent, kept per account so a re-read week is not uploaded again. */
    private fun sleepSentKey(token: String): String = "sleep_sent_${accountKey(token)}"

    private fun loadCursor(context: Context, token: String): SyncCursor? {
        val preferences = preferences(context)
        val key = cursorKey(token)
        val stored = runCatching {
            preferences.getString(key, null) ?: preferences.getString(legacyCursorKey(token), null)?.also {
                preferences.edit { putString(key, it); remove(legacyCursorKey(token)) }
            }
        }.getOrNull()
        SyncCursor.parse(stored)?.let { return it }
        if (preferences.contains(key)) preferences.edit { remove(key) }
        return null
    }

    /** True when the records on this device are backed up to another account than the signed-in one. */
    suspend fun belongsToOtherAccount(context: Context): Boolean {
        val account = SecureTokenStore.accountId() ?: return false
        val store = LogStore.get(context)
        val owner = store.owner() ?: return false
        return owner != account && store.count() > 0
    }

    /** The user decided to back this device's records up to the signed-in account as well. */
    suspend fun adoptRecords(context: Context) {
        val account = SecureTokenStore.accountId() ?: return
        LogStore.get(context).claim(account)
        resetSession()
    }

    /**
     * The user decided to remove the other account's records from this device.
     * As with deleting everything, the photos taken until now are not imported
     * again: they belong to the records that were removed.
     */
    suspend fun replaceRecords(context: Context) = mutex.withLock {
        val account = SecureTokenStore.accountId() ?: return@withLock
        PhotoLibrary.setDeletionCutoff(context, System.currentTimeMillis())
        clearDevice(context)
        LogStore.get(context).claim(account)
        SecureTokenStore.get()?.let { token -> preferences(context).edit { remove(cursorKey(token)); remove(fullPageKey(token)); remove(correctionCursorKey(token)) } }
        resetSession()
    }

    /**
     * Backs this device's changes up and, when due, brings in what other devices changed.
     * Only records that are not in the backup yet are uploaded: a record another device
     * deleted from the backup is not sent back by a device that still has its own copy.
     */
    suspend fun synchronize(context: Context, force: Boolean = false): String = withContext(Dispatchers.IO) { mutex.withLock {
        val token = SecureTokenStore.get() ?: return@withLock STATUS_LOCAL
        val account = SecureTokenStore.accountId() ?: return@withLock STATUS_LOCAL
        val store = LogStore.get(context)
        store.reload()
        val owner = store.owner()
        // The records belong to another account until the user decides otherwise.
        if (owner != null && owner != account && store.count() > 0) return@withLock STATUS_OTHER_ACCOUNT
        if (owner != account) store.claim(account)
        if (accountToken != account) {
            accountToken = account
            lastAttemptAt = null
            lastSuccessAt = null
            lastPullAt = null
            lastSleepAt = null
            syncedRevision = -1L
        }
        val now = SystemClock.elapsedRealtime()
        if (!force && lastAttemptAt?.let { now - it < 60_000L } == true) {
            // What a full account leaves pending is not waiting for the next run alone.
            return@withLock if (store.revision != syncedRevision || (store.hasPendingChanges && status != STATUS_STORAGE_LIMIT)) STATUS_WAITING else status
        }
        if (!force && store.revision == syncedRevision && !store.hasPendingChanges
            && lastSuccessAt?.let { now - it < 15 * 60_000L } == true) return@withLock status
        lastAttemptAt = now
        status = STATUS_WAITING
        try {
            if (store.hasClockCandidates()) {
                // Nothing is uploaded before a response of this boot session has
                // anchored the clock; a sent record's time is never changed.
                ApiClient.fetchEventHead(token)
                correctClock(context, store)
            }
            // A kind the account has no room for stays pending; the others go on.
            var full = false
            while (true) {
                val deletions = store.pendingDeletions(ApiClient.BATCH_SIZE)
                if (deletions.isEmpty()) break
                // A refused deletion is malformed and can never succeed, so it
                // is dropped like an accepted one.
                if (!withinStorageLimit { ApiClient.pushDeletions(deletions, token) }) { full = true; break }
                store.markDeletionsSynced(deletions)
            }
            // Each batch is marked as it is acknowledged, so an interrupted
            // first backup continues instead of starting over. A record the
            // server refused is kept as rejected, not as backed up.
            while (true) {
                val batch = store.dirtyEntries(ApiClient.BATCH_SIZE)
                if (batch.isEmpty()) break
                // A fix timed before the anchor arrived can be written after the pass above.
                if (batch.any { it.clockBoot != null && it.clockBasis == null } && correctClock(context, store)) continue
                var refused = emptyList<BatchRejection>()
                if (!withinStorageLimit { refused = ApiClient.pushEvents(batch, token) }) { full = true; break }
                val rejected = refused
                    .filter { it.kind == "event" }
                    .mapNotNull { item -> (item.id ?: batch.getOrNull(item.index)?.id)?.let { it to (item.message ?: "送信できませんでした") } }
                    .toMap()
                store.markSynced(batch, rejected)
            }
            // A failure reading or uploading Health Connect sleep must not hold
            // back the records, places and photos; the next sync reads the same
            // range again. An expired session still ends the whole backup.
            val sleepDue = lastSleepAt?.let { now - it >= SLEEP_SYNC_INTERVAL_MS } ?: true
            if (force || sleepDue) {
                try {
                    syncSleep(context, token)
                    lastSleepAt = SystemClock.elapsedRealtime()
                } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    throw cancelled
                } catch (error: ApiException) {
                    if (isSessionRejected(error)) throw error
                } catch (_: Exception) {
                }
            }
            val revisionAfterPush = store.revision
            val pullDue = force || (lastPullAt?.let { now - it >= PULL_INTERVAL_MS } ?: true)
            if (pullDue) {
                // The cursor advances on every synced write (events, deletions,
                // corrections, places and sleep), so an unchanged head means
                // the places and corrections are unchanged too.
                val keepPosition = pull(context, store, token)
                if (!syncPlaces(store, token, pullRemote = keepPosition != null)) full = true
                if (!syncCorrections(context, store, token, pullRemote = keepPosition != null)) full = true
                // Never keep an old account's response after sign-out/account change.
                if (SecureTokenStore.get() != token) return@withLock STATUS_WAITING
                // The head only says that something moved, not what: keeping
                // the position before the places and corrections were read
                // would skip them until another device writes again.
                keepPosition?.invoke()
                lastPullAt = SystemClock.elapsedRealtime()
            }
            val photos = try {
                PhotoBackup.uploadPending(context, token)
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (isSessionRejected(error)) throw error
                PhotoBackup.Outcome.PENDING
            }
            // Records the download wrote do not need another backup round.
            syncedRevision = if (store.hasPendingChanges) revisionAfterPush else store.revision
            lastSuccessAt = SystemClock.elapsedRealtime()
            val storageFull = full || photos == PhotoBackup.Outcome.STORAGE_LIMIT
            // What did not fit is not backed up, so the time shown to the user stays.
            if (!storageFull) preferences(context).edit { putLong("sync_last_success_${accountKey(token)}", System.currentTimeMillis()) }
            // A record the server refused is not in the backup, so everything
            // else being uploaded must not be reported as a complete backup.
            val rejectedCount = store.rejectedCount()
            status = when {
                storageFull -> STATUS_STORAGE_LIMIT
                photos == PhotoBackup.Outcome.PENDING -> STATUS_PHOTOS_WAITING
                rejectedCount > 0 -> "$STATUS_DONE（${rejectedCount}件は送信できません）"
                else -> STATUS_DONE
            }
            ClipBackupWorker.enqueue(context)
            status
        } catch (error: ApiException) {
            if (isSessionRejected(error)) throw SessionExpiredException()
            throw error
        }
    } }

    /** Applies the device clock correction to the records waiting for upload. True when any was written. */
    private suspend fun correctClock(context: Context, store: LogStore): Boolean {
        val summary = store.correctClock(bootSession(context)) ?: return false
        if (summary.moved > 0) {
            CaptureDiagnostics.log(context, "clock_corrected", mapOf("count" to summary.moved, "maxShiftMs" to summary.maxShiftMs, "basis" to summary.movedByBasis))
        }
        return true
    }

    /**
     * Backs up sleep read from Health Connect. Nothing is stored locally except the cursor:
     * the newest end time sent. Sessions are re-read from a week before it so edits are re-sent.
     */
    private suspend fun syncSleep(context: Context, token: String) {
        if (!(SleepData.isAvailable(context) && SleepData.hasAccess(context))) return
        val preferences = preferences(context)
        val key = sleepCursorKey(token)
        val now = System.currentTimeMillis()
        val stored = if (preferences.contains(key)) preferences.getLong(key, 0L) else null
        val (from, until) = sleepBackupRange(stored, now)
        val sessions = SleepData.sessions(context, from, until) ?: return
        // The range is read from a week back so a changed night is noticed, but
        // only the sessions that are new or changed are sent.
        val sentKey = sleepSentKey(token)
        val changed = sleepSessionsToSend(sessions, decodeSentSleep(preferences.getString(sentKey, null)))
        changed.chunked(ApiClient.BATCH_SIZE).forEach { ApiClient.pushSleepSessions(it, token) }
        // Re-reading from a week before the cursor can find only older sessions; the cursor never moves back.
        preferences.edit {
            putLong(key, maxOf(stored ?: 0L, sleepBackupCursor(sessions, now)))
            putString(sentKey, encodeSentSleep(sessions.associate { it.startedAt to it.endedAt }))
        }
    }

    /** Downloads page by page and applies each page, so a restore is never held in memory. Returns how to keep the position reached, or null when no download ran. */
    private suspend fun pull(context: Context, store: LogStore, token: String): (() -> Unit)? {
        val preferences = preferences(context)
        val stored = loadCursor(context, token)
        if (stored != null) {
            val head = ApiClient.fetchEventHead(token)
            if (head == null || ApiClient.compareCursors(head, stored) <= 0) return null
        }
        var page: String? = if (stored == null) preferences.getString(fullPageKey(token), null) else null
        var cursor = stored
        var reached: SyncCursor? = null
        // A server that repeats a page would otherwise loop forever while
        // holding the sync mutex. A long restore needs ~1,700 pages.
        var previousToken: String? = null
        var pages = 0
        while (true) {
            if (++pages > MAX_PULL_PAGES) throw IOException("sync did not advance")
            val result = ApiClient.fetchEventPage(token, cursor, page)
            if (SecureTokenStore.get() != token) return null
            store.applyRemote(result.events, result.deletions)
            reached = result.cursor ?: reached
            val next = result.nextPage ?: result.nextCursorToken
            if (next != null && next == previousToken) throw IOException("sync did not advance")
            previousToken = next
            if (result.nextPage != null) {
                page = result.nextPage
                preferences.edit { putString(fullPageKey(token), page) }
            } else if (result.nextCursorToken != null && SyncCursor.parse(result.nextCursorToken) != null) {
                page = null
                cursor = SyncCursor.parse(result.nextCursorToken)
            } else {
                break
            }
        }
        // Only a cursor returned by a read is safe to keep: a write response says
        // nothing about what other devices committed in between.
        return {
            preferences.edit {
                reached?.takeIf { it.updatedAt >= 0L }?.let { putString(cursorKey(token), it.token()) }
                remove(fullPageKey(token))
            }
        }
    }

    /** Sends this device's places; the account's are read only when a download ran. False when the account has no room for them. */
    private suspend fun syncPlaces(store: LogStore, token: String, pullRemote: Boolean): Boolean {
        var fits = true
        for (batch in store.dirtyPlaces().chunked(200)) {
            var refused = emptyList<BatchRejection>()
            fits = withinStorageLimit { refused = ApiClient.pushPlaces(batch, token) }
            if (!fits) break
            store.markPlacesSynced(batch, refusedIds(refused, batch.map(NamedPlace::id)))
        }
        if (pullRemote) store.applyRemotePlaces(ApiClient.fetchPlaces(token))
        return fits
    }

    /** Sends this device's corrections, then reads the account's from its cursor. False when the account has no room for them. */
    private suspend fun syncCorrections(context: Context, store: LogStore, token: String, pullRemote: Boolean): Boolean {
        var fits = true
        while (true) {
            val batch = store.dirtyCorrections(ApiClient.CORRECTION_BATCH_SIZE)
            if (batch.isEmpty()) break
            var refused = emptyList<BatchRejection>()
            fits = withinStorageLimit { refused = ApiClient.pushCorrections(batch, token) }
            if (!fits) break
            store.markCorrectionsSynced(batch, refusedIds(refused, batch.map(TimelineCorrection::id)))
        }
        // Nothing was downloaded, so the account's corrections are unchanged;
        // the ones created here were just sent.
        if (!pullRemote) return fits
        var cursor = preferences(context).getLong(correctionCursorKey(token), 0L)
        while (true) {
            val page = ApiClient.fetchCorrections(cursor, token)
            if (SecureTokenStore.get() != token) return fits
            store.applyRemoteCorrections(page.corrections)
            cursor = page.cursor
            if (!page.hasMore) break
        }
        preferences(context).edit { putLong(correctionCursorKey(token), cursor) }
        return fits
    }

    private suspend fun clearDevice(context: Context) {
        LogStore.get(context).clearAll()
        StayIndexStorage.delete(context)
        CaptureDiagnostics.clear(context)
        PhotoLibrary.clearCache(context)
        PhotoBackup.clearCache(context)
    }

    suspend fun deleteAll(context: Context) = mutex.withLock {
        // Without an account there is no cloud backup: only this device is cleared.
        // A token that exists but cannot be read right now must not be taken
        // for "no account": that would clear this device and leave the cloud copy.
        val token = when (val stored = SecureTokenStore.read()) {
            is TokenResult.Available -> stored.token
            TokenResult.Missing -> null
            TokenResult.Unavailable -> throw TokenUnavailableException()
        }
        if (token != null && !belongsToOtherAccount(context)) {
            ApiClient.deleteAllData()
            preferences(context).edit { remove(cursorKey(token)); remove(fullPageKey(token)); remove(correctionCursorKey(token)); remove(sleepCursorKey(token)); remove(sleepSentKey(token)) }
        }
        ClipBackupWorker.cancel(context)
        AutomaticCaptureService.setEnabled(context, false)
        // Set before the records go, so a scan starting from here on already skips them.
        PhotoLibrary.setDeletionCutoff(context, System.currentTimeMillis())
        clearDevice(context)
        syncedRevision = -1L
        lastAttemptAt = null
        lastSuccessAt = null
        lastPullAt = null
    }
}

class BackupWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = try {
        // Signed out there is nothing to back up. Leave without touching the
        // network or the database instead of waking the process every 15 minutes.
        if (SecureTokenStore.accountId() == null) {
            Result.success()
        } else {
            BackupCoordinator.synchronize(applicationContext)
            Result.success()
        }
    } catch (cancelled: kotlinx.coroutines.CancellationException) {
        throw cancelled
    } catch (_: SessionExpiredException) {
        // Retrying cannot help; the app asks to sign in again when it is opened.
        Result.success()
    } catch (_: Exception) {
        Result.retry()
    }

    companion object {
        private const val WORK_NAME = "remo-backup"

        fun schedule(context: Context) {
            val request = PeriodicWorkRequestBuilder<BackupWorker>(15, TimeUnit.MINUTES)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .build()
            WorkManager.getInstance(context).enqueueUniquePeriodicWork(WORK_NAME, ExistingPeriodicWorkPolicy.KEEP, request)
        }

        /** Stops the periodic backup while signed out; [schedule] brings it back after signing in. */
        fun cancel(context: Context) {
            WorkManager.getInstance(context).cancelUniqueWork(WORK_NAME)
            ClipBackupWorker.cancel(context)
        }
    }
}
