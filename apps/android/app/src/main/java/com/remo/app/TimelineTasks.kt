package com.remo.app

import android.net.Uri
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * The home screen's long work: a rotation or another rebuild of the screen must
 * not stop an import, an export or a deletion halfway, nor lose its message.
 */
class TimelineTasks : ViewModel() {
    private val context get() = RemoApplication.context
    /** Imports and deletions run one after the other: a deletion also covers an import started before it. */
    private val recordsMutex = Mutex()

    /** The message the screen shows next. */
    var status by mutableStateOf<String?>(null)
    var autoCapture by mutableStateOf(AutomaticCaptureService.isEnabled(RemoApplication.context))
    /** The newest day of a finished import, until the screen has opened it. */
    var importedDay by mutableStateOf<String?>(null)
    /** The records were imported or replaced; the screen reads the library again and backs up. */
    var recordsReplaced by mutableStateOf(false)

    fun export(uri: Uri, from: String, to: String) {
        viewModelScope.launch {
            status = tr("JSONを書き出し中…")
            status = try {
                // Written a day at a time, so a year of records is never held in memory.
                withContext(Dispatchers.IO) {
                    // null without the permission: the export then has no sleep at all, rather than an empty list.
                    val sleep = if (SleepData.hasAccess(context)) {
                        SleepData.sessionsEndingIn(context, parseDate(from).timeInMillis until parseDate(shiftDay(to, 1)).timeInMillis)
                    } else null
                    context.contentResolver.openOutputStream(uri)?.use { output ->
                        writeTimelineExport(output, LogStore.get(context), from, to, sleep) { writer, fromMs, toMs -> CaptureDiagnostics.writeExport(context, writer, fromMs, toMs) }
                    } ?: error(tr("ファイルを開けませんでした"))
                }
                tr("JSONを書き出しました")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.e(TAG, "export failed", error)
                tr("エクスポートに失敗しました")
            }
        }
    }

    fun import(uri: Uri) = changeRecords(::importErrorMessage) {
        status = tr("JSONを読み込み中…")
        val imported = withContext(Dispatchers.IO) {
            importTimeline(LogStore.get(context)) { context.contentResolver.openInputStream(uri) ?: error(tr("ファイルを開けませんでした")) }
        }
        importedDay = imported.latestAt?.let(::dayKey)
        // Before the backup, which can take a while and has messages of its own.
        status = tr("{0}件の記録を読み込みました", imported.count)
        recordsReplaced = true
    }

    fun deleteAll(onSessionExpired: () -> Unit) = changeRecords({ error ->
        if (isSessionRejected(error)) onSessionExpired()
        deletionErrorMessage(error)
    }) {
        BackupCoordinator.deleteAll(context)
        autoCapture = false
        status = tr("すべての記録を削除し、位置情報の記録を停止しました")
    }

    /** Removes the other account's records and shows those of the signed-in one. */
    fun replaceRecords() = changeRecords({ tr("記録を切り替えられませんでした。端末の空き容量を確認してください") }) {
        BackupCoordinator.replaceRecords(context)
        recordsReplaced = true
    }

    private fun changeRecords(message: (Exception) -> String, work: suspend () -> Unit) {
        viewModelScope.launch {
            recordsMutex.withLock {
                try {
                    work()
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    Log.e(TAG, "could not change the records", error)
                    status = message(error)
                }
            }
        }
    }

    private companion object {
        const val TAG = "RemoTasks"
    }
}
