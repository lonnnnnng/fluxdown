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
        private val leased = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        private val actions = ConcurrentLinkedQueue<Map<String, String>>()
        private val imports = java.util.concurrent.ThreadPoolExecutor(1, 1, 30, java.util.concurrent.TimeUnit.SECONDS, java.util.concurrent.ArrayBlockingQueue(16))
        @Synchronized fun enqueue(value: Map<String, String>): Boolean = pending.size < 200 && pending.add(value)
        @Synchronized fun queueAction(action: String) {
            if (action == "pause" || action == "resume") {
                actions.clear()
                actions.add(mapOf("action" to action))
            }
        }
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
                val used = directory.listFiles()?.sumOf { it.length() } ?: 0L
                require(used < 64L * 1024 * 1024) { "已导入种子缓存超过 64 MiB，请先处理现有资源" }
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
                                require(used + total <= 64L * 1024 * 1024) { "已导入种子缓存超过 64 MiB" }
                                output.write(buffer, 0, count)
                            }
                        }
                    }
                    if (!enqueue(mapOf("source" to file.absolutePath))) file.delete()
                } catch (error: Exception) { file.delete(); throw error }
            } catch (error: Exception) { enqueue(mapOf("error" to (error.message ?: "种子导入失败"))) }
        } } catch (_: java.util.concurrent.RejectedExecutionException) { enqueue(mapOf("error" to "待导入资源过多，请稍后重试")) }
    }
    fun take(): List<Map<String, String>> = synchronized(Companion) { buildList {
        while (true) add(actions.poll() ?: break)
        while (true) {
            val item = pending.poll() ?: break
            item["source"]?.let { leased.add(it) }
            add(item)
        }
    } }

    fun cleanup(keep: List<String>, released: List<String>, complete: (String?) -> Unit) {
        try { imports.execute {
            try {
                synchronized(Companion) {
                leased.removeAll(released.toSet())
                val retained = (keep + leased + pending.mapNotNull { it["source"] }).toSet()
                val directory = File(context.filesDir, "incoming-torrents")
                // 作者: long。与导入串行，只删除私有缓存目录中的无引用普通种子；绝不删除调用方传入路径。
                directory.listFiles()?.forEach { file ->
                    if (file.name.endsWith(".torrent") && !java.nio.file.Files.isSymbolicLink(file.toPath()) &&
                        file.isFile && file.canonicalFile.parentFile == directory.canonicalFile &&
                        file.absolutePath !in retained) {
                        check(file.delete()) { "清理种子缓存失败" }
                    }
                }
                }
                complete(null)
            } catch (error: Exception) { complete(error.message ?: "清理种子缓存失败") }
        } } catch (_: java.util.concurrent.RejectedExecutionException) { complete("种子导入繁忙，请稍后重试") }
    }
}
