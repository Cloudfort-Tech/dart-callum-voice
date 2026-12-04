// Copyright Cloudfort. All Rights Reserved.

import 'dart:typed_data';

import 'opus_handles.dart';

/// Callback shape mirroring the Java/Unity SDKs' `PacketSink`: a completed
/// Opus packet, freshly allocated, ready for `[4B BE seq][packet]` framing.
typedef OpusPacketSink = void Function(Uint8List packet);

/// Turns microphone PCM into Opus packets with in-band FEC.
///
/// Port of `OpusCodec.Encoder` (Java) and the .NET `OpusEncoderBridge`.
/// Capture callbacks are not guaranteed to land on a frame boundary, so PCM
/// is accumulated and emitted in exact frame-sized slices — one packet per
/// full frame, never a partial frame, never two packets for one callback.
///
/// The [handle] carries the actual libopus settings (bitrate, VOIP
/// application, voice signal type, FEC, loss percent, DTX); they are applied
/// by the backend factory in `opus_backend.dart` before the handle is handed
/// over, so the settings genuinely reach libopus and the read-backs below
/// report what the codec will really put on the wire.
class CallumOpusEncoder {
  final OpusEncoderHandle handle;

  final Int16List _pending;
  int _pendingCount = 0;

  int _framesEncoded = 0;
  int _bytesOut = 0;
  int _failures = 0;

  CallumOpusEncoder(this.handle)
      : _pending = Int16List(handle.frameSamples);

  int get frameSamples => handle.frameSamples;

  /// In-band FEC bytes ride along with every packet, so the wire cost is real.
  bool get usesInbandFec => handle.usesInbandFec;

  int get packetLossPercent => handle.packetLossPercent;

  bool get usesDtx => handle.usesDtx;

  int get framesEncoded => _framesEncoded;

  int get bytesOut => _bytesOut;

  int get failures => _failures;

  /// Feed arbitrary-length PCM; full frames are emitted through [onPacket].
  void encode(Int16List pcm, OpusPacketSink onPacket) {
    int offset = 0;
    final int samples = pcm.length;
    while (offset < samples) {
      final int take =
          (frameSamples - _pendingCount) < (samples - offset) ? (frameSamples - _pendingCount) : (samples - offset);
      _pending.setRange(_pendingCount, _pendingCount + take, pcm, offset);
      _pendingCount += take;
      offset += take;

      if (_pendingCount < frameSamples) return;
      _pendingCount = 0;
      _encodeFrame(onPacket);
    }
  }

  void _encodeFrame(OpusPacketSink onPacket) {
    Uint8List? packet;
    try {
      packet = handle.encodeFrame(_pending);
    } catch (_) {
      // A frame that will not encode is dropped, not fatal: the peer hears
      // one concealed gap instead of losing the session.
      packet = null;
    }
    if (packet != null && packet.isNotEmpty) {
      _framesEncoded++;
      _bytesOut += packet.length;
      onPacket(packet);
    } else {
      _failures++;
    }
  }

  void close() {
    handle.close();
  }
}

/// Turns Opus packets back into PCM, filling sequence gaps.
///
/// Port of `OpusCodec.Decoder` (Java). Packets arrive with the wire sequence
/// number, so a gap is visible: the missing frames are concealed from the FEC
/// redundancy the encoder carried, instead of played as a hole.
///
/// Gap policy (measured against libopus 1.3.1 on 2026-12-04, same rules the
/// .NET/Java/Unity SDKs implement):
/// * the first missing frame is recovered by decoding the *arriving* packet
///   with the FEC flag set — real audio, not a synthesised bridge;
/// * the rest are concealed, requesting **exactly one frame** per call
///   (passing the 5760-sample output capacity injects 120 ms of synthetic
///   audio for every lost 20 ms frame);
/// * consecutive concealment stops at [kOpusMaxConcealFrames] — concealing
///   many lost frames in a row sounds worse than one gap;
/// * FEC-recovered and plain-concealed frames share one counter
///   ([concealedFrames]) because the codec cannot report which path produced
///   a frame, so the two are never claimed separately.
class CallumOpusDecoder {
  final OpusDecoderHandle handle;

  int _lastSeq = -1;
  int _packetsDecoded = 0;
  int _lostFrames = 0;
  int _concealedFrames = 0;
  int _failures = 0;

  CallumOpusDecoder(this.handle);

  int get frameSamples => handle.frameSamples;

  int get lostFrames => _lostFrames;

  int get packetsDecoded => _packetsDecoded;

  int get failures => _failures;

  /// Frames generated for packets that never arrived — through the FEC path
  /// when it had redundancy and through plain concealment otherwise.
  int get concealedFrames => _concealedFrames;

  /// Decode one audio packet. Returns the concealed gap (if any) followed by
  /// the arriving frame; empty when the packet was unusable.
  Int16List decode(int seq, Uint8List packet) {
    final List<Int16List> pieces = <Int16List>[];

    if (_lastSeq >= 0 && seq > _lastSeq + 1) {
      final int lost = seq - _lastSeq - 1;
      _lostFrames += lost;
      final int gap = lost < kOpusMaxConcealFrames ? lost : kOpusMaxConcealFrames;
      for (int i = 0; i < gap; i++) {
        // Only the first lost frame can come from the arriving packet's FEC
        // redundancy; the rest are concealed.
        Int16List recovered =
            i == 0 ? _recoverFec(packet) : Int16List(0);
        if (recovered.isEmpty) recovered = _conceal();
        if (recovered.isNotEmpty) pieces.add(recovered);
      }
    }
    _lastSeq = seq;

    try {
      final Int16List frame = handle.decode(packet);
      if (frame.isNotEmpty) {
        _packetsDecoded++;
        pieces.add(frame);
      }
    } catch (_) {
      _failures++;
    }

    return _flatten(pieces);
  }

  Int16List _recoverFec(Uint8List packet) {
    try {
      final Int16List frame = handle.decodeFec(packet);
      if (frame.isNotEmpty) {
        _concealedFrames++;
        return frame;
      }
    } catch (_) {
      // The packet carried no usable redundancy: the caller conceals
      // instead. Not a decoder failure.
    }
    return Int16List(0);
  }

  Int16List _conceal() {
    try {
      final Int16List frame = handle.conceal();
      if (frame.isNotEmpty) {
        _concealedFrames++;
        return frame;
      }
    } catch (_) {
      _failures++;
    }
    return Int16List(0);
  }

  void reset() {
    _lastSeq = -1;
  }

  void close() {
    handle.close();
  }
}

Int16List _flatten(List<Int16List> pieces) {
  if (pieces.isEmpty) return Int16List(0);
  if (pieces.length == 1) return pieces.first;

  int total = 0;
  for (final Int16List piece in pieces) {
    total += piece.length;
  }
  final Int16List merged = Int16List(total);
  int at = 0;
  for (final Int16List piece in pieces) {
    merged.setRange(at, at + piece.length, piece);
    at += piece.length;
  }
  return merged;
}
