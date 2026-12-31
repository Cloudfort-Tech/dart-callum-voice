// Copyright Cloudfort. All Rights Reserved.

import 'dart:typed_data';

import 'package:cloudfort_callum/src/audio/noise_gate.dart';
import 'package:cloudfort_callum/src/audio/pcm.dart';
import 'package:cloudfort_callum/src/audio/spatial_field.dart';
import 'package:flutter_test/flutter_test.dart';

Int16List tone(double amplitude, int samples) {
  final out = Int16List(samples);
  for (var i = 0; i < samples; i++) {
    out[i] = (i.isEven ? amplitude : -amplitude).round();
  }
  return out;
}

void main() {
  group('noise gate (port of Java NoiseGate)', () {
    test('speech passes immediately', () {
      final gate = NoiseGate();
      expect(gate.shouldTransmit(tone(8000, 960)), isTrue);
      expect(gate.lastLevel, greaterThan(0.012));
    });

    test('silence closes the gate once the hangover is over', () {
      final gate = NoiseGate()..hangoverMs = 0;
      expect(gate.shouldTransmit(tone(8000, 960)), isTrue);
      expect(gate.shouldTransmit(Int16List(960)), isFalse);
      expect(gate.lastLevel, 0.0);
    });

    test('adaptive floor: closed-only learning, threshold respected', () {
      final gate = NoiseGate()..hangoverMs = 0;
      gate.threshold = 0.012;
      // Start with loud speech so the floor stays at its initial 0 → speech
      // never learns into it.
      expect(gate.shouldTransmit(tone(8000, 960)), isTrue);
      // Now very quiet noise (amplitude 1 → RMS ~3e-5) must be gated out.
      expect(gate.shouldTransmit(tone(1, 960)), isFalse);
      expect(gate.noiseFloor, greaterThan(0));
      // A medium tone still clears max(threshold, floor*2).
      expect(gate.shouldTransmit(tone(8000, 960)), isTrue);
    });

    test('static RMS is sample-accurate', () {
      expect(NoiseGate.rms(Int16List(10)), 0.0);
      final samples = Int16List(100)..[0] = 32767;
      final rms = NoiseGate.rms(samples);
      expect(rms, closeTo(32767 / 32768.0 / 10.0, 1e-3));
    });
  });

  group('spatial field (port of Java SpatialField)', () {
    test('directly ahead pans centre at full level', () {
      final field = SpatialField();
      final gains = field.gainsFor(0.0, 0.0, 10.0);
      expect(gains.left, closeTo(gains.right, 1e-6));
      expect(gains.distance, greaterThanOrEqualTo(1.0));
    });

    test('a source to the right is louder in the right ear (equal power)', () {
      final field = SpatialField();
      final gains = field.gainsFor(10.0, 0.0, 0.0);
      expect(gains.right, greaterThan(gains.left));
    });

    test('distance falloff: full within min, silent beyond max', () {
      final field = SpatialField();
      final near = field.gainsFor(0.0, 0.0, 0.5); // inside minDistance=1
      final far = field.gainsFor(0.0, 0.0, 500.0); // beyond maxDistance=60
      expect(near.left, greaterThan(0.0));
      expect(far.left, 0.0);
      expect(far.right, 0.0);
    });

    test('source gain clamps to 0..2', () {
      final field = SpatialField();
      final hot = field.gainsFor(0.0, 0.0, 1.0, 10.0);
      final base = field.gainsFor(0.0, 0.0, 1.0, 1.0);
      expect(hot.left, closeTo(base.left * 2.0, 1e-6));
      final muted = field.gainsFor(0.0, 0.0, 1.0, -5.0);
      expect(muted.left, 0.0);
    });

    test('listener yaw rotates the image', () {
      final field = SpatialField()..yawRadians = 1.5707963; // face +X
      final gains = field.gainsFor(10.0, 0.0, 0.0); // now straight ahead
      expect(gains.left, closeTo(gains.right, 1e-3));
    });
  });

  group('pcm helpers', () {
    test('little-endian round trip', () {
      final samples = Int16List.fromList([0, 1000, -1000, 32767, -32768]);
      final bytes = Pcm.toBytes(samples);
      expect(bytes.length, 10);
      expect(Pcm.fromBytes(bytes), samples);
      expect(bytes[2], 0xE8); // the second sample, 1000 LE: E8 03
      expect(bytes[3], 0x03);
    });

    test('stereo accumulate clamps instead of wrapping', () {
      final mix = Int16List(2)..[0] = 32000;
      Pcm.addStereo(mix, 0, 2000, -40000);
      expect(mix[0], 32767);
      expect(mix[1], -32768);
    });
  });
}
