package com.cheatmusic.cheatmusic_reader

import android.content.Context
import android.content.pm.PackageManager
import android.media.midi.MidiDevice
import android.media.midi.MidiDeviceInfo
import android.media.midi.MidiManager
import android.media.midi.MidiOutputPort
import android.media.midi.MidiReceiver
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Native Android USB / Bluetooth MIDI input bridge using [MidiManager].
 *
 * Automatically opens all connected MIDI devices that expose output ports (i.e. keyboards
 * sending notes to this app), hot-plugs newly attached devices via [MidiManager.DeviceCallback],
 * parses running-status MIDI byte streams into clean Note On / Note Off maps, and streams them
 * over [EventChannel].
 */
class MidiInputBridge(private val context: Context) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val midiManager: MidiManager? =
        if (context.packageManager.hasSystemFeature(PackageManager.FEATURE_MIDI)) {
            context.getSystemService(Context.MIDI_SERVICE) as? MidiManager
        } else {
            null
        }

    private data class OpenConnection(
        val info: MidiDeviceInfo,
        val device: MidiDevice,
        val ports: List<MidiOutputPort>,
        val name: String
    )

    private val openConnections = ConcurrentHashMap<Int, OpenConnection>()
    private val openingIds = ConcurrentHashMap.newKeySet<Int>()
    private val sessionGen = AtomicInteger(0)
    private var deviceCallback: MidiManager.DeviceCallback? = null

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    @Volatile
    private var listening = false

    fun isSupported(): Boolean = midiManager != null

    fun listInputDeviceNames(): List<String> {
        val mgr = midiManager ?: return emptyList()
        return getAllDeviceInfos(mgr)
            .filter { it.outputPortCount > 0 }
            .map { deviceDisplayName(it) }
            .distinct()
    }

    fun startListening(sink: EventChannel.EventSink) {
        stopListening()
        val mgr = midiManager
        if (mgr == null) {
            mainHandler.post {
                try {
                    sink.error("MIDI_UNSUPPORTED", "This Android device does not support MIDI.", null)
                } catch (_: Exception) {}
            }
            return
        }

        val myGen = sessionGen.incrementAndGet()
        eventSink = sink
        listening = true

        val cb = object : MidiManager.DeviceCallback() {
            override fun onDeviceAdded(device: MidiDeviceInfo) {
                if (listening && sessionGen.get() == myGen && device.outputPortCount > 0) {
                    openDevice(mgr, device, myGen)
                }
            }

            override fun onDeviceRemoved(device: MidiDeviceInfo) {
                openingIds.remove(device.id)
                closeDeviceById(device.id)
                emitDeviceList(myGen)
            }
        }
        deviceCallback = cb
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            mgr.registerDeviceCallback(
                MidiManager.TRANSPORT_MIDI_BYTE_STREAM,
                { r -> mainHandler.post(r) },
                cb
            )
        } else {
            @Suppress("DEPRECATION")
            mgr.registerDeviceCallback(cb, mainHandler)
        }

        // Open all currently attached MIDI keyboards/controllers.
        val infos = getAllDeviceInfos(mgr).filter { it.outputPortCount > 0 }
        if (infos.isEmpty()) {
            emitDeviceList(myGen)
        } else {
            for (info in infos) {
                openDevice(mgr, info, myGen)
            }
        }
    }

    fun stopListening() {
        sessionGen.incrementAndGet()
        listening = false
        eventSink = null
        openingIds.clear()
        val cb = deviceCallback
        deviceCallback = null
        if (cb != null) {
            try {
                midiManager?.unregisterDeviceCallback(cb)
            } catch (_: Exception) {}
        }
        for (id in openConnections.keys.toList()) {
            closeDeviceById(id)
        }
        openConnections.clear()
    }

    private fun getAllDeviceInfos(mgr: MidiManager): List<MidiDeviceInfo> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            mgr.getDevicesForTransport(MidiManager.TRANSPORT_MIDI_BYTE_STREAM).toList()
        } else {
            @Suppress("DEPRECATION")
            mgr.devices.toList()
        }
    }

    private fun deviceDisplayName(info: MidiDeviceInfo): String {
        val props = info.properties
        val name = props.getString(MidiDeviceInfo.PROPERTY_NAME)?.trim()
        if (!name.isNullOrEmpty()) return name
        val product = props.getString(MidiDeviceInfo.PROPERTY_PRODUCT)?.trim()
        if (!product.isNullOrEmpty()) return product
        val manufacturer = props.getString(MidiDeviceInfo.PROPERTY_MANUFACTURER)?.trim()
        if (!manufacturer.isNullOrEmpty()) return manufacturer
        return "MIDI Device #${info.id}"
    }

    private fun openDevice(mgr: MidiManager, info: MidiDeviceInfo, myGen: Int) {
        if (openConnections.containsKey(info.id) || !openingIds.add(info.id)) return
        val name = deviceDisplayName(info)
        mgr.openDevice(
            info,
            { device ->
                openingIds.remove(info.id)
                if (device == null || !listening || sessionGen.get() != myGen) {
                    try { device?.close() } catch (_: Exception) {}
                    return@openDevice
                }
                if (openConnections.containsKey(info.id)) {
                    try { device.close() } catch (_: Exception) {}
                    return@openDevice
                }
                val ports = mutableListOf<MidiOutputPort>()
                for (portIdx in 0 until info.outputPortCount) {
                    val port = device.openOutputPort(portIdx) ?: continue
                    // Dedicated parser per output port so running status never interleaves across ports.
                    val parser = MidiStreamParser { isNoteOn, note, velocity, channel ->
                        emitNoteEvent(myGen, isNoteOn, note, velocity, channel, name)
                    }
                    port.connect(object : MidiReceiver() {
                        override fun onSend(msg: ByteArray, offset: Int, count: Int, timestamp: Long) {
                            if (listening && sessionGen.get() == myGen) {
                                parser.feed(msg, offset, count)
                            }
                        }
                    })
                    ports.add(port)
                }
                if (ports.isEmpty()) {
                    try { device.close() } catch (_: Exception) {}
                } else {
                    val prev = openConnections.putIfAbsent(
                        info.id,
                        OpenConnection(info, device, ports, name)
                    )
                    if (prev != null) {
                        for (p in ports) {
                            try { p.close() } catch (_: Exception) {}
                        }
                        try { device.close() } catch (_: Exception) {}
                    } else {
                        emitDeviceList(myGen)
                    }
                }
            },
            mainHandler
        )
    }

    private fun closeDeviceById(id: Int) {
        val conn = openConnections.remove(id) ?: return
        for (port in conn.ports) {
            try { port.close() } catch (_: Exception) {}
        }
        try { conn.device.close() } catch (_: Exception) {}
    }

    private fun emitDeviceList(myGen: Int) {
        val sink = eventSink ?: return
        val names = openConnections.values.map { it.name }.distinct()
        mainHandler.post {
            if (listening && sessionGen.get() == myGen && eventSink === sink) {
                try {
                    sink.success(mapOf("type" to "devices", "devices" to names))
                } catch (_: Exception) {}
            }
        }
    }

    private fun emitNoteEvent(
        myGen: Int,
        isNoteOn: Boolean,
        note: Int,
        velocity: Int,
        channel: Int,
        deviceName: String
    ) {
        val sink = eventSink ?: return
        val payload = mapOf(
            "type" to if (isNoteOn) "note_on" else "note_off",
            "note" to note,
            "velocity" to velocity,
            "channel" to channel,
            "device" to deviceName,
            "timestampMs" to System.currentTimeMillis()
        )
        mainHandler.post {
            if (listening && sessionGen.get() == myGen && eventSink === sink) {
                try {
                    sink.success(payload)
                } catch (_: Exception) {}
            }
        }
    }

    /**
     * Stateful MIDI 1.0 byte-stream parser handling running status, SysEx skipping,
     * real-time messages, and 1/2/3-byte channel voice messages.
     */
    private class MidiStreamParser(
        private val onNote: (isNoteOn: Boolean, note: Int, velocity: Int, channel: Int) -> Unit
    ) {
        private var runningStatus = 0
        private var inSysEx = false
        private var expectedDataBytes = 0
        private var dataIndex = 0
        private val dataBytes = IntArray(2)

        @Synchronized
        fun feed(buf: ByteArray, offset: Int, count: Int) {
            val end = (offset + count).coerceAtMost(buf.size)
            for (i in offset until end) {
                val b = buf[i].toInt() and 0xFF
                // System Real-Time messages (0xF8..0xFF) can appear anywhere and don't affect running status.
                if (b >= 0xF8) continue

                if (b == 0xF0) {
                    inSysEx = true
                    runningStatus = 0
                    dataIndex = 0
                    expectedDataBytes = 0
                    continue
                }
                if (b == 0xF7) {
                    inSysEx = false
                    continue
                }
                if (inSysEx) {
                    if ((b and 0x80) != 0) {
                        inSysEx = false
                    } else {
                        continue
                    }
                }

                if ((b and 0x80) != 0) {
                    // Status byte
                    dataIndex = 0
                    if (b < 0xF0) {
                        runningStatus = b
                        expectedDataBytes = dataLengthForStatus(b)
                    } else {
                        runningStatus = 0
                        expectedDataBytes = when (b) {
                            0xF1, 0xF3 -> 1
                            0xF2 -> 2
                            else -> 0
                        }
                    }
                } else {
                    // Data byte
                    if (expectedDataBytes == 0) continue
                    dataBytes[dataIndex++] = b
                    if (dataIndex >= expectedDataBytes) {
                        if (runningStatus != 0) {
                            val cmd = runningStatus and 0xF0
                            val ch = runningStatus and 0x0F
                            if (cmd == 0x90) {
                                val note = dataBytes[0]
                                val vel = dataBytes[1]
                                onNote(vel > 0, note, vel, ch)
                            } else if (cmd == 0x80) {
                                val note = dataBytes[0]
                                val vel = dataBytes[1]
                                onNote(false, note, vel, ch)
                            }
                        }
                        dataIndex = 0
                    }
                }
            }
        }

        private fun dataLengthForStatus(status: Int): Int {
            return when (status and 0xF0) {
                0xC0, 0xD0 -> 1
                0x80, 0x90, 0xA0, 0xB0, 0xE0 -> 2
                else -> 0
            }
        }
    }
}
