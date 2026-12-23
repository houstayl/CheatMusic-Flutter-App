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
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.min

/**
 * Native Android audio engine for:
 * 1. Fast offline decoding of any audio format (mp3, wav, m4a, aac, ogg, flac) to 22050 Hz mono PCM16.
 * 2. Low-latency stereo MediaPlayer playback with exact position reporting & seeking.
 * 3. Opening and sharing exported MP4 scrolling-score videos.
 */
class AudioScoreEngine(private val context: Context) {
    companion object {
        const val TARGET_SAMPLE_RATE = 22050
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var mediaPlayer: MediaPlayer? = null
    private var audioCompleted: Boolean = false
    private var loadedDurationMs: Int = 0
    private var playbackSpeed: Float = 1.0f

    fun decodeAudioToPcmFile(
        audioPath: String,
        outputPcmPath: String,
        result: MethodChannel.Result
    ) {
        Thread {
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

                codec = MediaCodec.createDecoderByType(mime)
                codec.configure(inputFormat, null, null, 0)
                codec.start()

                val outFile = File(outputPcmPath)
                outFile.parentFile?.mkdirs()
                outStream = BufferedOutputStream(FileOutputStream(outFile), 65536)

                val info = MediaCodec.BufferInfo()
                var sawInputEos = false
                var sawOutputEos = false
                var totalOutSamples = 0L

                // Linear resampler state from srcSampleRate -> TARGET_SAMPLE_RATE (22050 Hz mono)
                var srcPos = 0.0
                var prevMono = 0f
                var hasPrev = false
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

                while (!sawOutputEos) {
                    if (!sawInputEos) {
                        val inIdx = codec.dequeueInputBuffer(10_000)
                        if (inIdx >= 0) {
                            val inBuf = codec.getInputBuffer(inIdx)!!
                            val sampleSize = extractor.readSampleData(inBuf, 0)
                            if (sampleSize < 0) {
                                codec.queueInputBuffer(
                                    inIdx, 0, 0, 0L,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM
                                )
                                sawInputEos = true
                            } else {
                                val pts = extractor.sampleTime
                                codec.queueInputBuffer(inIdx, 0, sampleSize, pts, 0)
                                extractor.advance()
                            }
                        }
                    }

                    val outIdx = codec.dequeueOutputBuffer(info, 10_000)
                    when {
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            val outFmt = codec.outputFormat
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
                            val outBuf = codec.getOutputBuffer(outIdx)
                            if (outBuf != null && info.size > 0) {
                                outBuf.position(info.offset)
                                outBuf.limit(info.offset + info.size)
                                val slice = outBuf.slice().order(ByteOrder.LITTLE_ENDIAN)
                                val bytesPerSample = if (pcmEncoding == AudioFormat.ENCODING_PCM_FLOAT) 4 else 2
                                val frameBytes = bytesPerSample * srcChannels.coerceAtLeast(1)
                                val frameCount = info.size / frameBytes
                                val step = srcSampleRate.toDouble() / TARGET_SAMPLE_RATE.toDouble()

                                val monoFrames = FloatArray(frameCount)
                                if (pcmEncoding == AudioFormat.ENCODING_PCM_FLOAT) {
                                    for (f in 0 until frameCount) {
                                        var sum = 0f
                                        for (c in 0 until srcChannels) {
                                            sum += slice.float
                                        }
                                        monoFrames[f] = sum / srcChannels
                                    }
                                } else {
                                    for (f in 0 until frameCount) {
                                        var sum = 0f
                                        for (c in 0 until srcChannels) {
                                            sum += slice.short / 32768f
                                        }
                                        monoFrames[f] = sum / srcChannels
                                    }
                                }

                                if (frameCount > 0) {
                                    while (srcPos < frameCount) {
                                        val i0 = srcPos.toInt()
                                        val frac = (srcPos - i0).toFloat()
                                        val s0 = if (i0 == 0 && !hasPrev) {
                                            monoFrames[0]
                                        } else if (i0 < 0) {
                                            prevMono
                                        } else {
                                            monoFrames[i0]
                                        }
                                        val s1 = if (i0 + 1 < frameCount) {
                                            monoFrames[i0 + 1]
                                        } else {
                                            monoFrames[frameCount - 1]
                                        }
                                        emitMonoSample(s0 + (s1 - s0) * frac)
                                        srcPos += step
                                    }
                                    prevMono = monoFrames[frameCount - 1]
                                    hasPrev = true
                                    srcPos -= frameCount
                                }
                            }
                            codec.releaseOutputBuffer(outIdx, false)
                            if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                sawOutputEos = true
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
        }.start()
    }

    fun loadAudio(audioPath: String): Map<String, Any> {
        releasePlayer()
        val player = MediaPlayer()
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
        player.setOnCompletionListener {
            audioCompleted = true
        }
        mediaPlayer = player
        audioCompleted = false
        loadedDurationMs = player.duration
        return mapOf("durationMs" to loadedDurationMs)
    }

    fun playAudio(): Boolean {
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
        return true
    }

    fun pauseAudio(): Boolean {
        val p = mediaPlayer ?: return false
        if (p.isPlaying) {
            p.pause()
        }
        return true
    }

    fun seekAudio(positionMs: Int): Boolean {
        val p = mediaPlayer ?: return false
        val clamped = positionMs.coerceIn(0, loadedDurationMs.coerceAtLeast(0))
        audioCompleted = false
        p.seekTo(clamped)
        return true
    }

    fun setPlaybackSpeed(speed: Float): Boolean {
        val clamped = speed.coerceIn(0.5f, 3.0f)
        playbackSpeed = clamped
        val p = mediaPlayer ?: return true
        return try {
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

    fun getAudioPosition(): Map<String, Any> {
        val p = mediaPlayer
        if (p == null) {
            return mapOf(
                "positionMs" to 0,
                "durationMs" to 0,
                "isPlaying" to false,
                "completed" to false
            )
        }
        val pos = if (audioCompleted) loadedDurationMs else p.currentPosition
        return mapOf(
            "positionMs" to min(pos, loadedDurationMs.coerceAtLeast(pos)),
            "durationMs" to loadedDurationMs,
            "isPlaying" to p.isPlaying,
            "completed" to audioCompleted
        )
    }

    fun releasePlayer() {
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
            resolver.openOutputStream(uri)?.use { out ->
                FileInputStream(src).use { inp -> inp.copyTo(out) }
            } ?: throw IllegalStateException("Could not write diagnostic zip to Downloads.")
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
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
            return mapOf(
                "uri" to Uri.fromFile(outFile).toString(),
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
