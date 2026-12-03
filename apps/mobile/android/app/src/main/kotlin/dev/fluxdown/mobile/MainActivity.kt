package dev.fluxdown.mobile

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Environment
import android.provider.Settings
import android.net.Uri
import android.os.StatFs
import android.os.Handler
import android.os.Looper
import android.system.Os
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    private val incoming by lazy { IncomingDownloads(this) }
    private var storagePermissionResult: MethodChannel.Result? = null
    private var notificationPermissionRequested = false
    private val remuxOperations = ConcurrentHashMap<String, AtomicBoolean>()
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        incoming.resetDelivery()
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val inboxChannel = MethodChannel(messenger, "dev.fluxdown.mobile/incoming", io.flutter.plugin.common.StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue())
        IncomingDownloads.onChanged = { runOnUiThread { if (this.flutterEngine === flutterEngine) inboxChannel.invokeMethod("changed", null) } }
        incoming.accept(intent)
        inboxChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "take" -> try { result.success(incoming.take()) } catch(error: Exception) { result.error("incoming_read", error.message, null) }
                    "acknowledge" -> try { incoming.acknowledge(call.argument<List<String>>("ids") ?: emptyList()); result.success(null) } catch(error: Exception) { result.error("incoming_ack", error.message, null) }
                    "release" -> { incoming.release(call.argument<List<String>>("ids") ?: emptyList()); result.success(null) }
                    "cleanup" -> incoming.cleanup(call.argument<List<String>>("keep") ?: emptyList(), call.argument<List<String>>("released") ?: emptyList()) { error ->
                        runOnUiThread { if (error == null) result.success(null) else result.error("incoming_cleanup", error, null) }
                    }
                    else -> result.notImplemented()
                }
            }

        // 作者: long。读取安装包的真实版本，支持 CI 覆盖 build-name 后仍与更新检查保持一致。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.fluxdown.mobile/app")
            .setMethodCallHandler { call, result ->
                if (call.method == "getVersion") {
                    result.success(packageManager.getPackageInfo(packageName, 0).versionName)
                } else result.notImplemented()
            }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.fluxdown.mobile/storage"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "requestStorageAccess" -> {
                    if (storagePermissionResult != null) {
                        result.error("storage_request_active", "目录授权正在进行", null)
                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        if (Environment.isExternalStorageManager()) {
                            result.success(true)
                        } else {
                            storagePermissionResult = result
                            try {
                                // 作者: long。SAF 返回的路径没有普通文件写权限，只有用户在系统页授权后才能交给 Rust。
                                startActivityForResult(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:$packageName")), 4104)
                            } catch (error: Exception) {
                                storagePermissionResult = null
                                result.error("storage_permission_failed", error.message, null)
                            }
                        }
                    } else if (checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED) {
                        result.success(true)
                    } else {
                        storagePermissionResult = result
                        requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), 4104)
                    }
                }

                "getStorageStats" -> {
                    val requestedPath = call.argument<String>("path") ?: filesDir.absolutePath
                    val target = resolveExistingPath(File(requestedPath))
                    try {
                        val stat = StatFs(target.absolutePath)
                        val totalBytes = stat.blockCountLong * stat.blockSizeLong
                        val freeBytes = stat.availableBlocksLong * stat.blockSizeLong
                        result.success(
                            mapOf(
                                "totalBytes" to totalBytes,
                                "freeBytes" to freeBytes
                            )
                        )
                    } catch (error: Exception) {
                        result.error("storage_stats_failed", error.message, null)
                    }
                }

                "getAllocatedFileBytes" -> {
                    val paths = call.argument<List<*>>("paths")
                        ?.mapNotNull { it as? String }
                        .orEmpty()
                    // 作者: long
                    // Torrent 会先创建逻辑长度完整的稀疏文件，File.length() 会虚报已下载量；
                    // st_blocks 只统计已落盘的数据块，用于详情页展示每个文件的实时进度。
                    Thread {
                        val values = paths.map { path ->
                            try {
                                if (!File(path).exists()) 0L else Os.stat(path).st_blocks * 512L
                            } catch (_: Exception) {
                                -1L
                            }
                        }
                        mainHandler.post { result.success(values) }
                    }.start()
                    return@setMethodCallHandler
                }

                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.fluxdown.mobile/media"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "remuxTsToMp4", "mergeAudioVideo" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val outputPath = call.argument<String>("outputPath")
                    if (sourcePath.isNullOrBlank() || outputPath.isNullOrBlank()) {
                        result.error("invalid_arguments", "sourcePath and outputPath are required", null)
                        return@setMethodCallHandler
                    }

                    val operationId = call.argument<String>("operationId") ?: java.util.UUID.randomUUID().toString()
                    val cancelled = AtomicBoolean(false)
                    remuxOperations[operationId] = cancelled

                    Thread {
                        try {
                            val outputBytes = if (call.method == "mergeAudioVideo") AudioVideoMuxer.merge(File(sourcePath), File(call.argument<String>("audioPath") ?: error("缺少音轨")), File(outputPath), cancelled)
                                else remuxTsToMp4(File(sourcePath), File(outputPath), cancelled)
                            mainHandler.post {
                                result.success(mapOf("outputBytes" to outputBytes))
                            }
                        } catch (error: Exception) {
                            mainHandler.post {
                                result.error("remux_failed", error.message, null)
                            }
                        } finally {
                            remuxOperations.remove(operationId)
                        }
                    }.start()
                    return@setMethodCallHandler
                }

                "cancelRemux" -> {
                    call.argument<String>("operationId")?.let { remuxOperations[it]?.set(true) }
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }

        val backgroundChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.fluxdown.mobile/background"
        )
        DownloadBackgroundState.channel = backgroundChannel
        backgroundChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "simulateBackgroundTimeout" -> {
                    // 作者: long。独立 Debug 验证包调用真实超时回调，不改整台手机的系统配额；正式包不暴露测试入口。
                    if (!packageName.endsWith(".validation") || (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) == 0) {
                        result.notImplemented()
                    } else {
                        val service = DownloadForegroundService.activeService.get()
                        if (service == null) result.error("no_service", "下载服务尚未启动", null)
                        else { service.onTimeout(0, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC); result.success(null) }
                    }
                }
                "pendingBackgroundExpiration" -> result.success(DownloadBackgroundState.pending(this))
                "acknowledgeBackgroundExpiration" -> {
                    DownloadBackgroundState.acknowledge(this)
                    result.success(null)
                }
                "startForegroundDownload", "updateForegroundDownload" -> {
                    if (DownloadBackgroundState.blocked) {
                        result.error("background_expired", "后台下载时间已耗尽，请返回应用后继续", null)
                        return@setMethodCallHandler
                    }
                    // 作者: long。迟到的进度只能更新已存在的服务，不能在任务结束或系统超时后重新启动前台服务。
                    if (call.method == "updateForegroundDownload" && !DownloadBackgroundState.running) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    val action = if (call.method == "startForegroundDownload") {
                        requestNotificationPermissionIfNeeded()
                        DownloadForegroundService.ACTION_START
                    } else {
                        DownloadForegroundService.ACTION_UPDATE
                    }
                    val serviceIntent = Intent(this, DownloadForegroundService::class.java).apply {
                        this.action = action
                        putExtra(
                            DownloadForegroundService.EXTRA_RUNNING_TASKS,
                            call.argument<Int>(DownloadForegroundService.EXTRA_RUNNING_TASKS) ?: 0,
                        )
                        putExtra(
                            DownloadForegroundService.EXTRA_FINISHED_TASKS,
                            call.argument<Int>(DownloadForegroundService.EXTRA_FINISHED_TASKS) ?: 0,
                        )
                        putExtra(
                            DownloadForegroundService.EXTRA_TOTAL_TASKS,
                            call.argument<Int>(DownloadForegroundService.EXTRA_TOTAL_TASKS) ?: 0,
                        )
                        putExtra(
                            DownloadForegroundService.EXTRA_PROGRESS,
                            call.argument<Int>(DownloadForegroundService.EXTRA_PROGRESS) ?: 0,
                        )
                    }
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(serviceIntent)
                        } else {
                            startService(serviceIntent)
                        }
                        result.success(null)
                    } catch (error: RuntimeException) {
                        result.error("background_start_failed", error.message, null)
                    }
                }

                "stopForegroundDownload" -> {
                    stopService(Intent(this, DownloadForegroundService::class.java))
                    result.success(null)
                }

                "reportQueueFinished" -> {
                    DownloadNotifications.report(this, call.argument<Int>("finished") ?: 0, call.argument<Int>("failed") ?: 0)
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        incoming.accept(intent)
    }

    override fun onResume() {
        super.onResume()
        DownloadBackgroundState.resumed()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        IncomingDownloads.onChanged = null
        DownloadBackgroundState.channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun requestNotificationPermissionIfNeeded() {
        // 作者: long。只在当前 Activity 首次启动下载服务时询问，进度通知和并发任务不能反复拉起授权框。
        if (!notificationPermissionRequested && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notificationPermissionRequested = true
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4103)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 4104 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            storagePermissionResult?.success(Environment.isExternalStorageManager())
            storagePermissionResult = null
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 4104) {
            storagePermissionResult?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
            storagePermissionResult = null
        }
    }

    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }

    private fun resolveExistingPath(file: File): File {
        var current: File? = file
        while (current != null && !current.exists()) {
            current = current.parentFile
        }
        return current ?: filesDir
    }

    private fun remuxTsToMp4(source: File, output: File, cancelled: AtomicBoolean): Long {
        if (!source.exists() || source.length() <= 0L) {
            throw IllegalArgumentException("Source TS file does not exist or is empty")
        }

        output.parentFile?.mkdirs()
        val tempOutput = File(output.parentFile ?: filesDir, "${output.name}.tmp")
        if (tempOutput.exists()) {
            tempOutput.delete()
        }

        val extractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        var muxerStarted = false

        try {
            extractor.setDataSource(source.absolutePath)
            muxer = MediaMuxer(tempOutput.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)

            val trackMap = mutableMapOf<Int, Int>()
            var maxInputSize = 1024 * 1024
            for (trackIndex in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(trackIndex)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (!mime.startsWith("video/") && !mime.startsWith("audio/")) {
                    continue
                }
                val outputTrackIndex = muxer.addTrack(format)
                trackMap[trackIndex] = outputTrackIndex
                extractor.selectTrack(trackIndex)
                if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                    maxInputSize = maxOf(maxInputSize, format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE))
                }
            }

            if (trackMap.isEmpty()) {
                throw IllegalStateException("No audio or video tracks were found in the TS file")
            }

            muxer.start()
            muxerStarted = true

            val buffer = ByteBuffer.allocateDirect(maxInputSize)
            val bufferInfo = MediaCodec.BufferInfo()
            while (true) {
                if (cancelled.get()) throw IllegalStateException("Media finalization cancelled")
                buffer.clear()
                val sampleSize = extractor.readSampleData(buffer, 0)
                if (sampleSize < 0) {
                    break
                }

                val inputTrackIndex = extractor.sampleTrackIndex
                val outputTrackIndex = trackMap[inputTrackIndex]
                if (sampleSize > 0 && outputTrackIndex != null) {
                    bufferInfo.set(
                        0,
                        sampleSize,
                        extractor.sampleTime.coerceAtLeast(0L),
                        extractor.sampleFlags
                    )
                    muxer.writeSampleData(outputTrackIndex, buffer, bufferInfo)
                }
                if (!extractor.advance()) {
                    break
                }
            }

            // 作者: long
            // stop 写入 MP4 索引与尾部，失败必须上报；不能先改名再吞掉 stop 异常，留下看似完成的损坏文件。
            muxer.stop()
            muxerStarted = false
            muxer.release()
            muxer = null
            if (cancelled.get()) throw IllegalStateException("Media finalization cancelled")
            if (output.exists()) {
                output.delete()
            }
            if (!tempOutput.renameTo(output)) {
                tempOutput.copyTo(output, overwrite = true)
                tempOutput.delete()
            }
            return output.length()
        } finally {
            if (muxerStarted) {
                closeQuietly { muxer?.stop() }
            }
            closeQuietly { muxer?.release() }
            closeQuietly { extractor.release() }
            if (tempOutput.exists()) {
                tempOutput.delete()
            }
        }
    }

    private fun closeQuietly(action: () -> Unit) {
        try {
            action()
        } catch (_: Exception) {
        }
    }
}
