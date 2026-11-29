package dev.fluxdown.mobile

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/** 作者: long。进程被回收后的继续操作由用户点击通知启动；未导出入口防止其他应用伪造队列动作。 */
class NotificationActionActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        IncomingDownloads.queueAction("resume")
        startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        finish()
    }
}
