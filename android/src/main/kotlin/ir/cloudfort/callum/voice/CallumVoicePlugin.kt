package ir.cloudfort.callum.voice

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.NonNull
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native capture/playback for the Callum voice SDK.
 *
 * Capture: AudioRecord on the VOICE_COMMUNICATION profile (the HAL call
 * path, so platform preprocessing applies where it exists), reading exactly
 * one encoder frame per call so the Dart side never sees partial frames.
 * Individual AudioFX processors are attached per capability and the attach
 * result is reported back — a device without a NoiseSuppressor hears the
 * truth in its effects status, not an assumed success.
 *
 * Playback: a streaming AudioTrack fed by its own thread from a bounded
 * queue, so a Dart-side MethodChannel write never blocks the UI isolate.
 * The queue is already spatially mixed stereo produced by the Dart MixEngine
 * (per-peer equal-power pan + distance falloff + gain slew).
 */
class CallumVoicePlugin : FlutterPlugin, MethodCallHandler, EventChannel.StreamHandler {
    companion object {
        private const val CHANNEL = "callum_voice"
        private const val CAPTURE_EVENTS = "callum_voice/capture"

        /** ~1 s of 48 kHz stereo frames before the oldest tick is dropped. */
        private const val MAX_QUEUED_TICKS = 100
    }

    private lateinit var methodChannel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var appContext: Context? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null

    // ── Capture ──────────────────────────────────────────────────────

    private var recorder: AudioRecord? = null
    private var captureThread: Thread? = null
    private val captureRunning = AtomicBoolean(false)
    private var frameSamples = 960 // 20 ms at 48 kHz until the caller says otherwise

    private var echoCanceler: android.media.audiofx.AcousticEchoCanceler? = null
    private var noiseSuppressor: android.media.audiofx.NoiseSuppressor? = null
    private var gainControl: android.media.audiofx.AutomaticGainControl? = null

    // ── Playback ─────────────────────────────────────────────────────

    private var track: AudioTrack? = null
    private var playbackThread: Thread? = null
    private val playbackRunning = AtomicBoolean(false)
    private val playbackQueue = ConcurrentLinkedQueue<ByteArray>()

    override fun onAttachedToEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        methodChannel = MethodChannel(binding.binaryMessenger, CHANNEL)
        methodChannel.setMethodCallHandler(this)
        eventChannel = EventChannel(binding.binaryMessenger, CAPTURE_EVENTS)
        eventChannel.setStreamHandler(this)
    }

    override fun onDetachedFromEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        stopCaptureNow()
        stopPlaybackNow()
        appContext = null
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
        eventSink = sink
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(@NonNull call: MethodCall, @NonNull result: Result) {
        when (call.method) {
            "getPlatformVersion" -> result.success("Android ${Build.VERSION.RELEASE}")
            "startCapture" -> result.success(startCapture(call))
            "stopCapture" -> {
                stopCaptureNow()
                result.success(null)
            }
            "startPlayback" -> result.success(startPlayback(call))
            "writePlayback" -> {
                val pcm: ByteArray? = call.argument("pcm")
                if (pcm != null) {
                    // Bound the queue so a stalled device cannot grow memory
                    // forever; the oldest 10 ms tick is the one to lose.
                    if (playbackQueue.size >= MAX_QUEUED_TICKS) playbackQueue.poll()
                    playbackQueue.add(pcm)
                }
                result.success(null)
            }
            "stopPlayback" -> {
                stopPlaybackNow()
                result.success(null)
            }
            "setSpeakerphone" -> {
                setSpeakerphone(call.argument<Boolean>("on") ?: false)
                result.success(null)
            }
            "setVolume" -> {
                val v = (call.argument<Double>("volume") ?: 1.0).toFloat()
                track?.setVolume(v.coerceIn(0f, 2f))
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // ── Capture implementation ───────────────────────────────────────

    private fun startCapture(call: MethodCall): Map<String, Any> {
        if (captureRunning.get()) {
            return effectsStatus(started = true, message = "already capturing")
        }

        val sampleRate = (call.argument<Number>("sampleRate") ?: 48000).toInt()
        val frameMs = (call.argument<Number>("frameMs") ?: 20).toInt()
        frameSamples = maxOf(1, sampleRate * frameMs / 1000)
        val wantEcho = call.argument<Boolean>("echoCancellation") ?: true
        val wantNs = call.argument<Boolean>("noiseSuppression") ?: true
        val wantAgc = call.argument<Boolean>("autoGainControl") ?: true
        val on = call.argument<Boolean>("speakerphone") ?: false

        var minBuf = AudioRecord.getMinBufferSize(
            sampleRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT
        )
        if (minBuf <= 0) minBuf = 4096

        val record = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                minBuf * 2
            )
        } catch (e: SecurityException) {
            // RECORD_AUDIO permission not granted yet — the app owns the
            // prompt; report it rather than crash.
            return effectsStatus(started = false, message = "permission denied: ${e.message}")
        }

        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return effectsStatus(started = false, message = "AudioRecord failed to initialize")
        }

        try {
            record.startRecording()
        } catch (e: Exception) {
            record.release()
            return effectsStatus(started = false, message = "startRecording failed: ${e.message}")
        }

        if (on) setSpeakerphone(true)

        recorder = record
        attachEffects(record.audioSessionId, wantEcho, wantNs, wantAgc)
        captureRunning.set(true)

        val thread = Thread({
            val buffer = ShortArray(frameSamples)
            try {
                while (captureRunning.get()) {
                    val read = record.read(buffer, 0, buffer.size)
                    when {
                        read > 0 -> {
                            val bytes = ByteArray(read * 2)
                            ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
                                .asShortBuffer().put(buffer, 0, read)
                            val sink = eventSink
                            if (sink != null) mainHandler.post { sink.success(bytes) }
                        }
                        read < 0 -> Thread.sleep(10) // transient error, keep trying
                    }
                }
            } catch (e: Exception) {
                if (captureRunning.get()) {
                    val sink = eventSink
                    if (sink != null) mainHandler.post { sink.error("capture", e.message, null) }
                }
            }
        }, "CallumAudio-Capture")
        thread.isDaemon = true
        thread.start()
        captureThread = thread

        return effectsStatus(started = true, message = "")
    }

    /**
     * Attach only what this device provides. isAvailable() is a hardware
     * question, so the answer rides back to Dart and shows up in VoiceStats
     * and the honest degraded event, not as an assumed true.
     */
    private fun attachEffects(sessionId: Int, wantEcho: Boolean, wantNs: Boolean, wantAgc: Boolean) {
        try {
            if (wantEcho && android.media.audiofx.AcousticEchoCanceler.isAvailable()) {
                echoCanceler = android.media.audiofx.AcousticEchoCanceler.create(sessionId)
                echoCanceler?.setEnabled(true)
            }
        } catch (ignored: Exception) {
        }
        try {
            if (wantNs && android.media.audiofx.NoiseSuppressor.isAvailable()) {
                noiseSuppressor = android.media.audiofx.NoiseSuppressor.create(sessionId)
                noiseSuppressor?.setEnabled(true)
            }
        } catch (ignored: Exception) {
        }
        try {
            if (wantAgc && android.media.audiofx.AutomaticGainControl.isAvailable()) {
                gainControl = android.media.audiofx.AutomaticGainControl.create(sessionId)
                gainControl?.setEnabled(true)
            }
        } catch (ignored: Exception) {
        }
    }

    private fun effectsStatus(started: Boolean, message: String): Map<String, Any> = mapOf(
        "started" to started,
        "echoCancellation" to (echoCanceler != null && echoCanceler?.enabled == true),
        "noiseSuppression" to (noiseSuppressor != null && noiseSuppressor?.enabled == true),
        "autoGainControl" to (gainControl != null && gainControl?.enabled == true),
        "message" to message,
    )

    private fun stopCaptureNow() {
        captureRunning.set(false)
        captureThread?.let {
            try {
                it.join(2000)
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
        captureThread = null

        echoCanceler?.release()
        echoCanceler = null
        noiseSuppressor?.release()
        noiseSuppressor = null
        gainControl?.release()
        gainControl = null

        recorder?.let {
            try {
                it.stop()
            } catch (ignored: Exception) {
            }
            it.release()
        }
        recorder = null
    }

    // ── Playback implementation ──────────────────────────────────────

    private fun startPlayback(call: MethodCall): Map<String, Any> {
        if (playbackRunning.get()) return mapOf("started" to true, "message" to "already playing")

        val sampleRate = (call.argument<Number>("sampleRate") ?: 48000).toInt()
        var minBuf = AudioTrack.getMinBufferSize(
            sampleRate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT
        )
        if (minBuf <= 0) minBuf = 4096

        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val format = AudioFormat.Builder()
            .setSampleRate(sampleRate)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
            .build()

        val audioTrack = AudioTrack.Builder()
            .setAudioAttributes(attributes)
            .setAudioFormat(format)
            .setBufferSizeInBytes(maxOf(minBuf * 8, frameSamples * 2 * 2 * 8))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()

        if (audioTrack.state != AudioTrack.STATE_INITIALIZED) {
            audioTrack.release()
            return mapOf("started" to false, "message" to "AudioTrack failed to initialize")
        }

        audioTrack.play()
        track = audioTrack
        setCommunicationMode()

        playbackRunning.set(true)
        val thread = Thread({
            try {
                while (playbackRunning.get()) {
                    val next = playbackQueue.poll()
                    if (next != null) {
                        audioTrack.write(next, 0, next.size)
                    } else {
                        Thread.sleep(5)
                    }
                }
            } catch (ignored: Exception) {
            }
        }, "CallumAudio-Playback")
        thread.isDaemon = true
        thread.start()
        playbackThread = thread

        return mapOf("started" to true, "message" to "")
    }

    private fun stopPlaybackNow() {
        playbackRunning.set(false)
        playbackQueue.clear()
        playbackThread?.let {
            try {
                it.join(2000)
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
        playbackThread = null

        track?.let {
            try {
                it.stop()
            } catch (ignored: Exception) {
            }
            try {
                it.flush()
            } catch (ignored: Exception) {
            }
            it.release()
        }
        track = null
    }

    private fun setCommunicationMode() {
        val ctx = appContext ?: return
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
            am.mode = AudioManager.MODE_IN_COMMUNICATION
        } catch (ignored: Exception) {
        }
    }

    /** Loudspeaker vs earpiece, matching the Java SDK's routing logic. */
    private fun setSpeakerphone(on: Boolean) {
        val ctx = appContext ?: return
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
            am.mode = AudioManager.MODE_IN_COMMUNICATION

            val audioTrack = track ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                var target: android.media.AudioDeviceInfo? = null
                for (dev in am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
                    val wanted = if (on) {
                        android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    } else {
                        android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                    }
                    if (dev.type == wanted) {
                        target = dev
                        break
                    }
                }
                target?.let { audioTrack.setPreferredDevice(it) }
            }
        } catch (ignored: Exception) {
        }
    }
}
