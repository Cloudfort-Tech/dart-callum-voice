// Copyright Cloudfort. All Rights Reserved.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cloudfort_callum/src/callum_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

/// Interop vectors shared verbatim with the Go relay suite
/// (`protocol_test.go` / `protocol_web_test.go`) and the web SDK, so all
/// seven clients agree on the exact bytes of protocol v2.
String hex(Uint8List bytes) =>
    bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List unhex(String h) {
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

const String audioVector = 'cf020207726f6f6d2d343206706565722d41'
    '12345678e803d007b80ba00f88137017581b401f';

const String spatialVector = 'cf020307726f6f6d2d343206706565722d41'
    '7b2278223a312e352c2279223a302c227a223a2d322e32352c226761696e223a317d';

const String pingVector = 'cf02040172017017979cfe362a000017979cfe362be240';

void main() {
  group('shared interop vectors', () {
    test('audio frame matches the Go suite byte for byte', () {
      // seq 0x12345678, then int16 LE samples 1000, 2000, …, 8000.
      final pcm = Int16List.fromList(
          [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000]);
      final frame = CallumProtocol.encodeAudio('room-42', 'peer-A',
          0x12345678, PcmBytes.leFrom(pcm));
      expect(hex(frame), audioVector);
    });

    test('audio decode recovers ids, seq and frame', () {
      final pkt = CallumProtocol.tryDecode(unhex(audioVector), 0,
          audioVector.length ~/ 2)!;
      expect(pkt.type, CallumProtocol.typeAudio);
      expect(pkt.roomId, 'room-42');
      expect(pkt.peerId, 'peer-A');
      expect(CallumProtocol.readAudioSeq(pkt.payload), 0x12345678);
      final samples =
          PcmBytes.fromLe(CallumProtocol.audioFrame(pkt.payload));
      expect(samples, [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000]);
    });

    test('spatial frame matches and prints trimmed numbers', () {
      // {"x":1.5,"y":0,"z":-2.25,"gain":1} — integers print without ".0".
      final json = CallumProtocol.spatialJson(1.5, 0.0, -2.25, 1.0);
      expect(json, '{"x":1.5,"y":0,"z":-2.25,"gain":1}');
      final frame = CallumProtocol.encodeSpatial('room-42', 'peer-A', json);
      expect(hex(frame), spatialVector);

      final pkt = CallumProtocol.tryDecode(unhex(spatialVector), 0,
          spatialVector.length ~/ 2)!;
      expect(pkt.type, CallumProtocol.typeSpatial);
      expect(utf8.decode(pkt.payload), json);
    });

    test('ping frame carries both int64 stamps big-endian', () {
      const client = 1700000000000000000;
      const server = 1700000000000123456;
      final frame = CallumProtocol.encodePing('r', 'p', client, server);
      expect(hex(frame), pingVector);

      final pkt =
          CallumProtocol.tryDecode(unhex(pingVector), 0, pingVector.length ~/ 2)!;
      expect(pkt.type, CallumProtocol.typePing);
      expect(pkt.roomId, 'r');
      expect(pkt.peerId, 'p');
      expect(CallumProtocol.readTsNs(pkt.payload, 0), client);
      expect(CallumProtocol.readTsNs(pkt.payload, 1), server);
    });

    test('an 8-byte ping still round-trips; index 1 reads zero', () {
      const client = 1700000000000000000;
      final frame = CallumProtocol.encodePingShort('r', 'p', client);
      final pkt = CallumProtocol.tryDecode(frame, 0, frame.length)!;
      expect(CallumProtocol.readTsNs(pkt.payload, 0), client);
      expect(CallumProtocol.readTsNs(pkt.payload, 1), 0);
    });
  });

  group('framing rules', () {
    test('legacy v1 payloads are not v2', () {
      final v1 = Uint8List.fromList(utf8.encode('x')).length + 2;
      final legacy = Uint8List(v1 + 2);
      legacy[0] = 1; // roomLen
      legacy[1] = 0x72; // 'r'
      legacy[2] = 1; // peerLen
      legacy[3] = 0x70; // 'p'
      legacy[4] = 0x11;
      legacy[5] = 0x22;
      expect(CallumProtocol.isV2(legacy, legacy.length), isFalse);
      expect(CallumProtocol.tryDecode(legacy, 0, legacy.length), isNull);
    });

    test('frames without a complete header decode to null, not exceptions', () {
      // v2 has no payload length field — the datagram boundary IS the packet.
      // Everything up to the end of the id headers must be rejected; 18 =
      // magic+ver+type+roomLen+room+peerLen+peer for this vector.
      final full = unhex(audioVector);
      const headerEnd = 4 + 7 + 1 + 6;
      for (var cut = 0; cut < headerEnd; cut++) {
        final prefix = Uint8List.sublistView(full, 0, cut);
        expect(CallumProtocol.tryDecode(prefix, 0, prefix.length), isNull,
            reason: 'cut=$cut');
      }
      // Past the header a short tail still parses (payload = what is left),
      // and the audio helpers are what makes a sub-frame payload unusable.
      final stub = Uint8List.sublistView(full, 0, headerEnd + 2);
      final pkt = CallumProtocol.tryDecode(stub, 0, stub.length)!;
      expect(CallumProtocol.readAudioSeq(pkt.payload), -1); // < 4-byte seq
      expect(CallumProtocol.audioFrame(pkt.payload), isEmpty);
    });

    test('a declared id longer than the buffer never decodes', () {
      // [magic][ver][type][roomLen=200]…: fewer bytes than announced.
      final bogus = Uint8List(8);
      bogus[0] = CallumProtocol.magic;
      bogus[1] = CallumProtocol.version;
      bogus[2] = CallumProtocol.typeAudio;
      bogus[3] = 200;
      expect(CallumProtocol.tryDecode(bogus, 0, bogus.length), isNull);
    });

    test('room ids travel as UTF-8, Persian included, never ASCII-folded', () {
      final frame = CallumProtocol.encodeSpatial('اتاق-شما', 'peer-A', '{}');
      final pkt = CallumProtocol.tryDecode(frame, 0, frame.length)!;
      expect(pkt.roomId, 'اتاق-شما');
    });

    test('seq header shorter than 4 bytes reports -1', () {
      expect(CallumProtocol.readAudioSeq(Uint8List(3)), -1);
    });

    test('seq wraps consistently as unsigned 32-bit', () {
      final frame =
          CallumProtocol.encodeAudio('r', 'p', 0xFFFFFFFF, Uint8List.fromList([1]));
      final pkt = CallumProtocol.tryDecode(frame, 0, frame.length)!;
      expect(CallumProtocol.readAudioSeq(pkt.payload), 0xFFFFFFFF);
    });
  });

  group('one-byte id clamp (never length-cast, never split a character)', () {
    test('300 ASCII bytes clamp to 255', () {
      final long = 'a' * 300;
      final clamped = CallumProtocol.clampId(long);
      expect(clamped.length, 255);
    });

    test('300 two-byte Persian chars clamp to a 254-byte code-point boundary',
        () {
      // 'ع' is 2 UTF-8 bytes; 255 would land mid-character, so the clamp
      // backs off one byte to 254 (the Java/.NET/Go rule, byte-identical).
      final long = 'ع' * 300;
      final clamped = CallumProtocol.clampId(long);
      expect(clamped.length, 254);
      // And it decodes with no replacement characters.
      expect(utf8.decode(clamped), 'ع' * 127);
    });

    test('a three-byte character lands exactly on 85 whole characters', () {
      // U+0918 is three bytes; index 255 is the start of the next character,
      // so the clamp keeps 255 bytes = 85 complete code points and needs no
      // back-off.
      final long = '\u0918' * 200;
      final clamped = CallumProtocol.clampId(long);
      expect(clamped.length % 3, 0);
      expect(clamped.length, 255);
      utf8.decode(clamped); // throws if split mid-character
    });

    test('short ids pass through untouched', () {
      expect(utf8.decode(CallumProtocol.clampId('room-42')), 'room-42');
    });
  });
}

/// Local int16 LE helpers for the vector tests (mirrors lib/src/audio/pcm.dart
/// without pulling flutter dependencies into a pure framing file).
class PcmBytes {
  static Uint8List leFrom(Int16List samples) {
    final out = Uint8List(samples.length * 2);
    final bd = ByteData.sublistView(out);
    for (var i = 0; i < samples.length; i++) {
      bd.setInt16(i * 2, samples[i], Endian.little);
    }
    return out;
  }

  static List<int> fromLe(Uint8List bytes) {
    final bd = ByteData.sublistView(bytes);
    final out = <int>[];
    for (var i = 0; i + 2 <= bytes.length; i += 2) {
      out.add(bd.getInt16(i, Endian.little));
    }
    return out;
  }
}
