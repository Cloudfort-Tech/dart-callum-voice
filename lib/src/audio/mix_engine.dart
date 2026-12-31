// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'pcm.dart';

/// Per-peer playback queues plus the stereo spatial mixer.
///
/// Port of the mixing half of `AudioEngine` (Java). The native side owns the
/// actual output device; this class produces the interleaved stereo frames
/// that get streamed to it, so the 3D field is applied where Dart can apply
/// it honestly: on the mixed output, per peer.
class MixEngine {
  MixEngine({
    required this.sampleRate,
    required this.writePlayback,
    this.mixInterval = const Duration(milliseconds: 10),
  })  : mixFrames = (sampleRate * mixInterval.inMilliseconds ~/ 1000)
            .clamp(1, sampleRate) {
    _mixBuffer = Int16List(mixFrames * 2);
  }

  /// Enqueue interleaved stereo int16 bytes for the platform sink. Injected so
  /// the mixer is unit-testable without a device.
  final void Function(Uint8List interleavedStereoBytes) writePlayback;

  final int sampleRate;

  /// Time between mixer ticks.
  final Duration mixInterval;

  /// Frames produced per tick (480 at 48 kHz for a 10 ms tick).
  final int mixFrames;

  static const int _peerRingCapacity = 96000; // ~2 s at 48 kHz

  /// Fraction of the remaining gain error closed per mixer tick — a peer
  /// crossing the field must not step-click.
  static const double gainSlew = 0.25;

  /// ~320 ms of buffered audio before the first real frame, absorbing jitter
  /// the way the Java playback warm-up gate does.
  int get _warmupSamples => sampleRate * 320 ~/ 1000;

  final Map<String, _PeerRing> _peers = <String, _PeerRing>{};
  late final Int16List _mixBuffer;
  Timer? _timer;
  int _warmupRemaining = 0;
  bool _running = false;

  bool get isRunning => _running;

  void enqueuePeerAudio(String peerId, Int16List samples) {
    _ringFor(peerId).enqueue(samples);
  }

  /// Spatial placement for a peer; the mixer slews toward it, so calling this
  /// on every position packet does not click.
  void setPeerGains(String peerId, double left, double right) {
    final _PeerRing ring = _ringFor(peerId);
    ring.targetLeft = left;
    ring.targetRight = right;
  }

  double peerRms(String peerId, {int count = 480}) {
    return _peers[peerId]?.computeRms(count) ?? 0.0;
  }

  int peerBufferedFrames(String peerId) => _peers[peerId]?.length ?? 0;

  void removePeer(String peerId) => _peers.remove(peerId);

  void clearPeers() => _peers.clear();

  void start() {
    if (_running) return;
    _running = true;
    _warmupRemaining = _warmupSamples;
    _timer = Timer.periodic(mixInterval, (_) => _mixTick());
  }

  void stop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
  }

  /// One mixer callback: accumulate every peer into a stereo frame with
  /// slewed spatial gains and hand the bytes to the platform sink.
  void _mixTick() {
    final Int16List buffer = _mixBuffer;
    for (int i = 0; i < buffer.length; i++) {
      buffer[i] = 0;
    }

    int totalAvailable = 0;
    for (final _PeerRing ring in _peers.values) {
      totalAvailable += ring.length;
    }

    // Warm-up: play silence until enough audio is queued to ride out jitter,
    // exactly like the Java playback loop's warm-up gate — it waits, it does
    // not give up after a fixed number of ticks.
    if (_warmupRemaining > 0) {
      writePlayback(Pcm.toBytes(buffer));
      if (totalAvailable >= _warmupRemaining) _warmupRemaining = 0;
      return;
    }

    for (final _PeerRing ring in _peers.values) {
      ring.mixIntoStereo(buffer, mixFrames);
    }

    writePlayback(Pcm.toBytes(buffer));
  }

  _PeerRing _ringFor(String peerId) {
    return _peers.putIfAbsent(peerId, () => _PeerRing(_peerRingCapacity));
  }
}

class _PeerRing {
  _PeerRing(int capacity) : _buffer = Int16List(capacity), _capacity = capacity;

  final Int16List _buffer;
  final int _capacity;
  int _writePos = 0;
  int _length = 0;

  double leftGain = 1.0;
  double rightGain = 1.0;
  double targetLeft = 1.0;
  double targetRight = 1.0;

  int get length => _length;

  void enqueue(Int16List samples) {
    if (_length + samples.length > _capacity) {
      final int drop = _length + samples.length - _capacity;
      _length -= drop; // the oldest samples; the write position does not move
    }
    for (int i = 0; i < samples.length; i++) {
      _buffer[(_writePos + i) % _capacity] = samples[i];
    }
    _writePos = (_writePos + samples.length) % _capacity;
    _length += samples.length;
  }

  /// Add this peer's queued audio into the interleaved stereo mix with its
  /// spatial gains. Accumulating rather than replacing is what lets more than
  /// one peer be heard at a time. Returns frames consumed.
  int mixIntoStereo(Int16List interleaved, int maxFrames) {
    final int frames = math.min(_length, maxFrames);
    if (frames == 0) return 0;

    leftGain += (targetLeft - leftGain) * MixEngine.gainSlew;
    rightGain += (targetRight - rightGain) * MixEngine.gainSlew;

    final int capacity = interleaved.length ~/ 2;
    final int limit = frames < capacity ? frames : capacity;
    final int start = (_writePos - _length + _capacity) % _capacity;
    for (int i = 0; i < limit; i++) {
      final int sample = _buffer[(start + i) % _capacity];
      Pcm.addStereo(interleaved, i, sample * leftGain, sample * rightGain);
    }
    _length -= limit;
    // `_writePos` stays where it is; trimming the read head is what `length`
    // tracks, matching the Java ring's consume path.
    return limit;
  }

  /// RMS of the newest [count] queued samples, used for speaking detection.
  double computeRms([int count = 480]) {
    final int n = count < _length ? count : _length;
    if (n == 0) return 0.0;
    final int start = (_writePos - n + _capacity) % _capacity;
    double sum = 0.0;
    for (int i = 0; i < n; i++) {
      final double v = _buffer[(start + i) % _capacity] / 32768.0;
      sum += v * v;
    }
    return math.sqrt(sum / n);
  }

  void clear() {
    _writePos = 0;
    _length = 0;
  }
}
