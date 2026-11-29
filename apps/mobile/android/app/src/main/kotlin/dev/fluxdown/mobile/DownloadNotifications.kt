package dev.fluxdown.mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build

/** 作者: long。通知权限被关闭不影响下载终态；结果通知和前台保活通知分开，避免停止服务时误删完成提醒。 */
object DownloadNotifications {
    fun report(context: Context, finished: Int, failed: Int) {
        val manager = context.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 24 && !manager.areNotificationsEnabled()) return
        val channel = "fluxdown_download_result"
        if (Build.VERSION.SDK_INT >= 26) manager.createNotificationChannel(NotificationChannel(channel, "下载结果", NotificationManager.IMPORTANCE_DEFAULT))
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(context, channel) else Notification.Builder(context)
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val open = PendingIntent.getActivity(context, 4111, Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), flags)
        val resume = PendingIntent.getActivity(context, 4110, Intent(context, NotificationActionActivity::class.java), flags)
        builder.setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(if (failed > 0) "下载结束，部分任务失败" else if (finished > 0) "下载完成" else "下载已暂停")
            .setContentText("已完成 $finished · 失败 $failed").setAutoCancel(true).setContentIntent(open)
        if (finished == 0 && failed == 0) builder.addAction(Notification.Action.Builder(null, "继续", resume).build())
        runCatching { manager.notify(4110, builder.build()) }
    }
}
