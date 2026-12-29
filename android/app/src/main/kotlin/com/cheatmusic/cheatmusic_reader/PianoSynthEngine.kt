package com.cheatmusic.cheatmusic_reader

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Process
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.math.tanh

/**
 * Lightweight polyphonic native Android piano synthesizer using a streaming [AudioTrack].
 *
 * Requires zero external audio assets or soundfont files and auto-sleeps during silence.
 */
class PianoSynthEngine {
    companion object {
        private const val SAMPLE_RATE = 44100
        private const val CHUNK_SAMPLES = 512 // ~11.6 ms low-latency audio buffer
        private const val MAX_VOICES = 20
        private const val IDLE_SILENCE_CHUNKS = 130 // ~1.5 s of silence -> pause thread
    }

    private data class VoiceRequest(
        val midi: Int,
        val freqHz: Double,
        val velocity: Double,
        val sustainSamples: Int,
        val decayRate: Double,
        val brightness: Double
    )

    private class Voice(req: VoiceRequest) {
        val midi: Int = req.midi
        val velocity: Double = req.velocity
        val sustainSamples: Int = req.sustainSamples
        val brightness: Double = req.brightness

        // Precomputed per-sample phasor rotation & multiplicative decay factors
        // so the inner audio loop executes zero transcendental math calls.
        val stepCos: Double
        val stepSin: Double
        val envDecayStep: Double
        val upperDecayStep: Double

        var cosP: Double = 1.0
        var sinP: Double = 0.0
        var envDecay: Double = 1.0
        var upperDecay: Double = 1.0

        var samplePos: Int = 0
        var releasing: Boolean = false
        var releaseStartSample: Int = 0
        var finished: Boolean = false

        init {
            val omega = (2.0 * PI * req.freqHz) / SAMPLE_RATE.toDouble()
            stepCos = cos(omega)
            stepSin = sin(omega)
            envDecayStep = exp(-req.decayRate / SAMPLE_RATE.toDouble())
            upperDecayStep = exp(-(req.decayRate * 2.2) / SAMPLE_RATE.toDouble())
        }

        fun renormalizePhasor() {
            val norm = sqrt(cosP * cosP + sinP * sinP)
            if (norm > 1e-9) {
                cosP /= norm
                sinP /= norm
            } else {
                cosP = 1.0
                sinP = 0.0
            }
        }
    }

    private val pendingVoices = ConcurrentLinkedQueue<VoiceRequest>()
    private val clearRequested = AtomicBoolean(false)
    private val running = AtomicBoolean(false)
    private var workerThread: Thread? = null
    @Volatile
    private var activeTrack: AudioTrack? = null
    private val lock = Any()

    fun playChord(midis: List<Int>, durationMs: Int, velocity: Double) {
        if (midis.isEmpty()) return
        val clampedVel = velocity.coerceIn(0.1, 1.0)
        val clampedDurMs = durationMs.coerceIn(120, 6000)
        val sustainSamples = ((SAMPLE_RATE * clampedDurMs) / 1000.0).roundToInt()

        synchronized(lock) {
            for (rawMidi in midis) {
                val midi = rawMidi.coerceIn(21, 108)
                val freq = 440.0 * 2.0.pow((midi - 69) / 12.0)
                // Higher piano strings decay faster and carry slightly gentler upper partials.
                val pitchNorm = ((midi - 21) / 87.0).coerceIn(0.0, 1.0)
                val decayRate = 1.45 + pitchNorm * 3.2
                val brightness = (1.0 - pitchNorm * 0.55).coerceIn(0.35, 1.0)

                pendingVoices.add(
                    VoiceRequest(
                        midi = midi,
                        freqHz = freq,
                        velocity = clampedVel,
                        sustainSamples = sustainSamples,
                        decayRate = decayRate,
                        brightness = brightness
                    )
                )
            }
            ensureWorkerRunningLocked()
        }
    }

    fun stopAll() {
        val t: Thread?
        synchronized(lock) {
            pendingVoices.clear()
            clearRequested.set(true)
            running.set(false)
            t = workerThread
            workerThread = null
        }
        try {
            activeTrack?.pause()
            activeTrack?.flush()
            activeTrack?.stop()
        } catch (_: Throwable) {
        }
        if (t != null && t !== Thread.currentThread()) {
            try {
                t.join(250)
            } catch (_: InterruptedException) {
            }
        }
    }

    private fun ensureWorkerRunningLocked() {
        if (running.get() && workerThread?.isAlive == true) return
        clearRequested.set(false)
        running.set(true)
        val thread = Thread({
            renderLoop()
        }, "CheatMusicPianoSynth")
        workerThread = thread
        thread.start()
    }

    private fun renderLoop() {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        } catch (_: Throwable) {
        }

        val minBuf = AudioTrack.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        if (minBuf <= 0) {
            synchronized(lock) {
                running.set(false)
                if (workerThread === Thread.currentThread()) workerThread = null
            }
            return
        }

        val bufferBytes = maxOf(minBuf, CHUNK_SAMPLES * 4)
        val track = try {
            AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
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
            synchronized(lock) {
                running.set(false)
                if (workerThread === Thread.currentThread()) workerThread = null
            }
            return
        }

        if (track.state != AudioTrack.STATE_INITIALIZED) {
            try { track.release() } catch (_: Throwable) {}
            synchronized(lock) {
                running.set(false)
                if (workerThread === Thread.currentThread()) workerThread = null
            }
            return
        }

        activeTrack = track

        val activeVoices = ArrayList<Voice>(MAX_VOICES)
        val pcm = ShortArray(CHUNK_SAMPLES)
        val attackSamples = 140 // ~3.2 ms warm hammer attack
        val invAttack = 1.0 / attackSamples.toDouble()
        val releaseSamples = 3528 // ~80 ms smooth damper release
        val invRelease = 1.0 / releaseSamples.toDouble()
        var silentChunks = 0

        try {
            track.play()
            while (running.get()) {
                if (clearRequested.getAndSet(false)) {
                    activeVoices.clear()
                }

                // Drain queued voice requests exclusively on the audio thread.
                while (true) {
                    val req = pendingVoices.poll() ?: break
                    for (i in 0 until activeVoices.size) {
                        val existing = activeVoices[i]
                        if (existing.midi == req.midi && !existing.releasing) {
                            existing.releasing = true
                            existing.releaseStartSample = existing.samplePos
                        }
                    }
                    if (activeVoices.size >= MAX_VOICES) {
                        activeVoices.removeAt(0)
                    }
                    activeVoices.add(Voice(req))
                }

                if (activeVoices.isEmpty()) {
                    silentChunks++
                    if (silentChunks >= IDLE_SILENCE_CHUNKS) {
                        var shouldSleep = false
                        synchronized(lock) {
                            if (pendingVoices.isEmpty()) {
                                running.set(false)
                                shouldSleep = true
                            }
                        }
                        if (shouldSleep) break
                        continue
                    }
                    pcm.fill(0)
                    val written = track.write(pcm, 0, CHUNK_SAMPLES)
                    if (written < 0) break
                    continue
                }
                silentChunks = 0

                var anyFinished = false
                for (i in 0 until CHUNK_SAMPLES) {
                    var mix = 0.0
                    for (vi in 0 until activeVoices.size) {
                        val v = activeVoices[vi]
                        if (v.finished) continue
                        val pos = v.samplePos
                        if (!v.releasing && pos >= v.sustainSamples) {
                            v.releasing = true
                            v.releaseStartSample = pos
                        }

                        val attack = if (pos < attackSamples) pos * invAttack else 1.0
                        var env = attack * v.envDecay
                        if (v.releasing) {
                            val relPos = pos - v.releaseStartSample
                            if (relPos >= releaseSamples) {
                                v.finished = true
                                anyFinished = true
                                continue
                            }
                            env *= (1.0 - relPos * invRelease)
                        }
                        if (env < 0.0005 && pos > attackSamples) {
                            v.finished = true
                            anyFinished = true
                            continue
                        }

                        // Harmonic stack 1f..4f via Chebyshev identities on unit phasor (cosP, sinP)
                        val s1 = v.sinP
                        val c1 = v.cosP
                        val s2 = 2.0 * s1 * c1
                        val c2 = 2.0 * c1 * c1 - 1.0
                        val s3 = s1 * (2.0 * c2 + 1.0)
                        val s4 = 2.0 * s2 * c2

                        val b = v.brightness
                        val ud = v.upperDecay
                        val sample =
                            s1 +
                                (0.42 * b) * s2 * (0.55 + 0.45 * ud) +
                                (0.18 * b) * s3 * ud +
                                (0.07 * b) * s4 * ud

                        mix += sample * env * v.velocity * 0.28

                        // Advance phasor & envelopes by one sample
                        val nextCos = c1 * v.stepCos - s1 * v.stepSin
                        val nextSin = s1 * v.stepCos + c1 * v.stepSin
                        v.cosP = nextCos
                        v.sinP = nextSin
                        v.envDecay *= v.envDecayStep
                        v.upperDecay *= v.upperDecayStep
                        v.samplePos = pos + 1
                    }
                    // Gentle soft-clipping limiter keeps dense chords warm and distortion-free.
                    val limited = tanh(mix)
                    pcm[i] = (limited * 29000.0).roundToInt().coerceIn(-32767, 32767).toShort()
                }

                // Prune finished voices only when needed, and renormalize phasors once per chunk.
                if (anyFinished) {
                    var writeIdx = 0
                    for (readIdx in 0 until activeVoices.size) {
                        val v = activeVoices[readIdx]
                        if (!v.finished) {
                            v.renormalizePhasor()
                            activeVoices[writeIdx++] = v
                        }
                    }
                    while (activeVoices.size > writeIdx) {
                        activeVoices.removeAt(activeVoices.size - 1)
                    }
                } else {
                    for (vi in 0 until activeVoices.size) {
                        activeVoices[vi].renormalizePhasor()
                    }
                }

                val written = track.write(pcm, 0, CHUNK_SAMPLES)
                if (written < 0) break
            }
        } catch (_: Throwable) {
        } finally {
            activeTrack = null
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
            synchronized(lock) {
                if (workerThread === Thread.currentThread()) {
                    workerThread = null
                }
                // If new notes arrived right as we exited, relaunch immediately.
                if (!pendingVoices.isEmpty() && !clearRequested.get()) {
                    ensureWorkerRunningLocked()
                }
            }
        }
    }
}
