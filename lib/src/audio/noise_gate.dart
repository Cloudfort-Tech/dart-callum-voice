// Copyright Cloudfort. All Rights Reserved.

import 'dart:math' as math;
import 'dart:typed_data';

/// Microphone-side noise gate with an adaptive noise-floor estimate.
/// Silence is dropped before it reaches the network, which is also what makes
/// Opus DTX cheap: the peer's decoder conceals the gap instead of receiving it.
/// Port of `ir.cloudfort.callum.voice.audio.NoiseGate` (Java) and
/// `Callum.Voice.Audio.NoiseGate` (.NET); measurements below reference the
/// 2026-12-04 probe of the shared pipeline.
class NoiseGate {
  /// RMS (0..1) a frame must exceed to be transmitted.
  double threshold = 0.012;

  /// Keep transmitting this long after the last loud frame so word ends are
  /// not clipped.
  int hangoverMs = 220;

  /// Frames below the floor are scaled down instead of hard-muted (0 = mute).
  double attenuation = 0.0;

  bool enabled = true;

  double _noiseFloor = 0.0;
  int _openUntilMs = 0;

  /// Measured level of the last frame (RMS, 0..1), useful for a transmit
  /// indicator. This is the mic level the client exposes.
  double lastLevel = 0.0;

  double get noiseFloor => _noiseFloor;

  /// Decide whether a capture buffer should be sent. The noise floor tracks
  /// quiet frames quickly and loud frames slowly, so a room that becomes noisy
  /// does not open the gate by itself.
  bool shouldTransmit(Int16List samples) {
    final rms = NoiseGate.rms(samples);
    lastLevel = rms;
    if (!enabled) return true;

    final gate = math.max(threshold, _noiseFloor * 2.0);
    final now = _monotonicMs();

    if (rms >= gate) {
      _openUntilMs = now + hangoverMs;
      return true;
    }
    if (now < _openUntilMs) return true;

    // Learn the room's floor only while closed, otherwise speech would raise
    // the threshold and cut off the speaker.
    _noiseFloor = _noiseFloor == 0 ? rms * 0.5 : _noiseFloor * 0.98 + rms * 0.02;
    return false;
  }

  /// Soft-attenuate a frame that passes the gate (used when a mute would be
  /// audible). Mutates [samples] in place.
  void applyAttenuation(Int16List samples) {
    if (attenuation <= 0 || attenuation >= 1) return;
    final gain = attenuation;
    for (var i = 0; i < samples.length; i++) {
      samples[i] = (samples[i] * gain).round().clamp(-32768, 32767);
    }
  }

  void reset() {
    _noiseFloor = 0.0;
    _openUntilMs = 0;
    lastLevel = 0.0;
  }

  static double rms(Int16List samples) {
    if (samples.isEmpty) return 0;
    var sum = 0.0;
    for (var i = 0; i < samples.length; i++) {
      final s = samples[i] / 32768.0;
      sum += s * s;
    }
    return math.sqrt(sum / samples.length);
  }

  /// Monotonic millisecond clock for the hangover timer; wall clocks can jump.
  static final Stopwatch _clock = Stopwatch()..start();

  static int _monotonicMs() {
    if (!_clock.isRunning) _clock.start();
    return _clock.elapsedMilliseconds;
  }
}
