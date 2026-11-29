package dev.fluxdown.mobile

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

/** 作者: long。按轨道逐样本搬运，不把媒体整体读入内存；缺少音/视频轨道时拒绝发布。 */
object AudioVideoMuxer {
    fun merge(video: File, audio: File, output: File, cancelled: AtomicBoolean): Long {
        val extractors = listOf(MediaExtractor(), MediaExtractor())
        var muxer: MediaMuxer? = null
        var started = false
        try {
            extractors[0].setDataSource(video.absolutePath)
            extractors[1].setDataSource(audio.absolutePath)
            output.parentFile?.mkdirs()
            muxer = MediaMuxer(output.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val targets = mutableListOf<Int>()
            var bufferSize = 1024 * 1024
            for ((index, extractor) in extractors.withIndex()) {
                val prefix = if (index == 0) "video/" else "audio/"
                val track = (0 until extractor.trackCount).firstOrNull { extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith(prefix) == true }
                    ?: throw IllegalArgumentException("缺少 $prefix 轨道")
                val format = extractor.getTrackFormat(track)
                if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) bufferSize = maxOf(bufferSize, format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE))
                require(bufferSize <= 32 * 1024 * 1024) { "单个媒体样本过大" }
                targets.add(muxer.addTrack(format)); extractor.selectTrack(track)
            }
            muxer.start(); started = true
            val buffer = ByteBuffer.allocateDirect(bufferSize)
            val info = MediaCodec.BufferInfo()
            for ((index, extractor) in extractors.withIndex()) {
                while (true) {
                    check(!cancelled.get()) { "Media finalization cancelled" }
                    buffer.clear(); val size = extractor.readSampleData(buffer, 0)
                    if (size < 0) break
                    info.set(0, size, extractor.sampleTime.coerceAtLeast(0), extractor.sampleFlags)
                    muxer.writeSampleData(targets[index], buffer, info)
                    if (!extractor.advance()) break
                }
            }
            muxer.stop(); started = false
            return output.length()
        } finally {
            if (started) runCatching { muxer?.stop() }
            muxer?.release(); extractors.forEach { it.release() }
        }
    }
}
