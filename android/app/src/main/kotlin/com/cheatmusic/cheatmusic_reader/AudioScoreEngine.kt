package com.cheatmusic.cheatmusic_reader

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.ceil
import kotlin.math.floor

/**
 * Native Android audio engine for:
 * 1. Fast offline decoding of any audio format (mp3, wav, m4a, aac, ogg, flac) to 22050 Hz mono PCM16.
 * 2. Low-latency stereo MediaPlayer playback with exact position reporting & seeking.
 * 3. Opening and sharing exported MP4 scrolling-score videos & diagnostic ZIPs.
 */
class AudioScoreEngine(private val context: Context) {
    companion object {
        const val TARGET_SAMPLE_RATE = 22050

        fun bytesPerPcmSample(encoding: Int): Int {
            return when (encoding) {
                AudioFormat.ENCODING_PCM_8BIT -> 1
                AudioFormat.ENCODING_PCM_24BIT_PACKED -> 3
                AudioFormat.ENCODING_PCM_32BIT,
                AudioFormat.ENCODING_PCM_FLOAT -> 4
                else -> 2
            }
        }

        fun readPcmSampleFloat(buf: ByteBuffer, encoding: Int): Float {
            return when (encoding) {
                AudioFormat.ENCODING_PCM_8BIT -> ((buf.get().toInt() and 0xFF) - 128) / 128f
                AudioFormat.ENCODING_PCM_24BIT_PACKED -> {
                    val b0 = buf.get().toInt() and 0xFF
                    val b1 = buf.get().toInt() and 0xFF
                    val b2 = buf.get().toInt() // sign-extended top byte
                    val sample24 = (b2 shl 16) or (b1 shl 8) or b0
                    sample24 / 8388608f
                }
                AudioFormat.ENCODING_PCM_32BIT -> buf.int / 2147483648f
                AudioFormat.ENCODING_PCM_FLOAT -> buf.float.coerceIn(-1f, 1f)
                else -> buf.short / 32768f
            }
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val playerLock = Any()
    private var mediaPlayer: MediaPlayer? = null
    private var audioCompleted: Boolean = false
    private var loadedDurationMs: Int = 0
    private var playbackSpeed: Float = 1.0f
    private var loadGeneration: Int = 0

    fun decodeAudioToPcmFile(
        audioPath: String,
        outputPcmPath: String,
        result: MethodChannel.Result
    ) {
        Thread({
            var extractor: MediaExtractor? = null
            var codec: MediaCodec? = null
            var outStream: BufferedOutputStream? = null
            try {
                extractor = MediaExtractor()
                setExtractorDataSource(extractor, audioPath)

                var audioTrackIndex = -1
                var inputFormat: MediaFormat? = null
                for (i in 0 until extractor.trackCount) {
                    val fmt = extractor.getTrackFormat(i)
                    val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                    if (mime.startsWith("audio/")) {
                        audioTrackIndex = i
                        inputFormat = fmt
                        break
                    }
                }
                if (audioTrackIndex < 0 || inputFormat == null) {
                    throw IllegalStateException("No audio track found in selected file.")
                }

                extractor.selectTrack(audioTrackIndex)
                val mime = inputFormat.getString(MediaFormat.KEY_MIME)!!
                var srcSampleRate = if (inputFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                    inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                } else 44100
                var srcChannels = if (inputFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                    inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                } else 1
                var pcmEncoding = if (inputFormat.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                    inputFormat.getInteger(MediaFormat.KEY_PCM_ENCODING)
                } else AudioFormat.ENCODING_PCM_16BIT

                val isRawPcm = mime == MediaFormat.MIMETYPE_AUDIO_RAW
                if (!isRawPcm) {
                    codec = MediaCodec.createDecoderByType(mime)
                    codec.configure(inputFormat, null, null, 0)
                    codec.start()
                }

                val outFile = File(outputPcmPath)
                outFile.parentFile?.mkdirs()
                outStream = BufferedOutputStream(FileOutputStream(outFile), 65536)

                val info = MediaCodec.BufferInfo()
                val rawBuf = if (isRawPcm) ByteBuffer.allocate(32768).order(ByteOrder.LITTLE_ENDIAN) else null
                var sawInputEos = false
                var sawOutputEos = false
                var totalOutSamples = 0L

                // Anti-aliased linear resampler state from srcSampleRate -> TARGET_SAMPLE_RATE
                var srcPos = 0.0
                var prevMono = 0f
                var hasPrev = false
                var lpState = 0f
                val writeBuf = ByteArray(16384)
                var writeIdx = 0

                fun flushWriteBuf() {
                    if (writeIdx > 0) {
                        outStream!!.write(writeBuf, 0, writeIdx)
                        writeIdx = 0
                    }
                }

                fun emitMonoSample(sample: Float) {
                    val clamped = (sample * 32767f).toInt().coerceIn(-32768, 32767)
                    writeBuf[writeIdx++] = (clamped and 0xFF).toByte()
                    writeBuf[writeIdx++] = ((clamped shr 8) and 0xFF).toByte()
                    totalOutSamples++
                    if (writeIdx >= writeBuf.size) {
                        flushWriteBuf()
                    }
                }

                fun processPcmBuffer(slice: ByteBuffer, byteCount: Int) {
                    val channels = srcChannels.coerceAtLeast(1)
                    val bps = bytesPerPcmSample(pcmEncoding)
                    val frameBytes = bps * channels
                    val frameCount = byteCount / frameBytes
                    if (frameCount <= 0) return

                    val step = srcSampleRate.toDouble() / TARGET_SAMPLE_RATE.toDouble()
                    val monoFrames = FloatArray(frameCount)
                    val invCh = 1f / channels.toFloat()

                    // Single-pole anti-aliasing low-pass filter when downsampling.
                    val useLowPass = step > 1.05
                    val alpha = if (useLowPass) {
                        (1.0 / ceil(step)).toFloat().coerceIn(0.15f, 0.85f)
                    } else 1f

                    for (f in 0 until frameCount) {
                        var sum = 0f
                        for (c in 0 until channels) {
                            sum += readPcmSampleFloat(slice, pcmEncoding)
                        }
                        val raw = sum * invCh
                        if (useLowPass) {
                            lpState += alpha * (raw - lpState)
                            monoFrames[f] = lpState
                        } else {
                            monoFrames[f] = raw
                        }
                    }

                    while (srcPos < frameCount) {
                        val i0 = floor(srcPos).toInt()
                        val frac = (srcPos - i0).toFloat()
                        val s0 = when {
                            i0 < 0 -> if (hasPrev) prevMono else monoFrames[0]
                            i0 < frameCount -> monoFrames[i0]
                            else -> monoFrames[frameCount - 1]
                        }
                        val i1 = i0 + 1
                        val s1 = when {
                            i1 < 0 -> if (hasPrev) prevMono else monoFrames[0]
                            i1 < frameCount -> monoFrames[i1]
                            else -> monoFrames[frameCount - 1]
                        }
                        emitMonoSample(s0 + (s1 - s0) * frac)
                        srcPos += step
                    }
                    prevMono = monoFrames[frameCount - 1]
                    hasPrev = true
                    srcPos -= frameCount
                }

                if (isRawPcm) {
                    val buf = rawBuf!!
                    while (true) {
                        buf.clear()
                        val sz = extractor.readSampleData(buf, 0)
                        if (sz < 0) break
                        if (sz > 0) {
                            buf.position(0)
                            buf.limit(sz)
                            processPcmBuffer(buf.slice().order(ByteOrder.LITTLE_ENDIAN), sz)
                        }
                        extractor.advance()
                    }
                } else {
                    val dec = codec!!
                    while (!sawOutputEos) {
                        if (!sawInputEos) {
                            val inIdx = dec.dequeueInputBuffer(10_000)
                            if (inIdx >= 0) {
                                val inBuf = dec.getInputBuffer(inIdx)!!
                                val sampleSize = extractor.readSampleData(inBuf, 0)
                                if (sampleSize < 0) {
                                    dec.queueInputBuffer(
                                        inIdx, 0, 0, 0L,
                                        MediaCodec.BUFFER_FLAG_END_OF_STREAM
                                    )
                                    sawInputEos = true
                                } else {
                                    val pts = extractor.sampleTime
                                    dec.queueInputBuffer(inIdx, 0, sampleSize, pts, 0)
                                    extractor.advance()
                                }
                            }
                        }

                        val outIdx = dec.dequeueOutputBuffer(info, 10_000)
                        when {
                            outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                val outFmt = dec.outputFormat
                                if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                                    srcSampleRate = outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                                }
                                if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                                    srcChannels = outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                                }
                                if (outFmt.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                                    pcmEncoding = outFmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                                }
                            }
                            outIdx >= 0 -> {
                                val outBuf = dec.getOutputBuffer(outIdx)
                                if (outBuf != null && info.size > 0) {
                                    outBuf.position(info.offset)
                                    outBuf.limit(info.offset + info.size)
                                    val slice = outBuf.slice().order(ByteOrder.LITTLE_ENDIAN)
                                    processPcmBuffer(slice, info.size)
                                }
                                dec.releaseOutputBuffer(outIdx, false)
                                if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                    sawOutputEos = true
                                }
                            }
                        }
                    }
                }

                flushWriteBuf()
                outStream.close()
                outStream = null

                val durationMs = (totalOutSamples * 1000L) / TARGET_SAMPLE_RATE
                val payload = mapOf(
                    "durationMs" to durationMs.toInt(),
                    "sampleRate" to TARGET_SAMPLE_RATE,
                    "sampleCount" to totalOutSamples
                )
                mainHandler.post { result.success(payload) }
            } catch (e: Exception) {
                mainHandler.post {
                    result.error("AUDIO_DECODE_ERROR", e.message ?: "Failed to decode audio", null)
                }
            } finally {
                try { outStream?.close() } catch (_: Exception) {}
                try { codec?.stop() } catch (_: Exception) {}
                try { codec?.release() } catch (_: Exception) {}
                try { extractor?.release() } catch (_: Exception) {}
            }
        }, "CheatMusicAudioDecode").start()
    }

    fun loadAudioAsync(audioPath: String, result: MethodChannel.Result) {
        val gen: Int
        synchronized(playerLock) {
            releasePlayerLocked()
            gen = ++loadGeneration
        }
        Thread({
            var player: MediaPlayer? = null
            try {
                player = MediaPlayer()
                player.setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                )
                if (audioPath.startsWith("content://")) {
                    player.setDataSource(context, Uri.parse(audioPath))
                } else {
                    player.setDataSource(audioPath)
                }
                player.prepare()
                val duration = player.duration.coerceAtLeast(0)
                player.setOnCompletionListener {
                    synchronized(playerLock) {
                        if (mediaPlayer === it) {
                            audioCompleted = true
                        }
                    }
                }
                var adopted = false
                synchronized(playerLock) {
                    if (gen == loadGeneration) {
                        mediaPlayer = player
                        audioCompleted = false
                        loadedDurationMs = duration
                        adopted = true
                    }
                }
                if (!adopted) {
                    try { player.release() } catch (_: Exception) {}
                    mainHandler.post {
                        result.error("AUDIO_LOAD_CANCELLED", "Superseded by newer audio load.", null)
                    }
                    return@Thread
                }
                mainHandler.post {
                    result.success(mapOf("durationMs" to duration))
                }
            } catch (e: Exception) {
                try { player?.release() } catch (_: Exception) {}
                mainHandler.post {
                    result.error("AUDIO_LOAD_ERROR", e.message ?: "Failed to load audio", null)
                }
            }
        }, "CheatMusicAudioLoad").start()
    }

    fun playAudio(): Boolean = synchronized(playerLock) {
        val p = mediaPlayer ?: return false
        if (audioCompleted) {
            p.seekTo(0)
            audioCompleted = false
        }
        if (playbackSpeed != 1.0f) {
            try {
                val params = p.playbackParams
                params.speed = playbackSpeed
                p.playbackParams = params
            } catch (_: Exception) {}
        }
        if (!p.isPlaying) {
            p.start()
        }
        true
    }

    fun pauseAudio(): Boolean = synchronized(playerLock) {
        val p = mediaPlayer ?: return false
        if (p.isPlaying) {
            p.pause()
        }
        true
    }

    fun seekAudio(positionMs: Int): Boolean = synchronized(playerLock) {
        val p = mediaPlayer ?: return false
        val clamped = positionMs.coerceIn(0, loadedDurationMs.coerceAtLeast(0))
        audioCompleted = false
        p.seekTo(clamped)
        true
    }

    fun setPlaybackSpeed(speed: Float): Boolean = synchronized(playerLock) {
        val clamped = speed.coerceIn(0.5f, 3.0f)
        playbackSpeed = clamped
        val p = mediaPlayer ?: return true
        try {
            val wasPlaying = p.isPlaying
            val params = p.playbackParams
            params.speed = clamped
            p.playbackParams = params
            if (!wasPlaying && p.isPlaying) {
                p.pause()
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    fun getAudioPosition(): Map<String, Any> = synchronized(playerLock) {
        val p = mediaPlayer
        if (p == null) {
            return mapOf(
                "positionMs" to 0,
                "durationMs" to 0,
                "isPlaying" to false,
                "completed" to false
            )
        }
        val safeDur = loadedDurationMs.coerceAtLeast(0)
        val rawPos = if (audioCompleted) safeDur else p.currentPosition
        val clampedPos = if (safeDur > 0) rawPos.coerceIn(0, safeDur) else rawPos.coerceAtLeast(0)
        mapOf(
            "positionMs" to clampedPos,
            "durationMs" to safeDur,
            "isPlaying" to p.isPlaying,
            "completed" to audioCompleted
        )
    }

    fun releasePlayer() {
        synchronized(playerLock) {
            loadGeneration++
            releasePlayerLocked()
        }
    }

    private fun releasePlayerLocked() {
        val p = mediaPlayer
        mediaPlayer = null
        audioCompleted = false
        loadedDurationMs = 0
        playbackSpeed = 1.0f
        if (p != null) {
            try { if (p.isPlaying) p.stop() } catch (_: Exception) {}
            try { p.release() } catch (_: Exception) {}
        }
    }

    fun openVideo(uriString: String): Boolean {
        return try {
            val uri = Uri.parse(uriString)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "video/mp4")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun shareVideo(uriString: String, title: String): Boolean {
        return try {
            val uri = Uri.parse(uriString)
            val share = Intent(Intent.ACTION_SEND).apply {
                type = "video/mp4"
                putExtra(Intent.EXTRA_STREAM, uri)
                putExtra(Intent.EXTRA_SUBJECT, title)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = Intent.createChooser(share, "Share Scrolling Score Video").apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun saveDiagnosticFileAsync(
        sourcePath: String,
        fileName: String,
        result: MethodChannel.Result
    ) {
        Thread({
            try {
                val res = saveDiagnosticFile(sourcePath, fileName)
                mainHandler.post { result.success(res) }
            } catch (e: Exception) {
                mainHandler.post {
                    result.error("SAVE_DIAG_ERROR", e.message ?: "Failed to save diagnostic file", null)
                }
            }
        }, "CheatMusicDiagSave").start()
    }

    fun saveDiagnosticFile(sourcePath: String, fileName: String): Map<String, String> {
        val src = File(sourcePath)
        if (!src.exists()) {
            throw IllegalArgumentException("Diagnostic zip not found: $sourcePath")
        }
        val cleaned = fileName.replace(Regex("[^a-zA-Z0-9._ -]"), "_").trim()
        val safeName = if (cleaned.endsWith(".zip", ignoreCase = true)) cleaned else "$cleaned.zip"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                put(MediaStore.Downloads.MIME_TYPE, "application/zip")
                put(
                    MediaStore.Downloads.RELATIVE_PATH,
                    "${Environment.DIRECTORY_DOWNLOADS}/CheatMusic Diagnostics"
                )
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("Could not create MediaStore Downloads entry.")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(src).use { inp -> inp.copyTo(out) }
                } ?: throw IllegalStateException("Could not write diagnostic zip to Downloads.")
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            } catch (e: Exception) {
                try { resolver.delete(uri, null, null) } catch (_: Exception) {}
                throw e
            }
            return mapOf(
                "uri" to uri.toString(),
                "displayPath" to "Downloads/CheatMusic Diagnostics/$safeName"
            )
        } else {
            @Suppress("DEPRECATION")
            val dir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                "CheatMusic Diagnostics"
            )
            dir.mkdirs()
            val outFile = File(dir, safeName)
            FileInputStream(src).use { inp ->
                FileOutputStream(outFile).use { out -> inp.copyTo(out) }
            }
            val shareUri = try {
                FileProvider.getUriForFile(
                    context,
                    "${context.packageName}.fileprovider",
                    outFile
                )
            } catch (_: Exception) {
                Uri.fromFile(outFile)
            }
            return mapOf(
                "uri" to shareUri.toString(),
                "displayPath" to outFile.absolutePath
            )
        }
    }

    fun shareDiagnosticFile(uriString: String, title: String): Boolean {
        return try {
            val uri = Uri.parse(uriString)
            val share = Intent(Intent.ACTION_SEND).apply {
                type = "application/zip"
                putExtra(Intent.EXTRA_STREAM, uri)
                putExtra(Intent.EXTRA_SUBJECT, title)
                putExtra(
                    Intent.EXTRA_TEXT,
                    "CheatMusic Mic Follow diagnostic bundle (audio.wav + session.json + summary.txt)."
                )
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = Intent.createChooser(share, "Upload / Share Mic Follow Report").apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun setExtractorDataSource(extractor: MediaExtractor, path: String) {
        if (path.startsWith("content://")) {
            extractor.setDataSource(context, Uri.parse(path), null)
        } else {
            extractor.setDataSource(path)
        }
    }
}
