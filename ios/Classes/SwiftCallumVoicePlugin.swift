import AVFoundation
import Flutter
import UIKit

/// Native capture/playback for the Callum voice SDK on iOS.
///
/// Capture: an `AVAudioEngine` input tap, converted to the 16-bit mono
/// format the SDK transmits, streamed over the capture EventChannel in
/// encoder-frame-sized reads. The input node runs with voice-processing
/// enabled (`setVoiceProcessingEnabled`), which is the platform's real echo
/// canceller; whether it actually attached is reported back rather than
/// assumed. Noise suppression has no guaranteed iOS counterpart, so the
/// Dart-side noise gate remains the honest source of that feature and the
/// status map says so.
///
/// Playback: an `AVAudioPlayerNode` fed with the interleaved stereo mix the
/// Dart `MixEngine` produces (per-peer spatial pan already applied).
public class SwiftCallumVoicePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    private var methodChannel: FlutterMethodChannel?
    private var eventChannel: FlutterEventChannel?
    private var eventSink: FlutterEventSink?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "ir.cloudfort.callum.audio")

    private var capturing = false
    private var playing = false
    private var engineStarted = false
    private var playerAttached = false

    private var captureFormat: AVAudioFormat?
    private var playbackFormat: AVAudioFormat?
    private var frameSamples = 960
    private var vpioApplied = false

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = SwiftCallumVoicePlugin()
        instance.methodChannel = FlutterMethodChannel(
            name: "callum_voice", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: instance.methodChannel!)
        instance.eventChannel = FlutterEventChannel(
            name: "callum_voice/capture", binaryMessenger: registrar.messenger())
        instance.eventChannel?.setStreamHandler(instance)
    }

    // MARK: FlutterStreamHandler

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }

    // MARK: Method calls

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "getPlatformVersion":
            result("iOS " + UIDevice.current.systemVersion)
        case "startCapture":
            result(startCapture(args))
        case "stopCapture":
            stopCapture()
            result(nil)
        case "startPlayback":
            result(startPlayback(args))
        case "writePlayback":
            writePlayback(args)
            result(nil)
        case "stopPlayback":
            stopPlayback()
            result(nil)
        case "setSpeakerphone":
            setSpeakerphone(on: (args["on"] as? Bool) ?? false)
            result(nil)
        case "setVolume":
            let v = (args["volume"] as? NSNumber)?.doubleValue ?? 1.0
            player.volume = Float(min(max(v, 0.0), 2.0))
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: Capture

    private func startCapture(_ args: [String: Any]) -> [String: Any] {
        if capturing {
            return effectsStatus(started: true, message: "already capturing")
        }

        let sampleRate = (args["sampleRate"] as? NSNumber)?.doubleValue ?? 48000
        let frameMs = (args["frameMs"] as? NSNumber)?.intValue ?? 20
        frameSamples = max(1, Int(sampleRate) * frameMs / 1000)
        let speakerphone = (args["speakerphone"] as? Bool) ?? false

        captureFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)

        var sessionError: String?
        do {
            let session = AVAudioSession.sharedInstance()
            var options: AVAudioSession.CategoryOptions = [.allowBluetooth]
            if speakerphone { options.insert(.defaultToSpeaker) }
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
            try session.setActive(true)
        } catch {
            sessionError = "audio session failed: \(error.localizedDescription)"
        }
        if let failure = sessionError {
            return effectsStatus(started: false, message: failure)
        }

        // Voice-processing I/O: the platform echo canceler, and with it the
        // AGC half of the call profile. Success here is the truth about
        // whether this device applied it; a failure is reported, not assumed.
        do {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            vpioApplied = true
        } catch {
            vpioApplied = false
        }

        engine.prepare()
        if !engineStarted {
            do {
                try engine.start()
                engineStarted = true
            } catch {
                return effectsStatus(
                    started: false, message: "engine start failed: \(error.localizedDescription)")
            }
        }

        let inputFormat = engine.inputNode.inputFormat(forBus: 0)
        engine.inputNode.removeTap(onBus: 0)
        engine.inputNode.installTap(
            onBus: 0,
            bufferSize: AVAudioFrameCount(frameSamples),
            format: inputFormat
        ) { [weak self] buffer, _ in
            self?.handleCaptured(buffer)
        }
        capturing = true
        return effectsStatus(started: true, message: "")
    }

    private func handleCaptured(_ buffer: AVAudioPCMBuffer) {
        guard capturing, let target = captureFormat else { return }
        let mono = convert(buffer, to: target)
        guard let out = mono, out.frameLength > 0,
              let channel = out.int16ChannelData?.pointee else { return }

        let data = Data(bytes: channel, count: Int(out.frameLength) * 2)
        let typed = FlutterStandardTypedData(bytes: data)
        DispatchQueue.main.async { [weak self] in
            self?.eventSink?(typed)
        }
    }

    /// Resample/downmix into the wire format. `AVAudioConverter` handles both
    /// the sample-rate mismatch (hardware input is rarely the requested
    /// 48 kHz exactly on every device) and the float → int16 step.
    private func convert(_ buffer: AVAudioPCMBuffer, to target: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == target { return buffer }
        guard let converter = AVAudioConverter(from: buffer.format, to: target) else { return buffer }
        let ratio = target.sampleRate / max(1.0, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var consumed = false
        var error: NSError?
        // The imported input block hands back non-optional status pointers;
        // one source buffer is fed, then .noDataNow ends the conversion pass.
        let ok = converter.convert(to: out, error: &error) { inStatus, _ in
            if consumed {
                inStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inStatus.pointee = .haveData
            return buffer
        }
        return ok ? out : nil
    }

    private func stopCapture() {
        capturing = false
        engine.inputNode.removeTap(onBus: 0)
    }

    /// Report exactly what the platform attached. VPIO is Apple's echo
    /// canceler plus automatic gain; noise suppression has no API guarantee,
    /// so `noiseSuppression` stays false and the Dart noise gate carries
    /// that feature (see README "measured vs platform limit").
    private func effectsStatus(started: Bool, message: String) -> [String: Any] {
        return [
            "started": started,
            "echoCancellation": vpioApplied,
            "noiseSuppression": false,
            "autoGainControl": vpioApplied,
            "message": message,
        ]
    }

    // MARK: Playback

    private func startPlayback(_ args: [String: Any]) -> [String: Any] {
        if playing { return ["started": true, "message": "already playing"] }

        let sampleRate = (args["sampleRate"] as? NSNumber)?.doubleValue ?? 48000
        playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 2, interleaved: true)

        if !playerAttached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            playerAttached = true
        }

        engine.prepare()
        if !engineStarted {
            do {
                try engine.start()
                engineStarted = true
            } catch {
                return ["started": false,
                        "message": "engine start failed: \(error.localizedDescription)"]
            }
        }
        player.play()
        playing = true
        return ["started": true, "message": ""]
    }

    private func writePlayback(_ args: [String: Any]) {
        guard playing, let format = playbackFormat,
              let typed = args["pcm"] as? FlutterStandardTypedData else { return }
        let data = typed.data
        guard data.count >= 4 else { return }

        queue.async { [weak self] in
            guard let self = self, self.playing else { return }
            let frames = AVAudioFrameCount(data.count / 4) // stereo int16
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress, let dest = buffer.int16ChannelData?.pointee {
                    memcpy(dest, base, min(data.count, Int(frames) * 4))
                }
            }
            buffer.frameLength = frames
            self.player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        }
    }

    private func stopPlayback() {
        playing = false
        player.stop()
    }

    // MARK: Routing

    private func setSpeakerphone(on: Bool) {
        do {
            try AVAudioSession.sharedInstance()
                .overrideOutputAudioPort(on ? .speaker : .default)
        } catch {
            // Routing preference failed; audio keeps playing on whatever
            // route iOS chose. Not fatal, deliberately silent here — the
            // Dart side surfaces session-level failures via the status map.
        }
    }

    // Teardown contract: the Dart `VoiceClient.dispose()` calls stopCapture
    // and stopPlayback before detaching, which stops the node graph above.
    // The engine object itself is owned by this plugin instance and is
    // released with it when the Flutter engine goes away.
}
