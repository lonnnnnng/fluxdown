package dev.fluxdown.mobile

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** 作者: long。通知操作仅通过未导出的接收器进入存活的队列，不让外部 VIEW Intent 暂停用户下载。 */
class DownloadActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        intent.getStringExtra("queueAction")?.let { IncomingDownloads.queueAction(it) }
    }
}
