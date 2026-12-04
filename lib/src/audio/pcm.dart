// Copyright Cloudfort. All Rights Reserved.

import 'dart:typed_data';

/// int16 helpers. The wire carries PCM as little-endian int16 (the v1 layout
/// the Go relay has always used); these convert between that and Dart samples.
class Pcm {
  Pcm._();

  /// Int16 samples → little-endian bytes.
  static Uint8List toBytes(Int16List samples) {
    final out = Uint8List(samples.length * 2);
    final bd = ByteData.sublistView(out);
    for (var i = 0; i < samples.length; i++) {
      bd.setInt16(i * 2, samples[i], Endian.little);
    }
    return out;
  }

  /// Little-endian bytes → Int16 samples; an odd trailing byte is dropped.
  static Int16List fromBytes(Uint8List bytes) {
    final count = bytes.length ~/ 2;
    final out = Int16List(count);
    final bd = ByteData.sublistView(bytes);
    for (var i = 0; i < count; i++) {
      out[i] = bd.getInt16(i * 2, Endian.little);
    }
    return out;
  }

  /// Concatenate decoded pieces (the arriving frame plus any concealed frames)
  /// into one sample run.
  static Int16List concat(List<Int16List> pieces) {
    if (pieces.isEmpty) return Int16List(0);
    if (pieces.length == 1) return pieces.first;
    var total = 0;
    for (final piece in pieces) {
      total += piece.length;
    }
    final merged = Int16List(total);
    var at = 0;
    for (final piece in pieces) {
      merged.setRange(at, at + piece.length, piece);
      at += piece.length;
    }
    return merged;
  }

  /// Clamp-accumulate [addition] into an interleaved stereo destination, the
  /// way the Java/Android mixer prevents clipping across peers.
  static void addStereo(Int16List interleaved, int frame, double left, double right) {
    final li = frame * 2;
    final ri = li + 1;
    if (li + 1 >= interleaved.length) return;
    interleaved[li] = _clamp16(interleaved[li] + left);
    interleaved[ri] = _clamp16(interleaved[ri] + right);
  }

  static int _clamp16(double value) {
    if (value > 32767.0) return 32767;
    if (value < -32768.0) return -32768;
    return value.round();
  }
}
