package dev.fluxdown.mobile

import android.content.Context
import io.flutter.plugin.common.MethodChannel

/** 作者: long。超时事件保留到队列确认暂停，避免 Flutter 正在加载或重建时漏掉系统的停止要求。 */
object DownloadBackgroundState {
    var channel: MethodChannel? = null
    var blocked = false
        private set
    var running = false
    private fun preferences(context: Context) =
        context.getSharedPreferences("fluxdown-background", Context.MODE_PRIVATE)

    fun expire(context: Context) {
        blocked = true
        preferences(context).edit().putBoolean("expired", true).apply()
        channel?.invokeMethod("backgroundExpired", null)
    }

    fun pending(context: Context): Boolean = preferences(context).getBoolean("expired", false)

    fun acknowledge(context: Context) {
        preferences(context).edit().remove("expired").apply()
    }

    fun resumed() { blocked = false }
}
