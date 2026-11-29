package dev.fluxdown.mobile

import android.content.Context
import android.content.Intent
import android.net.Uri
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentLinkedQueue

/** 作者: long。外部输入只进入草稿收件箱，读取内容有上限，不直接创建下载任务。 */
class IncomingDownloads(private val context: Context) {
    private var lastIntent: Intent? = null
    companion object {
        private val pending = ConcurrentLinkedQueue<Map<String, String>>()
        private val imports = java.util.concurrent.ThreadPoolExecutor(1, 1, 30, java.util.concurrent.TimeUnit.SECONDS, java.util.concurrent.ArrayBlockingQueue(16))
        fun enqueue(value: Map<String, String>) { if (pending.size < 200) pending.add(value) }
        fun queueAction(action: String) { if (action == "pause" || action == "resume") enqueue(mapOf("action" to action)) }
    }
    fun accept(intent: Intent?) {
        if (intent == null || intent === lastIntent) return
        lastIntent = intent
        when (intent.action) {
            Intent.ACTION_SEND -> {
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                @Suppress("DEPRECATION") val uri = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                if (uri != null) importTorrent(uri)
                else if (!text.isNullOrBlank()) enqueue(if (text.length > 1024 * 1024) mapOf("error" to "分享文本超过 1 MiB") else mapOf("source" to text))
            }
            Intent.ACTION_VIEW -> intent.data?.let { uri ->
                if (uri.scheme == "content") importTorrent(uri)
                else if (uri.scheme == "magnet") enqueue(mapOf("source" to uri.toString().take(8193)))
            }
        }
    }
    private fun importTorrent(uri: Uri) {
        try { imports.execute {
            try {
                val directory = File(context.filesDir, "incoming-torrents").apply { mkdirs() }
                require((directory.listFiles()?.sumOf { it.length() } ?: 0L) < 64L * 1024 * 1024) { "已导入种子缓存超过 64 MiB，请先处理现有资源" }
                val file = File(directory, "${UUID.randomUUID()}.torrent")
                try {
                    context.contentResolver.openInputStream(uri).use { input ->
                        requireNotNull(input) { "无法读取种子文件" }
                        file.outputStream().use { output ->
                            val buffer = ByteArray(65536)
                            var total = 0
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                total += count
                                require(total <= 8 * 1024 * 1024) { "种子文件超过 8 MiB" }
                                output.write(buffer, 0, count)
                            }
                        }
                    }
                    enqueue(mapOf("source" to file.absolutePath))
                } catch (error: Exception) { file.delete(); throw error }
            } catch (error: Exception) { enqueue(mapOf("error" to (error.message ?: "种子导入失败"))) }
        } } catch (_: java.util.concurrent.RejectedExecutionException) { enqueue(mapOf("error" to "待导入资源过多，请稍后重试")) }
    }
    fun take(): List<Map<String, String>> = buildList { while (true) add(pending.poll() ?: break) }
}
