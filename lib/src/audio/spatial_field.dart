// Copyright Cloudfort. All Rights Reserved.

import 'dart:math' as math;

/// Turns a 3D position into per-peer stereo playback gains, which is how
/// spatial audio is rendered without forcing every platform engine to own a 3D
/// mixer: the SDK computes distance attenuation and azimuth panning, the
/// caller applies them (Unity does it with a real 3D AudioSource instead).
/// Port of `ir.cloudfort.callum.voice.audio.SpatialField` (Java) and
/// `Callum.Voice.Audio.SpatialField` (.NET).
class SpatialField {
  double minDistance;
  double maxDistance;

  double x;
  double y;
  double z;

  /// Listener heading in radians; 0 looks down +Z.
  double yawRadians;

  SpatialField({
    this.minDistance = 1.0,
    this.maxDistance = 60.0,
    this.x = 0.0,
    this.y = 0.0,
    this.z = 0.0,
    this.yawRadians = 0.0,
  });

  void setPosition(double x, double y, double z) {
    this.x = x;
    this.y = y;
    this.z = z;
  }

  SpatialGains gainsFor(double px, double py, double pz, [double sourceGain = 1.0]) {
    final dx = px - x;
    final dy = py - y;
    final dz = pz - z;
    final dist = math.max(minDistance, math.sqrt(dx * dx + dy * dy + dz * dz));

    final span = math.max(0.001, maxDistance - minDistance);
    final falloff = _clamp(1.0 - (dist - minDistance) / span, 0.0, 1.0);

    // Equal-power pan from the azimuth relative to where the listener looks.
    final forward = dx * math.sin(yawRadians) + dz * math.cos(yawRadians);
    final right = dx * math.cos(yawRadians) - dz * math.sin(yawRadians);
    final azimuth = math.atan2(right, forward.abs() < 1e-4 ? 1e-4 : forward);
    final t = _clamp(0.5 + azimuth / math.pi * 0.5, 0.0, 1.0);

    final master = falloff * _clamp(sourceGain, 0.0, 2.0);
    return SpatialGains(
      master * math.cos(t * math.pi * 0.5),
      master * math.sin(t * math.pi * 0.5),
      dist,
    );
  }

  static double _clamp(double value, double lo, double hi) {
    return value < lo ? lo : (value > hi ? hi : value);
  }
}

/// Stereo gains plus the distance they were computed from.
class SpatialGains {
  final double left;
  final double right;
  final double distance;

  const SpatialGains(this.left, this.right, this.distance);
}
