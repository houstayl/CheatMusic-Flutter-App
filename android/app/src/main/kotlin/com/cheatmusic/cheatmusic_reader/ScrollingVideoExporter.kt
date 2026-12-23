package com.cheatmusic.cheatmusic_reader

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max
import kotlin.math.min

/**
 * Native Android MP4 exporter that renders a smooth 30 FPS horizontal scrolling-score video
 * directly via MediaCodec (H.264 hardware encoder) + MediaMuxer (H.264 + stereo AAC audio)
 * and saves it straight to Movies/CheatMusic so it appears immediately in the phone's Gallery.
 */
class ScrollingVideoExporter(private val context: Context) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val cancelled = AtomicBoolean(false)
    @Volatile
    private var progressSink: EventChannel.EventSink? = null

    fun setProgressSink(sink: EventChannel.EventSink?) {
        progressSink = sink
    }

    fun cancelExport() {
        cancelled.set(true)
    }

    private fun sendProgress(progress: Double, stage: String) {
        val sink = progressSink ?: return
        mainHandler.post {
            try {
                sink.success(mapOf("progress" to progress.coerceIn(0.0, 1.0), "stage" to stage))
            } catch (_: Exception) {}
        }
    }

    private data class SegmentSpec(
        val pageIndex: Int,
        val srcLeft: Float,
        val srcTop: Float,
        val srcRight: Float,
        val srcBottom: Float,
        val left: Float,
        val width: Float,
        val top: Float,
        val height: Float
    )

    private data class Keyframe(val timeMs: Int, val docX: Double)

    private data class NoteBoxSpec(
        val timeMs: Int,
        val endTimeMs: Int,
        val left: Float,
        val top: Float,
        val right: Float,
        val bottom: Float
    )

    fun exportVideo(args: Map<String, Any?>, result: MethodChannel.Result) {
        cancelled.set(false)
        Thread {
            val tempDir = File(context.cacheDir, "video_export_work_${System.currentTimeMillis()}")
            tempDir.mkdirs()
            val tempM4a = File(tempDir, "audio.m4a")
            val tempMp4 = File(tempDir, "output.mp4")

            var videoEncoder: MediaCodec? = null
            var inputSurface: android.view.Surface? = null
            var muxer: MediaMuxer? = null
            var muxerStarted = false
            var audioExtractor: MediaExtractor? = null
            val bitmapCache = LinkedHashMap<Int, Bitmap>(4, 0.75f, true)

            try {
                val audioPath = args["audioPath"] as? String
                    ?: throw IllegalArgumentException("Missing audioPath")
                val outputFileName = (args["outputFileName"] as? String ?: "CheatMusic_scrolling.mp4")
                    .replace(Regex("[^a-zA-Z0-9._ -]"), "_")
                val width = ((args["width"] as? Number)?.toInt() ?: 1280).let { it - (it % 16) }
                val height = ((args["height"] as? Number)?.toInt() ?: 720).let { it - (it % 16) }
                val fps = (args["fps"] as? Number)?.toInt() ?: 30
                val startAudioMs = (args["startAudioMs"] as? Number)?.toInt() ?: 0
                val durationMs = ((args["durationMs"] as? Number)?.toInt() ?: 1000).coerceAtLeast(500)
                val showPlayhead = (args["showPlayhead"] as? Boolean) ?: true
                val playheadFrac = (args["playheadFrac"] as? Number)?.toDouble() ?: 0.28
                val baseTotalWidth = (args["baseTotalWidth"] as? Number)?.toDouble() ?: width.toDouble()

                @Suppress("UNCHECKED_CAST")
                val rawPagePaths = args["pageImagePaths"] as? Map<*, *> ?: emptyMap<Any, Any>()
                val pagePaths = HashMap<Int, String>()
                for ((k, v) in rawPagePaths) {
                    val idx = when (k) {
                        is Number -> k.toInt()
                        is String -> k.toIntOrNull()
                        else -> null
                    }
                    if (idx != null && v is String) {
                        pagePaths[idx] = v
                    }
                }

                @Suppress("UNCHECKED_CAST")
                val rawSegments = args["segments"] as? List<Map<*, *>> ?: emptyList()
                val segments = rawSegments.map { m ->
                    SegmentSpec(
                        pageIndex = (m["pageIndex"] as Number).toInt(),
                        srcLeft = (m["srcLeft"] as Number).toFloat(),
                        srcTop = (m["srcTop"] as Number).toFloat(),
                        srcRight = (m["srcRight"] as Number).toFloat(),
                        srcBottom = (m["srcBottom"] as Number).toFloat(),
                        left = (m["left"] as Number).toFloat(),
                        width = (m["width"] as Number).toFloat(),
                        top = (m["top"] as Number).toFloat(),
                        height = (m["height"] as Number).toFloat()
                    )
                }
                if (segments.isEmpty()) {
                    throw IllegalStateException("No score segments available for video export.")
                }

                @Suppress("UNCHECKED_CAST")
                val rawKeyframes = args["keyframes"] as? List<Map<*, *>> ?: emptyList()
                val keyframes = rawKeyframes.map { m ->
                    Keyframe(
                        timeMs = (m["timeMs"] as Number).toInt(),
                        docX = (m["docX"] as Number).toDouble()
                    )
                }.sortedBy { it.timeMs }

                @Suppress("UNCHECKED_CAST")
                val rawBoxes = args["noteBoxes"] as? List<Map<*, *>> ?: emptyList()
                val noteBoxes = rawBoxes.map { m ->
                    NoteBoxSpec(
                        timeMs = (m["timeMs"] as Number).toInt(),
                        endTimeMs = (m["endTimeMs"] as Number).toInt(),
                        left = (m["left"] as Number).toFloat(),
                        top = (m["top"] as Number).toFloat(),
                        right = (m["right"] as Number).toFloat(),
                        bottom = (m["bottom"] as Number).toFloat()
                    )
                }

                // Step 1: Prepare clean AAC audio track (handles mp3, wav, m4a, ogg, flac & trimming)
                sendProgress(0.03, "Preparing audio track...")
                prepareAacAudioTrack(audioPath, startAudioMs, durationMs, tempM4a)
                if (cancelled.get()) {
                    throw InterruptedException("Export cancelled.")
                }

                audioExtractor = MediaExtractor()
                audioExtractor.setDataSource(tempM4a.absolutePath)
                var aacTrackIn = -1
                var aacFormat: MediaFormat? = null
                for (i in 0 until audioExtractor.trackCount) {
                    val fmt = audioExtractor.getTrackFormat(i)
                    val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                    if (mime.startsWith("audio/")) {
                        aacTrackIn = i
                        aacFormat = fmt
                        break
                    }
                }
                if (aacTrackIn < 0 || aacFormat == null) {
                    throw IllegalStateException("Failed to prepare AAC audio track.")
                }
                audioExtractor.selectTrack(aacTrackIn)

                // Step 2: Configure H.264 video encoder with Input Surface
                sendProgress(0.10, "Encoding scrolling score video...")
                val videoFormat = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
                    setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                    setInteger(MediaFormat.KEY_BIT_RATE, (width * height * 5).coerceIn(3_000_000, 12_000_000))
                    setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                    setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                    }
                }

                videoEncoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
                videoEncoder.configure(videoFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                inputSurface = videoEncoder.createInputSurface()
                videoEncoder.start()

                muxer = MediaMuxer(tempMp4.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
                var videoTrackOut = -1
                var audioTrackOut = -1
                var emittedVideoFrames = 0L
                val bufferInfo = MediaCodec.BufferInfo()

                fun drainVideoEncoder(endOfStream: Boolean) {
                    val enc = videoEncoder ?: return
                    val mux = muxer ?: return
                    while (true) {
                        val outIdx = enc.dequeueOutputBuffer(bufferInfo, if (endOfStream) 10_000L else 0L)
                        when {
                            outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                                if (!endOfStream) break
                            }
                            outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                if (!muxerStarted) {
                                    videoTrackOut = mux.addTrack(enc.outputFormat)
                                    audioTrackOut = mux.addTrack(aacFormat!!)
                                    mux.start()
                                    muxerStarted = true
                                }
                            }
                            outIdx >= 0 -> {
                                val encoded = enc.getOutputBuffer(outIdx)
                                if (encoded != null && bufferInfo.size > 0 &&
                                    (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                                    muxerStarted
                                ) {
                                    encoded.position(bufferInfo.offset)
                                    encoded.limit(bufferInfo.offset + bufferInfo.size)
                                    // Stamp exact frame-rate presentation time so offline fast rendering plays at exact 1.0x speed.
                                    bufferInfo.presentationTimeUs = (emittedVideoFrames * 1_000_000L) / fps
                                    emittedVideoFrames++
                                    mux.writeSampleData(videoTrackOut, encoded, bufferInfo)
                                }
                                enc.releaseOutputBuffer(outIdx, false)
                                if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                    break
                                }
                            }
                        }
                    }
                }

                fun bitmapForPage(pageIdx: Int): Bitmap? {
                    bitmapCache[pageIdx]?.let { return it }
                    val path = pagePaths[pageIdx] ?: return null
                    val bmp = BitmapFactory.decodeFile(path) ?: return null
                    if (bitmapCache.size >= 3) {
                        val oldestKey = bitmapCache.entries.first().key
                        bitmapCache.remove(oldestKey)?.recycle()
                    }
                    bitmapCache[pageIdx] = bmp
                    return bmp
                }

                val imgPaint = Paint(Paint.FILTER_BITMAP_FLAG)
                val bgColor = Color.parseColor("#14161A")
                val seamPaint = Paint().apply {
                    color = Color.parseColor("#2D333E")
                    strokeWidth = 2f
                }
                val pageSeamPaint = Paint().apply {
                    color = Color.parseColor("#019788")
                    strokeWidth = 2.5f
                }
                val playheadLinePaint = Paint().apply {
                    color = Color.argb(74, 0, 229, 255)
                    strokeWidth = 1.5f
                    isAntiAlias = true
                }
                val playheadTickPaint = Paint().apply {
                    color = Color.argb(170, 0, 229, 255)
                    style = Paint.Style.FILL
                    isAntiAlias = true
                }
                val playedBoxPaint = Paint().apply {
                    color = Color.argb(230, 0, 230, 118)
                    style = Paint.Style.STROKE
                    strokeWidth = 2.0f
                    isAntiAlias = true
                }
                val currentBoxPaint = Paint().apply {
                    color = Color.argb(220, 0, 229, 255)
                    style = Paint.Style.STROKE
                    strokeWidth = 2.2f
                    isAntiAlias = true
                }

                val maxScrollX = max(0.0, baseTotalWidth - width.toDouble())
                val totalFrames = max(1, ((durationMs.toLong() * fps) / 1000L).toInt())
                val srcRect = Rect()
                val dstRect = RectF()
                val boxRect = RectF()
                val tickPath = Path()

                fun docXAtTime(tMs: Int): Double {
                    if (keyframes.isEmpty()) {
                        return (tMs.toDouble() / durationMs.toDouble()) * baseTotalWidth
                    }
                    if (tMs <= keyframes.first().timeMs) return keyframes.first().docX
                    if (tMs >= keyframes.last().timeMs) return keyframes.last().docX
                    var lo = 0
                    var hi = keyframes.size - 1
                    while (lo + 1 < hi) {
                        val mid = (lo + hi) ushr 1
                        if (keyframes[mid].timeMs <= tMs) lo = mid else hi = mid
                    }
                    val a = keyframes[lo]
                    val b = keyframes[hi]
                    val dt = max(1, b.timeMs - a.timeMs)
                    val frac = (tMs - a.timeMs).toDouble() / dt.toDouble()
                    return a.docX + (b.docX - a.docX) * frac
                }

                for (frame in 0 until totalFrames) {
                    if (cancelled.get()) {
                        throw InterruptedException("Export cancelled.")
                    }
                    val tMs = ((frame.toLong() * 1000L) / fps).toInt()
                    val playheadDocX = docXAtTime(tMs)
                    val scrollX = (playheadDocX - width * playheadFrac).coerceIn(0.0, maxScrollX).toFloat()

                    val canvas: Canvas = inputSurface.lockCanvas(null)
                    try {
                        canvas.drawColor(bgColor)

                        for (i in segments.indices) {
                            val seg = segments[i]
                            val left = seg.left - scrollX
                            if (left > width) break
                            if (left + seg.width < 0f) continue

                            val bmp = bitmapForPage(seg.pageIndex)
                            if (bmp != null) {
                                srcRect.set(
                                    (seg.srcLeft * bmp.width).toInt().coerceIn(0, bmp.width),
                                    (seg.srcTop * bmp.height).toInt().coerceIn(0, bmp.height),
                                    (seg.srcRight * bmp.width).toInt().coerceIn(0, bmp.width),
                                    (seg.srcBottom * bmp.height).toInt().coerceIn(0, bmp.height)
                                )
                                dstRect.set(left, seg.top, left + seg.width, seg.top + seg.height)
                                canvas.drawBitmap(bmp, srcRect, dstRect, imgPaint)
                            }
                            if (i > 0) {
                                val isNewPage = seg.pageIndex != segments[i - 1].pageIndex
                                val seamX = left - 2f
                                canvas.drawLine(
                                    seamX,
                                    seg.top,
                                    seamX,
                                    seg.top + seg.height,
                                    if (isNewPage) pageSeamPaint else seamPaint
                                )
                            }
                        }

                        // Optional unfilled outline boxes around played/current notes
                        if (noteBoxes.isNotEmpty()) {
                            for (b in noteBoxes) {
                                if (b.timeMs > tMs) break
                                val bx1 = b.left - scrollX
                                val bx2 = b.right - scrollX
                                if (bx2 < 0f || bx1 > width) continue
                                boxRect.set(bx1, b.top, bx2, b.bottom)
                                val isCur = tMs < b.endTimeMs
                                canvas.drawRoundRect(
                                    boxRect,
                                    3f,
                                    3f,
                                    if (isCur) currentBoxPaint else playedBoxPaint
                                )
                            }
                        }

                        // Subtle playhead hairline + edge ticks
                        if (showPlayhead) {
                            val px = (playheadDocX - scrollX).toFloat()
                            if (px >= -12f && px <= width + 12f) {
                                canvas.drawLine(px, 0f, px, height.toFloat(), playheadLinePaint)
                                tickPath.reset()
                                tickPath.moveTo(px - 5f, 0f)
                                tickPath.lineTo(px + 5f, 0f)
                                tickPath.lineTo(px, 8f)
                                tickPath.close()
                                canvas.drawPath(tickPath, playheadTickPaint)

                                tickPath.reset()
                                tickPath.moveTo(px - 5f, height.toFloat())
                                tickPath.lineTo(px + 5f, height.toFloat())
                                tickPath.lineTo(px, height.toFloat() - 8f)
                                tickPath.close()
                                canvas.drawPath(tickPath, playheadTickPaint)
                            }
                        }
                    } finally {
                        inputSurface.unlockCanvasAndPost(canvas)
                    }

                    drainVideoEncoder(endOfStream = false)

                    if (frame % 10 == 0 || frame == totalFrames - 1) {
                        val frac = (frame + 1).toDouble() / totalFrames.toDouble()
                        sendProgress(0.10 + 0.80 * frac, "Rendering video (${(frac * 100).toInt()}%)...")
                    }
                }

                videoEncoder.signalEndOfInputStream()
                drainVideoEncoder(endOfStream = true)

                // Step 3: Mux AAC audio track into final MP4
                sendProgress(0.92, "Muxing audio into MP4...")
                if (muxerStarted && audioTrackOut >= 0) {
                    val sampleBuf = ByteBuffer.allocate(256 * 1024)
                    val aInfo = MediaCodec.BufferInfo()
                    while (true) {
                        if (cancelled.get()) {
                            throw InterruptedException("Export cancelled.")
                        }
                        val sz = audioExtractor.readSampleData(sampleBuf, 0)
                        if (sz < 0) break
                        aInfo.offset = 0
                        aInfo.size = sz
                        aInfo.presentationTimeUs = audioExtractor.sampleTime
                        @Suppress("WrongConstant")
                        aInfo.flags = audioExtractor.sampleFlags
                        muxer.writeSampleData(audioTrackOut, sampleBuf, aInfo)
                        audioExtractor.advance()
                    }
                }

                if (muxerStarted) {
                    muxer.stop()
                }
                muxer.release()
                muxer = null

                // Step 4: Save MP4 to Movies/CheatMusic so it's immediately visible in Gallery
                sendProgress(0.97, "Saving video to Movies/CheatMusic...")
                val (savedUri, displayPath) = saveVideoToGallery(tempMp4, outputFileName)
                sendProgress(1.0, "Video ready!")

                mainHandler.post {
                    result.success(
                        mapOf(
                            "uri" to savedUri,
                            "displayPath" to displayPath
                        )
                    )
                }
            } catch (e: InterruptedException) {
                mainHandler.post {
                    result.error("EXPORT_CANCELLED", "Video export cancelled.", null)
                }
            } catch (e: Exception) {
                mainHandler.post {
                    result.error("EXPORT_ERROR", e.message ?: "Video export failed.", null)
                }
            } finally {
                for (bmp in bitmapCache.values) {
                    try { bmp.recycle() } catch (_: Exception) {}
                }
                bitmapCache.clear()
                try { inputSurface?.release() } catch (_: Exception) {}
                try { videoEncoder?.stop() } catch (_: Exception) {}
                try { videoEncoder?.release() } catch (_: Exception) {}
                try { audioExtractor?.release() } catch (_: Exception) {}
                if (muxer != null) {
                    try { if (muxerStarted) muxer.stop() } catch (_: Exception) {}
                    try { muxer.release() } catch (_: Exception) {}
                }
                try { tempDir.deleteRecursively() } catch (_: Exception) {}
            }
        }.start()
    }

    /**
     * Decode [startAudioMs .. startAudioMs + durationMs] from [audioPath] and encode as clean
     * AAC-LC inside [outputM4a] so any source format (mp3, wav, ogg, flac, m4a) muxes reliably.
     */
    private fun prepareAacAudioTrack(
        audioPath: String,
        startAudioMs: Int,
        durationMs: Int,
        outputM4a: File
    ) {
        var extractor: MediaExtractor? = null
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false

        try {
            extractor = MediaExtractor()
            if (audioPath.startsWith("content://")) {
                extractor.setDataSource(context, Uri.parse(audioPath), null)
            } else {
                extractor.setDataSource(audioPath)
            }
            var trackIndex = -1
            var inFmt: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    trackIndex = i
                    inFmt = fmt
                    break
                }
            }
            if (trackIndex < 0 || inFmt == null) {
                throw IllegalStateException("No audio track found in file.")
            }
            extractor.selectTrack(trackIndex)
            if (startAudioMs > 0) {
                extractor.seekTo(startAudioMs * 1000L, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
            }

            val mime = inFmt.getString(MediaFormat.KEY_MIME)!!
            var sampleRate = if (inFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                inFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else 44100
            var channels = if (inFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                inFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT).coerceIn(1, 2)
            } else 2
            var pcmEncoding = if (inFmt.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                inFmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
            } else AudioFormat.ENCODING_PCM_16BIT

            val isRawPcm = mime == MediaFormat.MIMETYPE_AUDIO_RAW
            if (!isRawPcm) {
                decoder = MediaCodec.createDecoderByType(mime)
                decoder.configure(inFmt, null, null, 0)
                decoder.start()
            }

            val encFmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, if (channels == 1) 96_000 else 128_000)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 65536)
            }
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            encoder.configure(encFmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()

            muxer = MediaMuxer(outputM4a.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            var audioTrackOut = -1

            val decInfo = MediaCodec.BufferInfo()
            val encInfo = MediaCodec.BufferInfo()
            val rawReadBuf = if (isRawPcm) ByteBuffer.allocate(32768) else null
            var decInputEos = false
            var decOutputEos = false
            var encInputEos = false
            var encOutputEos = false

            val startUs = startAudioMs * 1000L
            val maxOutFrames = (durationMs.toLong() * sampleRate) / 1000L
            var queuedFrames = 0L
            val pendingPcm = ArrayDeque<ByteArray>()

            fun drainEncoder() {
                val enc = encoder ?: return
                val mux = muxer ?: return
                while (true) {
                    val outIdx = enc.dequeueOutputBuffer(encInfo, 0L)
                    when {
                        outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> break
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            if (!muxerStarted) {
                                audioTrackOut = mux.addTrack(enc.outputFormat)
                                mux.start()
                                muxerStarted = true
                            }
                        }
                        outIdx >= 0 -> {
                            val outBuf = enc.getOutputBuffer(outIdx)
                            if (outBuf != null && encInfo.size > 0 &&
                                (encInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                                muxerStarted
                            ) {
                                outBuf.position(encInfo.offset)
                                outBuf.limit(encInfo.offset + encInfo.size)
                                mux.writeSampleData(audioTrackOut, outBuf, encInfo)
                            }
                            enc.releaseOutputBuffer(outIdx, false)
                            if ((encInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                encOutputEos = true
                                break
                            }
                        }
                    }
                }
            }

            while (!encOutputEos) {
                if (cancelled.get()) throw InterruptedException("Export cancelled.")

                if (isRawPcm) {
                    if (!decOutputEos && pendingPcm.size < 8) {
                        val buf = rawReadBuf!!
                        buf.clear()
                        val sz = extractor.readSampleData(buf, 0)
                        if (sz < 0) {
                            decInputEos = true
                            decOutputEos = true
                        } else {
                            val pts = extractor.sampleTime
                            if (sz > 0 && pts >= startUs - 50_000L) {
                                val bytes = ByteArray(sz)
                                buf.position(0)
                                buf.get(bytes)
                                pendingPcm.addLast(bytes)
                            }
                            extractor.advance()
                        }
                    }
                } else {
                    val dec = decoder!!
                    if (!decInputEos && pendingPcm.size < 8) {
                        val inIdx = dec.dequeueInputBuffer(2_000)
                        if (inIdx >= 0) {
                            val inBuf = dec.getInputBuffer(inIdx)!!
                            val sz = extractor.readSampleData(inBuf, 0)
                            if (sz < 0) {
                                dec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                decInputEos = true
                            } else {
                                val pts = extractor.sampleTime
                                dec.queueInputBuffer(inIdx, 0, sz, pts, 0)
                                extractor.advance()
                            }
                        }
                    }

                    if (!decOutputEos) {
                        val outIdx = dec.dequeueOutputBuffer(decInfo, 2_000)
                        when {
                            outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                val fmt = dec.outputFormat
                                if (fmt.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                                    pcmEncoding = fmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                                }
                            }
                            outIdx >= 0 -> {
                                val outBuf = dec.getOutputBuffer(outIdx)
                                if (outBuf != null && decInfo.size > 0 && decInfo.presentationTimeUs >= startUs - 50_000L) {
                                    outBuf.position(decInfo.offset)
                                    outBuf.limit(decInfo.offset + decInfo.size)
                                    val srcChannels = dec.outputFormat.let {
                                        if (it.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) it.getInteger(MediaFormat.KEY_CHANNEL_COUNT) else channels
                                    }.coerceAtLeast(1)

                                    val converted: ByteArray = if (pcmEncoding == AudioFormat.ENCODING_PCM_FLOAT || srcChannels != channels) {
                                        val slice = outBuf.slice().order(ByteOrder.LITTLE_ENDIAN)
                                        val bps = if (pcmEncoding == AudioFormat.ENCODING_PCM_FLOAT) 4 else 2
                                        val frames = decInfo.size / (bps * srcChannels)
                                        val outBytes = ByteArray(frames * channels * 2)
                                        val outBb = ByteBuffer.wrap(outBytes).order(ByteOrder.LITTLE_ENDIAN)
                                        for (f in 0 until frames) {
                                            var l = 0f
                                            var r = 0f
                                            if (pcmEncoding == AudioFormat.ENCODING_PCM_FLOAT) {
                                                l = slice.float
                                                r = if (srcChannels > 1) slice.float else l
                                                for (c in 2 until srcChannels) slice.float
                                            } else {
                                                l = slice.short / 32768f
                                                r = if (srcChannels > 1) slice.short / 32768f else l
                                                for (c in 2 until srcChannels) slice.short
                                            }
                                            if (channels == 1) {
                                                val m = (((l + r) * 0.5f) * 32767f).toInt().coerceIn(-32768, 32767)
                                                outBb.putShort(m.toShort())
                                            } else {
                                                outBb.putShort((l * 32767f).toInt().coerceIn(-32768, 32767).toShort())
                                                outBb.putShort((r * 32767f).toInt().coerceIn(-32768, 32767).toShort())
                                            }
                                        }
                                        outBytes
                                    } else {
                                        ByteArray(decInfo.size).also { outBuf.get(it) }
                                    }
                                    if (converted.isNotEmpty()) {
                                        pendingPcm.addLast(converted)
                                    }
                                }
                                dec.releaseOutputBuffer(outIdx, false)
                                if ((decInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                    decOutputEos = true
                                }
                            }
                        }
                    }
                }

                // Feed encoder from pendingPcm
                while (!encInputEos && pendingPcm.isNotEmpty()) {
                    val encInIdx = encoder.dequeueInputBuffer(2_000)
                    if (encInIdx < 0) break
                    val encInBuf = encoder.getInputBuffer(encInIdx)!!
                    encInBuf.clear()
                    val chunk = pendingPcm.removeFirst()
                    val bytesPerFrame = channels * 2
                    val remainFrames = maxOutFrames - queuedFrames
                    if (remainFrames <= 0L) {
                        encoder.queueInputBuffer(encInIdx, 0, 0, (queuedFrames * 1_000_000L) / sampleRate, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        encInputEos = true
                        pendingPcm.clear()
                        break
                    }
                    val maxBytes = min(chunk.size, min(encInBuf.capacity(), (remainFrames * bytesPerFrame).toInt()))
                    val alignedBytes = maxBytes - (maxBytes % bytesPerFrame)
                    if (alignedBytes > 0) {
                        encInBuf.put(chunk, 0, alignedBytes)
                        val ptsUs = (queuedFrames * 1_000_000L) / sampleRate
                        queuedFrames += alignedBytes / bytesPerFrame
                        encoder.queueInputBuffer(encInIdx, 0, alignedBytes, ptsUs, 0)
                        if (alignedBytes < chunk.size) {
                            pendingPcm.addFirst(chunk.copyOfRange(alignedBytes, chunk.size))
                        }
                    } else {
                        encoder.queueInputBuffer(encInIdx, 0, 0, (queuedFrames * 1_000_000L) / sampleRate, 0)
                    }
                }

                if (!encInputEos && (decOutputEos || queuedFrames >= maxOutFrames) && pendingPcm.isEmpty()) {
                    val encInIdx = encoder.dequeueInputBuffer(2_000)
                    if (encInIdx >= 0) {
                        encoder.queueInputBuffer(
                            encInIdx,
                            0,
                            0,
                            (queuedFrames * 1_000_000L) / sampleRate,
                            MediaCodec.BUFFER_FLAG_END_OF_STREAM
                        )
                        encInputEos = true
                    }
                }

                drainEncoder()
            }

            if (muxerStarted) {
                muxer.stop()
            }
            muxer.release()
            muxer = null
        } finally {
            try { decoder?.stop() } catch (_: Exception) {}
            try { decoder?.release() } catch (_: Exception) {}
            try { encoder?.stop() } catch (_: Exception) {}
            try { encoder?.release() } catch (_: Exception) {}
            try { extractor?.release() } catch (_: Exception) {}
            if (muxer != null) {
                try { if (muxerStarted) muxer.stop() } catch (_: Exception) {}
                try { muxer.release() } catch (_: Exception) {}
            }
        }
    }

    private fun saveVideoToGallery(sourceMp4: File, fileName: String): Pair<String, String> {
        val safeName = if (fileName.endsWith(".mp4", ignoreCase = true)) fileName else "$fileName.mp4"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Video.Media.DISPLAY_NAME, safeName)
                put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                put(MediaStore.Video.Media.RELATIVE_PATH, "${Environment.DIRECTORY_MOVIES}/CheatMusic")
                put(MediaStore.Video.Media.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("Could not create MediaStore entry for video.")
            resolver.openOutputStream(uri)?.use { out ->
                FileInputStream(sourceMp4).use { inp -> inp.copyTo(out) }
            } ?: throw IllegalStateException("Could not write exported video stream.")
            values.clear()
            values.put(MediaStore.Video.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            return Pair(uri.toString(), "Movies/CheatMusic/$safeName")
        } else {
            @Suppress("DEPRECATION")
            val moviesDir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES),
                "CheatMusic"
            )
            moviesDir.mkdirs()
            val outFile = File(moviesDir, safeName)
            FileInputStream(sourceMp4).use { inp ->
                FileOutputStream(outFile).use { out -> inp.copyTo(out) }
            }
            return Pair(Uri.fromFile(outFile).toString(), outFile.absolutePath)
        }
    }
}
