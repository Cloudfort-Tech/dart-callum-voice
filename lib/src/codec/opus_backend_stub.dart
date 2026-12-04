// Copyright Cloudfort. All Rights Reserved.

import 'opus_handles.dart';

/// Web build of the codec backend: there is no libopus to bind to here.
///
/// Callers get `null` from the factories and report the room codec as PCM in
/// v2 framing, with a `degraded` event naming the reason. This mirrors the
/// documented browser-platform limit, not a silent downgrade — dart:ffi and
/// dart:io are absent in this configuration (see `opus_backend.dart`).
bool isOpusAvailable() => false;

String opusLibraryName() => 'none';

OpusEncoderHandle? createOpusEncoder({
  required int sampleRate,
  required int frameMilliseconds,
  required int bitrateBitsPerSecond,
  required int complexity,
  required bool inbandFec,
  required int expectedPacketLossPercent,
  required bool dtx,
}) {
  return null;
}

OpusDecoderHandle? createOpusDecoder({
  required int sampleRate,
  required int frameMilliseconds,
}) {
  return null;
}
