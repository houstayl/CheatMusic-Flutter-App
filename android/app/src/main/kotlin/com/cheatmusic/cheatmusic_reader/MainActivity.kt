package com.cheatmusic.cheatmusic_reader

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        private const val MIC_PCM_CHANNEL = "com.cheatmusic.cheatmusic_reader/mic_pcm"
        private const val MIDI_CHANNEL = "com.cheatmusic.cheatmusic_reader/midi"
        private const val MIDI_EVENTS_CHANNEL = "com.cheatmusic.cheatmusic_reader/midi_events"
        private const val LINKS_CHANNEL = "com.cheatmusic.cheatmusic_reader/links"
        private const val AUDIO_SYNC_CHANNEL = "com.cheatmusic.cheatmusic_reader/audio_sync"
        private const val EXPORT_PROGRESS_CHANNEL = "com.cheatmusic.cheatmusic_reader/export_progress"
        private const val SAMPLE_RATE = 22050
        private const val HOP_SAMPLES = 1024 // ~46.4 ms per frame
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val isRecording = AtomicBoolean(false)
    private var audioRecord: AudioRecord? = null
    private var recordThread: Thread? = null
    private lateinit var audioScoreEngine: AudioScoreEngine
    private lateinit var videoExporter: ScrollingVideoExporter
    private lateinit var midiInputBridge: MidiInputBridge

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        audioScoreEngine = AudioScoreEngine(this)
        videoExporter = ScrollingVideoExporter(this)
        midiInputBridge = MidiInputBridge(this)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_SYNC_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "decodeAudioToPcm" -> {
                        val audioPath = call.argument<String>("audioPath")
                        val outPath = call.argument<String>("outputPcmPath")
                        if (audioPath.isNullOrBlank() || outPath.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing audioPath or outputPcmPath", null)
                        } else {
                            audioScoreEngine.decodeAudioToPcmFile(audioPath, outPath, result)
                        }
                    }
                    "loadAudio" -> {
                        val audioPath = call.argument<String>("audioPath")
                        if (audioPath.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing audioPath", null)
                        } else {
                            try {
                                result.success(audioScoreEngine.loadAudio(audioPath))
                            } catch (e: Exception) {
                                result.error("AUDIO_LOAD_ERROR", e.message, null)
                            }
                        }
                    }
                    "playAudio" -> result.success(audioScoreEngine.playAudio())
                    "pauseAudio" -> result.success(audioScoreEngine.pauseAudio())
                    "seekAudio" -> {
                        val posMs = call.argument<Int>("positionMs") ?: 0
                        result.success(audioScoreEngine.seekAudio(posMs))
                    }
                    "setPlaybackSpeed" -> {
                        val speed = (call.argument<Number>("speed"))?.toFloat() ?: 1.0f
                        result.success(audioScoreEngine.setPlaybackSpeed(speed))
                    }
                    "getAudioPosition" -> result.success(audioScoreEngine.getAudioPosition())
                    "stopAudio" -> {
                        audioScoreEngine.releasePlayer()
                        result.success(true)
                    }
                    "exportVideo" -> {
                        @Suppress("UNCHECKED_CAST")
                        val args = call.arguments as? Map<String, Any?> ?: emptyMap()
                        videoExporter.exportVideo(args, result)
                    }
                    "cancelExport" -> {
                        videoExporter.cancelExport()
                        result.success(true)
                    }
                    "openVideo" -> {
                        val uri = call.argument<String>("uri") ?: ""
                        result.success(audioScoreEngine.openVideo(uri))
                    }
                    "shareVideo" -> {
                        val uri = call.argument<String>("uri") ?: ""
                        val title = call.argument<String>("title") ?: "CheatMusic Scrolling Score"
                        result.success(audioScoreEngine.shareVideo(uri, title))
                    }
                    "saveDiagnosticFile" -> {
                        val sourcePath = call.argument<String>("sourcePath") ?: ""
                        val fileName = call.argument<String>("fileName") ?: "mic_follow_report.zip"
                        if (sourcePath.isBlank()) {
                            result.error("INVALID_ARGS", "Missing sourcePath", null)
                        } else {
                            try {
                                result.success(audioScoreEngine.saveDiagnosticFile(sourcePath, fileName))
                            } catch (e: Exception) {
                                result.error("SAVE_DIAG_ERROR", e.message, null)
                            }
                        }
                    }
                    "shareDiagnosticFile" -> {
                        val uri = call.argument<String>("uri") ?: ""
                        val title = call.argument<String>("title") ?: "CheatMusic Mic Follow Report"
                        result.success(audioScoreEngine.shareDiagnosticFile(uri, title))
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EXPORT_PROGRESS_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    videoExporter.setProgressSink(events)
                }

                override fun onCancel(arguments: Any?) {
                    videoExporter.setProgressSink(null)
                }
            })
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LINKS_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "openUrl") {
                    val url = call.argument<String>("url")
                    if (url.isNullOrBlank()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    try {
                        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                } else {
                    result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, MIC_PCM_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    if (events == null) return
                    startMicStream(events)
                }

                override fun onCancel(arguments: Any?) {
                    stopMicStream()
                }
            })
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MIDI_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isSupported" -> result.success(midiInputBridge.isSupported())
                    "listDevices" -> result.success(midiInputBridge.listInputDeviceNames())
                    else -> result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, MIDI_EVENTS_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    if (events == null) return
                    midiInputBridge.startListening(events)
                }

                override fun onCancel(arguments: Any?) {
                    midiInputBridge.stopListening()
                }
            })
    }

    private fun startMicStream(events: EventChannel.EventSink) {
        stopMicStream()

        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            mainHandler.post {
                events.error("PERMISSION_DENIED", "Microphone permission not granted.", null)
            }
            return
        }

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        if (minBuf <= 0) {
            mainHandler.post {
                events.error("AUDIO_INIT_ERROR", "Unsupported audio format ($minBuf).", null)
            }
            return
        }

        val chunkBytes = HOP_SAMPLES * 2
        val bufferSize = maxOf(minBuf * 2, chunkBytes * 4)

        val recorder = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferSize
            )
        } catch (e: Exception) {
            mainHandler.post {
                events.error("AUDIO_INIT_ERROR", "Could not initialize AudioRecord: ${e.message}", null)
            }
            return
        }

        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release()
            mainHandler.post {
                events.error("AUDIO_INIT_ERROR", "AudioRecord failed to initialize.", null)
            }
            return
        }

        audioRecord = recorder
        isRecording.set(true)
        try {
            recorder.startRecording()
        } catch (e: Exception) {
            stopMicStream()
            mainHandler.post {
                events.error("AUDIO_START_ERROR", "Failed to start recording: ${e.message}", null)
            }
            return
        }

        val thread = Thread {
            val buf = ByteArray(chunkBytes)
            while (isRecording.get()) {
                val read = try {
                    recorder.read(buf, 0, buf.size)
                } catch (_: Exception) {
                    -1
                }
                if (read > 0 && isRecording.get()) {
                    val copy = buf.copyOf(read)
                    mainHandler.post {
                        if (isRecording.get()) {
                            events.success(copy)
                        }
                    }
                } else if (read < 0) {
                    break
                }
            }
        }
        thread.name = "CheatMusicMicPcmThread"
        thread.priority = Thread.NORM_PRIORITY + 1
        recordThread = thread
        thread.start()
    }

    private fun stopMicStream() {
        isRecording.set(false)
        val rec = audioRecord
        audioRecord = null
        if (rec != null) {
            try {
                if (rec.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                    rec.stop()
                }
            } catch (_: Exception) {}
            try {
                rec.release()
            } catch (_: Exception) {}
        }
        val t = recordThread
        recordThread = null
        if (t != null && t.isAlive) {
            try {
                t.join(200)
            } catch (_: Exception) {}
        }
    }

    override fun onDestroy() {
        stopMicStream()
        if (::midiInputBridge.isInitialized) {
            midiInputBridge.stopListening()
        }
        if (::audioScoreEngine.isInitialized) {
            audioScoreEngine.releasePlayer()
        }
        if (::videoExporter.isInitialized) {
            videoExporter.cancelExport()
        }
        super.onDestroy()
    }
}
