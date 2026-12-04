// Copyright Cloudfort. All Rights Reserved.

import 'dart:typed_data';

/// An Opus packet never exceeds this on the wire (measured 2026-12-04 against
/// libopus 1.3.1: cap 1275 bytes).
const int kOpusMaxPacketBytes = 1275;

/// libopus convention: a decode call may return up to 120 ms of audio.
const int kOpusMaxFrameSamples = 5760;

/// Concealing many lost frames in a row sounds worse than one gap.
const int kOpusMaxConcealFrames = 3;

/// Opus frame sizes the codec accepts, in milliseconds. 2.5 ms exists in the
/// Opus spec but is not in the set the other Callum SDKs accept.
const List<int> kOpusValidFrameMs = [2, 3, 5, 10, 20, 40, 60];

bool isValidOpusFrameMilliseconds(int frameMs) {
  return kOpusValidFrameMs.contains(frameMs);
}

/// One-frame-at-a-time Opus encoder. Implemented over libopus by the FFI
/// backend; a test fake lets the frame-accumulation logic run anywhere.
abstract class OpusEncoderHandle {
  int get frameSamples;

  /// Read back from the encoder itself, so the app reports what libopus
  /// actually carries rather than what the config asked for.
  bool get usesInbandFec;

  int get packetLossPercent;

  bool get usesDtx;

  /// Encodes exactly [frameSamples] samples into one Opus packet. Returns
  /// null on failure — a frame that will not encode is dropped, not fatal:
  /// the peer hears one concealed gap instead of losing the session.
  Uint8List? encodeFrame(Int16List frame);

  void close();
}

/// One-frame-at-a-time Opus decoder exposing the three libopus behaviours the
/// gap policy needs: normal decode, FEC-flagged decode of the arriving packet,
/// and plain concealment.
abstract class OpusDecoderHandle {
  int get frameSamples;

  /// Decode [packet] with the FEC flag set: rebuilds the frame *before* it
  /// from the redundancy the encoder carried, which is real audio rather than
  /// a synthesised bridge. Empty when the packet carried none.
  ///
  /// Note an FEC-flagged decode returns a frame even when the sender had FEC
  /// off, so recovered and concealed frames are counted together downstream
  /// rather than claimed separately (same policy as the .NET/Java SDKs).
  Int16List decodeFec(Uint8List packet);

  /// Generate exactly one frame of PLC audio. Asking for more than one frame
  /// injects synthetic audio beyond the gap (measured 2026-12-04: passing the
  /// 120 ms output capacity injects 120 ms per lost frame).
  Int16List conceal();

  /// Decode the arriving packet normally.
  Int16List decode(Uint8List packet);

  void close();
}
