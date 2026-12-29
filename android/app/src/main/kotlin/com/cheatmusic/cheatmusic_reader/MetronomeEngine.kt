package com.cheatmusic.cheatmusic_reader

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.PI
import kotlin.math.exp
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Sample-accurate native Android metronome using a streaming [AudioTrack].
 *
 * Because the audio DAC hardware clock paces PCM samples directly with a fractional sample
 * accumulator, beat intervals stay drift-free across tempo/time-signature/volume changes while
 * emitting beat indices back to Flutter.
 */
class MetronomeEngine {
    companion object {
        private const val SAMPLE_RATE = 44100
        private const val CLICK_SAMPLES = 1323 // ~30 ms woodblock click
        private const val CHUNK_SAMPLES = 1024 // ~23 ms responsive write slices
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val running = AtomicBoolean(false)
    private val sessionGen = AtomicInteger(0)

    @Volatile private var bpm: Int = 100
    @Volatile private var beatsPerMeasure: Int = 4
    @Volatile private var accentFirst: Boolean = true
    @Volatile private var volume: Float = 0.85f
    @Volatile private var soundEnabled: Boolean = true
    @Volatile private var beatSink: EventChannel.EventSink? = null
    @Volatile private var activeTrack: AudioTrack? = null

    private var workerThread: Thread? = null
    private val accentClick: ShortArray = synthesizeClick(primaryHz = 1320.0, overtoneHz = 2640.0, decay = 135.0)
    private val normalClick: ShortArray = synthesizeClick(primaryHz = 880.0, overtoneHz = 1760.0, decay = 160.0)

    private fun synthesizeClick(primaryHz: Double, overtoneHz: Double, decay: Double): ShortArray {
        val out = ShortArray(CLICK_SAMPLES)
        val attackSamples = 44 // 1 ms smooth fade-in
        for (i in 0 until CLICK_SAMPLES) {
            val t = i.toDouble() / SAMPLE_RATE.toDouble()
            val attack = if (i < attackSamples) i.toDouble() / attackSamples.toDouble() else 1.0
            val env = attack * exp(-t * decay)
            val wave = sin(2.0 * PI * primaryHz * t) + 0.30 * sin(2.0 * PI * overtoneHz * t)
            val scaled = (wave * env * 24000.0).roundToInt().coerceIn(-32767, 32767)
            out[i] = scaled.toShort()
        }
        return out
    }

    fun setBeatSink(sink: EventChannel.EventSink?) {
        beatSink = sink
    }

    fun updateConfig(
        bpm: Int? = null,
        beatsPerMeasure: Int? = null,
        accentFirst: Boolean? = null,
        volume: Float? = null,
        soundEnabled: Boolean? = null
    ) {
        if (bpm != null) this.bpm = bpm.coerceIn(30, 240)
        if (beatsPerMeasure != null) this.beatsPerMeasure = beatsPerMeasure.coerceIn(1, 12)
        if (accentFirst != null) this.accentFirst = accentFirst
        if (volume != null) this.volume = volume.coerceIn(0f, 1f)
        if (soundEnabled != null) this.soundEnabled = soundEnabled
    }

    fun start(
        bpm: Int,
        beatsPerMeasure: Int,
        accentFirst: Boolean,
        volume: Float,
        soundEnabled: Boolean
    ): Boolean {
        stop()
        updateConfig(bpm, beatsPerMeasure, accentFirst, volume, soundEnabled)

        val minBuf = AudioTrack.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        if (minBuf <= 0) {
            return false
        }
        val bufferBytes = maxOf(minBuf, CHUNK_SAMPLES * 4)
        val track = try {
            AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build()
                )
                .setBufferSizeInBytes(bufferBytes)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
        } catch (_: Throwable) {
            return false
        }

        if (track.state != AudioTrack.STATE_INITIALIZED) {
            try { track.release() } catch (_: Throwable) {}
            return false
        }

        val myGen = sessionGen.incrementAndGet()
        activeTrack = track
        running.set(true)

        val thread = Thread({
            try {
                Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
            } catch (_: Throwable) {
            }

            val chunk = ShortArray(CHUNK_SAMPLES)
            var beatIndex = 0
            var fractionalSamples = 0.0
            try {
                track.play()
                while (running.get()) {
                    val startBpm = this.bpm.coerceIn(30, 240)
                    val totalBeats = this.beatsPerMeasure.coerceIn(1, 12)
                    val currentBeat = beatIndex % totalBeats
                    val isAccented = this.accentFirst && currentBeat == 0
                    val clickTemplate = if (isAccented) accentClick else normalClick

                    val exactBeatSamples = (SAMPLE_RATE * 60.0) / startBpm.toDouble()
                    fractionalSamples += exactBeatSamples
                    var samplesInBeat = maxOf(CLICK_SAMPLES + 1, fractionalSamples.toInt())
                    fractionalSamples -= samplesInBeat

                    val emittedBeat = currentBeat
                    mainHandler.post {
                        if (running.get() && sessionGen.get() == myGen) {
                            try {
                                beatSink?.success(emittedBeat)
                            } catch (_: Throwable) {
                            }
                        }
                    }

                    var written = 0
                    var zeroWrites = 0
                    while (written < samplesInBeat && running.get()) {
                        // Respond immediately to mid-beat volume/mute/BPM changes.
                        val liveBpm = this.bpm.coerceIn(30, 240)
                        if (liveBpm != startBpm) {
                            val liveTarget = maxOf(
                                CLICK_SAMPLES + 1,
                                ((SAMPLE_RATE * 60.0) / liveBpm.toDouble()).roundToInt()
                            )
                            samplesInBeat = liveTarget
                            fractionalSamples = 0.0
                            if (written >= samplesInBeat) break
                        }
                        val gain = if (this.soundEnabled) this.volume.coerceIn(0f, 1f) else 0f
                        val remaining = samplesInBeat - written
                        val count = min(CHUNK_SAMPLES, remaining)
                        for (i in 0 until count) {
                            val pos = written + i
                            chunk[i] = if (pos < clickTemplate.size && gain > 0.001f) {
                                (clickTemplate[pos] * gain).roundToInt().coerceIn(-32767, 32767).toShort()
                            } else {
                                0
                            }
                        }
                        val res = track.write(chunk, 0, count)
                        if (res < 0) {
                            running.set(false)
                            break
                        }
                        if (res == 0) {
                            zeroWrites++
                            if (zeroWrites > 20) break
                            try { Thread.sleep(5) } catch (_: InterruptedException) { break }
                        } else {
                            zeroWrites = 0
                            written += res
                        }
                    }
                    beatIndex = (currentBeat + 1) % totalBeats
                }
            } catch (_: Throwable) {
            } finally {
                if (activeTrack === track) {
                    activeTrack = null
                }
                try {
                    track.pause()
                    track.flush()
                    track.stop()
                } catch (_: Throwable) {
                }
                try {
                    track.release()
                } catch (_: Throwable) {
                }
            }
        }, "CheatMusicMetronome")
        workerThread = thread
        thread.start()
        return true
    }

    fun stop() {
        sessionGen.incrementAndGet()
        running.set(false)
        val track = activeTrack
        if (track != null) {
            try {
                track.pause()
                track.flush()
                track.stop()
            } catch (_: Throwable) {
            }
        }
        val t = workerThread
        workerThread = null
        if (t != null && t !== Thread.currentThread()) {
            try {
                t.join(300)
            } catch (_: InterruptedException) {
            }
        }
    }
}
