package dev.fluxdown.mobile

import android.content.Context
import android.content.Intent
import android.net.Uri
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentLinkedQueue
import org.json.JSONArray
import org.json.JSONObject

/** 作者: long。外部输入只进入草稿收件箱，读取内容有上限，不直接创建下载任务。 */
class IncomingDownloads(private val context: Context) {
    private var lastIntent: Intent? = null
    private val preferences by lazy { context.getSharedPreferences("incoming-downloads", Context.MODE_PRIVATE) }
    private fun readPending(): List<Map<String, String>> {
        val text = preferences.getString("items", "[]") ?: "[]"
        require(text.length <= 2 * 1024 * 1024) { "待处理导入过大" }
        val items = JSONArray(text)
        return (0 until items.length()).map { index ->
            val item = items.getJSONObject(index)
            item.keys().asSequence().associateWith { item.getString(it) }
        }
    }
    private fun savePending(items: List<Map<String, String>>) {
        val text = JSONArray(items.map { JSONObject(it) }).toString()
        require(text.length <= 2 * 1024 * 1024) { "待处理导入超过 2 MiB，请先处理已有资源" }
        check(preferences.edit().putString("items", text).commit()) { "无法保存待处理导入" }
    }
    private fun enqueue(value: Map<String, String>): Boolean = synchronized(Companion) {
        try {
        val pending = readPending()
        if (value["source"] != null && pending.any { it["source"] == value["source"] }) return@synchronized true
        if (pending.size >= 200) { errors.add(mapOf("error" to "待处理导入已满（200项），请先处理现有资源")); return@synchronized false }
        // 作者: long。先落盘再交给 Flutter；取消弹框和进程退出都不能确认消费。
        savePending(pending + (value + ("id" to UUID.randomUUID().toString())))
        true
        } catch(error: Exception) {
            if(errors.size<16) errors.add(mapOf("error" to "无法保存待处理导入：${error.message}"))
            false
        } finally {
            onChanged?.invoke()
        }
    }
    fun acknowledge(ids: List<String>) = synchronized(Companion) {
        savePending(readPending().filter { it["id"] !in ids })
        delivered.removeAll(ids.toSet())
    }
    fun release(ids: List<String>) { delivered.removeAll(ids.toSet()) }
    companion object {
        @Volatile var onChanged: (() -> Unit)? = null
        private val delivered = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        private val leased = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        private val actions = ConcurrentLinkedQueue<Map<String, String>>()
        private val errors = ConcurrentLinkedQueue<Map<String, String>>()
        private val imports = java.util.concurrent.ThreadPoolExecutor(1, 1, 30, java.util.concurrent.TimeUnit.SECONDS, java.util.concurrent.ArrayBlockingQueue(16))
        @Synchronized fun queueAction(action: String) {
            if (action == "pause" || action == "resume") {
                actions.clear()
                actions.add(mapOf("action" to action))
                onChanged?.invoke()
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
                else if (!text.isNullOrBlank()) submit { enqueue(if (text.length > 1024 * 1024) mapOf("error" to "分享文本超过 1 MiB") else mapOf("source" to text)) }
            }
            Intent.ACTION_VIEW -> intent.data?.let { uri ->
                if (uri.scheme == "content") importTorrent(uri)
                else if (uri.scheme == "magnet") submit { enqueue(mapOf("source" to uri.toString().take(8193))) }
            }
        }
    }
    private fun importTorrent(uri: Uri) {
        submit {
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
        }
    }
    private fun submit(work: () -> Unit) {
        // 作者: long。系统分享回调不能等待读盘或 commit；有界导入队列满时留下可见提示。
        try { imports.execute(work) } catch (_: java.util.concurrent.RejectedExecutionException) {
            if (errors.size < 16) errors.add(mapOf("error" to "待导入资源过多，请稍后重试"))
            onChanged?.invoke()
        }
    }
    fun take(): List<Map<String, String>> = synchronized(Companion) { buildList {
        while (true) add(actions.poll() ?: break)
        while (true) add(errors.poll() ?: break)
        for (item in readPending()) {
            if (delivered.add(item["id"]!!)) {
                item["source"]?.let { leased.add(it) }
                add(item)
            }
        }
    } }

    fun resetDelivery() = synchronized(Companion) { delivered.clear() }

    fun cleanup(keep: List<String>, released: List<String>, complete: (String?) -> Unit) {
        try { imports.execute {
            try {
                synchronized(Companion) {
                leased.removeAll(released.toSet())
                val retained = (keep + leased + readPending().mapNotNull { it["source"] }).toSet()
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
