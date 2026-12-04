// Copyright Cloudfort. All Rights Reserved.

import 'dart:typed_data';

import 'package:cloudfort_callum/src/codec/opus_codec.dart';
import 'package:cloudfort_callum/src/codec/opus_handles.dart';
import 'package:flutter_test/flutter_test.dart';

/// Behavioral port of `OpusCodecTest` (Java): one packet per frame, partial
/// frames buffered, the gap policy (FEC first, one frame per conceal call,
/// three-frame cap) and the unified concealed counter — all exercised with
/// fake handles so the policy runs without a native library.

class FakeEncoderHandle implements OpusEncoderHandle {
  FakeEncoderHandle({int frame = 960, bool fec = true, int loss = 10, bool dtx = false})
      : frameSamples = frame,
        usesInbandFec = fec,
        packetLossPercent = loss,
        usesDtx = dtx;

  @override
  final int frameSamples;

  @override
  final bool usesInbandFec;

  @override
  final int packetLossPercent;

  @override
  final bool usesDtx;

  final List<Int16List> calls = <Int16List>[];
  int failEvery = 0; // every Nth encode returns null
  bool closed = false;

  @override
  Uint8List? encodeFrame(Int16List pcm) {
    calls.add(Int16List.fromList(pcm));
    if (failEvery > 0 && calls.length % failEvery == 0) return null;
    return Uint8List.fromList(List<int>.filled(40, 0x7F));
  }

  @override
  void close() {
    closed = true;
  }
}

class FakeDecoderHandle implements OpusDecoderHandle {
  FakeDecoderHandle({int frame = 960, this.fecAvailable = true, this.concealSize})
      : frameSamples = frame;

  @override
  final int frameSamples;

  final bool fecAvailable;
  final int? concealSize;

  int fecCalls = 0;
  int concealCalls = 0;
  int decodeCalls = 0;
  bool failDecode = false;
  bool closed = false;

  @override
  Int16List decodeFec(Uint8List packet) {
    fecCalls++;
    if (!fecAvailable) return Int16List(0);
    return Int16List(frameSamples)..[0] = 11; // marked as FEC audio
  }

  @override
  Int16List conceal() {
    concealCalls++;
    // Exactly one frame per call — the assertion the 2026-12-04 measurement
    // demands (asking for the 5760-sample capacity would inject 120 ms).
    return Int16List(concealSize ?? frameSamples)..[0] = 22;
  }

  @override
  Int16List decode(Uint8List packet) {
    decodeCalls++;
    if (failDecode) throw StateError('INVALID_PACKET');
    return Int16List(frameSamples)..[0] = 33;
  }

  @override
  void close() {
    closed = true;
  }
}

void main() {
  group('encoder frame accumulation', () {
    test('encodesOnePacketPerFrame', () {
      final handle = FakeEncoderHandle();
      final encoder = CallumOpusEncoder(handle);
      final packets = <Uint8List>[];
      encoder.encode(Int16List(960 * 3), (Uint8List p) => packets.add(p));
      expect(packets.length, 3);
      expect(encoder.framesEncoded, 3);
      expect(encoder.bytesOut, 120);
      expect(handle.calls.every((Int16List c) => c.length == 960), isTrue);
    });

    test('buffersPartialFrames', () {
      final handle = FakeEncoderHandle();
      final encoder = CallumOpusEncoder(handle);
      final packets = <Uint8List>[];
      encoder.encode(Int16List(500), (Uint8List p) => packets.add(p));
      expect(packets, isEmpty);
      encoder.encode(Int16List(500), (Uint8List p) => packets.add(p));
      expect(packets.length, 1); // 1000 samples = one 960-sample frame
      encoder.encode(Int16List(920), (Uint8List p) => packets.add(p));
      expect(packets.length, 2); // the 40-sample tail rides into the next cut
      expect(handle.calls.length, 2);
    });

    test('a frame that will not encode is dropped, not fatal', () {
      final handle = FakeEncoderHandle()..failEvery = 2;
      final encoder = CallumOpusEncoder(handle);
      final packets = <Uint8List>[];
      encoder.encode(Int16List(960 * 4), (Uint8List p) => packets.add(p));
      expect(packets.length, 2);
      expect(encoder.failures, 2);
      expect(encoder.framesEncoded, 2);
    });

    test('reports what the encoder actually carries', () {
      final handle = FakeEncoderHandle(fec: true, dtx: true);
      final encoder = CallumOpusEncoder(handle);
      expect(encoder.usesInbandFec, isTrue);
      expect(encoder.usesDtx, isTrue);
      expect(encoder.packetLossPercent, 10);
    });
  });

  group('decoder gap policy', () {
    test('sequenceGapIsCountedAndFilled', () {
      final handle = FakeDecoderHandle();
      final decoder = CallumOpusDecoder(handle);
      final first = decoder.decode(1, Uint8List.fromList([1]));
      expect(first.length, 960);

      final second = decoder.decode(3, Uint8List.fromList([2])); // one lost
      expect(second.length, 2 * 960); // the hidden frame + the arriving frame
      expect(decoder.lostFrames, 1);
      expect(decoder.concealedFrames, 1);
      expect(handle.fecCalls, 1); // the arriving packet offered FEC first
      expect(handle.concealCalls, 0);
    });

    test('gapIsFilledWhicheverEncoderSettingWasUsed (FEC falls back to conceal)', () {
      final handle = FakeDecoderHandle(fecAvailable: false);
      final decoder = CallumOpusDecoder(handle);
      decoder.decode(1, Uint8List.fromList([1]));
      final second = decoder.decode(3, Uint8List.fromList([2]));
      expect(second.length, 2 * 960);
      expect(handle.fecCalls, 1);
      expect(handle.concealCalls, 1);
      expect(decoder.concealedFrames, 1);
    });

    test('concealmentStopsAfterThreeFrames', () {
      final handle = FakeDecoderHandle();
      final decoder = CallumOpusDecoder(handle);
      decoder.decode(1, Uint8List.fromList([1]));
      // Seven frames lost: only three may be generated, the rest stay a gap.
      final out = decoder.decode(9, Uint8List.fromList([2]));
      expect(out.length, 4 * 960); // 3 gap frames + the arriving frame
      expect(decoder.lostFrames, 7);
      expect(decoder.concealedFrames, kOpusMaxConcealFrames);
      expect(handle.fecCalls + handle.concealCalls, kOpusMaxConcealFrames);
    });

    test('oneFramePerConcealCall', () {
      final handle = FakeDecoderHandle();
      final decoder = CallumOpusDecoder(handle);
      decoder.decode(1, Uint8List.fromList([1]));
      decoder.decode(4, Uint8List.fromList([2])); // 2 lost
      // Never ask libopus for more than a frame at a time (120 ms capacity
      // would inject 120 ms of synthetic audio).
      final second = decoder.decode(5, Uint8List.fromList([3]));
      expect(second.length, 960); // no gap: only the arriving frame
      expect(handle.concealCalls, 1); // gap of 2 = 1 FEC + 1 conceal
      expect(decoder.concealedFrames, 2);
    });

    test('reordered or duplicate packets do not fabricate gaps', () {
      final handle = FakeDecoderHandle();
      final decoder = CallumOpusDecoder(handle);
      decoder.decode(5, Uint8List.fromList([1]));
      final again = decoder.decode(5, Uint8List.fromList([2]));
      expect(again.length, 960);
      expect(decoder.lostFrames, 0);
      expect(handle.fecCalls + handle.concealCalls, 0);
    });

    test('decode failure counts once and yields whatever the gap produced', () {
      final handle = FakeDecoderHandle()..failDecode = true;
      final decoder = CallumOpusDecoder(handle);
      final out = decoder.decode(1, Uint8List.fromList([1]));
      expect(out, isEmpty);
      expect(decoder.failures, 1);
      expect(decoder.packetsDecoded, 0);
    });

    test('packetsDecoded counts successes only', () {
      final handle = FakeDecoderHandle();
      final decoder = CallumOpusDecoder(handle);
      decoder.decode(1, Uint8List.fromList([1]));
      decoder.decode(2, Uint8List.fromList([2]));
      expect(decoder.packetsDecoded, 2);
      expect(decoder.concealedFrames, 0);
    });
  });
}
