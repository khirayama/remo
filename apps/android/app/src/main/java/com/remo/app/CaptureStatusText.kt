package com.remo.app

/** The wording shared by the home pill and Settings. */
internal object CaptureStatusText {
    val RECORDING: String get() = tr("移動中は10秒、静止時は5分ごとに記録")
    val OFFLINE: String get() = tr("GPSのみで記録中（場所名はオンライン復帰後に表示）")
    val STOPPED: String get() = tr("停止中")

    val RECORDING_PILL: String get() = tr("記録中")
    val OFFLINE_PILL: String get() = tr("記録中（GPS）")
    val STOPPED_PILL: String get() = tr("記録を停止中")

    val OFFLINE_FOOTER: String get() = tr("機内モード中もWi-Fiをオンにすると測位が速くなります。端末の再起動後も自動で再開します")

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
