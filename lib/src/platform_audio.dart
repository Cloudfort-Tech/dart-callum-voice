// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'audio/pcm.dart';

/// What the platform audio layer reported at capture start, and whether each
/// requested processor is actually attached. Device truth, not a config echo:
/// `missing` lists what the hardware or OS did not provide.
class PlatformAudioStatus {
  PlatformAudioStatus({
    required this.started,
    required this.echoCancellationApplied,
    required this.noiseSuppressionApplied,
    required this.autoGainControlApplied,
    required this.message,
  });

  final bool started;

  /// True only when the device exposes the effect and it was enabled on the
  /// live capture session (Android AudioFX / iOS voice-processing I/O).
  final bool echoCancellationApplied;
  final bool noiseSuppressionApplied;
  final bool autoGainControlApplied;
  final String message;

  List<String> missing(List<String> requested) {
    final List<String> out = <String>[];
    if (requested.contains('echoCancellation') && !echoCancellationApplied) {
      out.add('echoCancellation');
    }
    if (requested.contains('noiseSuppression') && !noiseSuppressionApplied) {
      out.add('noiseSuppression');
    }
    if (requested.contains('autoGainControl') && !autoGainControlApplied) {
      out.add('autoGainControl');
    }
    return out;
  }
}

/// Bridge to the native capture/playback implementation.
///
/// Android side: `AudioRecord` (VOICE_COMMUNICATION profile) streams 16-bit
/// mono frames over an EventChannel; `AudioTrack` consumes interleaved stereo
/// bytes written through a MethodChannel on its own thread. iOS side:
/// `AVAudioEngine` input tap plus an `AVAudioPlayerNode`, with the
/// voice-processing input node deciding echo/gain honestly. Web has no
/// plugin: every call degrades quietly and the client surfaces a `degraded`
/// event rather than pretending the microphone runs.
class PlatformAudio {
  static const MethodChannel _method = MethodChannel('callum_voice');
  static const EventChannel _capture = EventChannel('callum_voice/capture');

  PlatformAudioStatus? _status;

  StreamSubscription<dynamic>? _captureSub;
  void Function(Int16List frame)? _onFrame;
  void Function(Object error)? _onError;

  PlatformAudioStatus? get status => _status;

  bool get echoCancellationApplied => _status?.echoCancellationApplied ?? false;

  bool get noiseSuppressionApplied => _status?.noiseSuppressionApplied ?? false;

  bool get autoGainControlApplied => _status?.autoGainControlApplied ?? false;

  /// Start native capture; returns the device-reported status (null when the
  /// platform has no implementation at all).
  Future<PlatformAudioStatus?> startCapture({
    required int sampleRate,
    required int frameMilliseconds,
    required bool echoCancellation,
    required bool noiseSuppression,
    required bool autoGainControl,
    required bool speakerphone,
  }) async {
    if (_captureSub != null) return _status;
    try {
      final Object? raw = await _method.invokeMethod<Object?>(
          'startCapture', <String, Object?>{
        'sampleRate': sampleRate,
        'frameMs': frameMilliseconds,
        'echoCancellation': echoCancellation,
        'noiseSuppression': noiseSuppression,
        'autoGainControl': autoGainControl,
        'speakerphone': speakerphone,
      });
      final Map<Object?, Object?>? map =
          raw is Map ? raw.cast<Object?, Object?>() : null;
      _status = map == null
          ? null
          : PlatformAudioStatus(
              started: map['started'] == true,
              echoCancellationApplied: map['echoCancellation'] == true,
              noiseSuppressionApplied: map['noiseSuppression'] == true,
              autoGainControlApplied: map['autoGainControl'] == true,
              message: '${map['message'] ?? ''}',
            );

      _captureSub = _capture.receiveBroadcastStream().listen(
        (dynamic event) {
          if (event is Uint8List && _onFrame != null) {
            _onFrame!(Pcm.fromBytes(event));
          }
        },
        onError: (Object error) {
          if (_onError != null) _onError!(error);
        },
      );
      return _status;
    } on MissingPluginException {
      _status = null;
      return null;
    } catch (e) {
      _status = PlatformAudioStatus(
        started: false,
        echoCancellationApplied: false,
        noiseSuppressionApplied: false,
        autoGainControlApplied: false,
        message: '$e',
      );
      return _status;
    }
  }

  /// Frame callback for captured mono int16 audio (already the capture
  /// sample rate the start requested).
  void setCaptureListener(
      void Function(Int16List frame) onFrame, void Function(Object error) onError) {
    _onFrame = onFrame;
    _onError = onError;
  }

  Future<void> stopCapture() async {
    await _captureSub?.cancel();
    _captureSub = null;
    try {
      await _method.invokeMethod<void>('stopCapture');
    } catch (_) {
      // No platform implementation or already stopped.
    }
    _status = null;
  }

  Future<void> startPlayback({required int sampleRate}) async {
    try {
      await _method.invokeMethod<void>('startPlayback',
          <String, Object?>{'sampleRate': sampleRate});
    } catch (_) {
      // Degrades to "no audio out"; the client says so once.
    }
  }

  /// One mixer tick of interleaved stereo int16 (little-endian bytes).
  Future<void> writePlayback(Uint8List interleavedStereoBytes) async {
    try {
      await _method.invokeMethod<void>(
          'writePlayback', <String, Object?>{'pcm': interleavedStereoBytes});
    } catch (_) {
      // A dropped tick is a 10 ms hitch, not a session failure.
    }
  }

  Future<void> stopPlayback() async {
    try {
      await _method.invokeMethod<void>('stopPlayback');
    } catch (_) {
      // Ignore.
    }
  }

  Future<void> setSpeakerphone(bool on) async {
    try {
      await _method.invokeMethod<void>(
          'setSpeakerphone', <String, Object?>{'on': on});
    } catch (_) {
      // Ignore.
    }
  }

  Future<void> setVolume(double volume) async {
    try {
      await _method
          .invokeMethod<void>('setVolume', <String, Object?>{'volume': volume});
    } catch (_) {
      // Ignore.
    }
  }

  Future<void> dispose() async {
    _onFrame = null;
    _onError = null;
    await stopCapture();
    await stopPlayback();
  }
}
