package com.remo.app

/** The wording shared by the home pill and Settings. */
internal object CaptureStatusText {
    const val RECORDING = "移動中は10秒、静止時は5分ごとに記録"
    const val OFFLINE = "GPSのみで記録中（場所名はオンライン復帰後に表示）"
    const val STOPPED = "停止中"

    const val RECORDING_PILL = "記録中"
    const val OFFLINE_PILL = "記録中（GPS）"
    const val STOPPED_PILL = "記録を停止中"

    const val OFFLINE_FOOTER = "機内モード中もWi-Fiをオンにすると測位が速くなります。端末の再起動後も自動で再開します"

    fun settingsSubtitle(capturing: Boolean, online: Boolean): String = when {
        !capturing -> STOPPED
        online -> RECORDING
        else -> OFFLINE
    }

    fun pill(recording: Boolean, online: Boolean): String = when {
        !recording -> STOPPED_PILL
        online -> RECORDING_PILL
        else -> OFFLINE_PILL
    }
}
