// Copyright Cloudfort. All Rights Reserved.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cloudfort_callum/src/callum_protocol.dart';
import 'package:cloudfort_callum/src/voice_channel_v2.dart';
import 'package:cloudfort_callum/src/voice_config.dart';
import 'package:flutter_test/flutter_test.dart';

const String audioVector = 'cf020207726f6f6d2d343206706565722d41'
    '12345678e803d007b80ba00f88137017581b401f';

class RecordingControl implements V2Control {
  final List<String> texts = <String>[];
  final List<Uint8List> binaries = <Uint8List>[];

  @override
  void sendText(String json) => texts.add(json);

  @override
  void sendBinary(Uint8List data) => binaries.add(data);
}

class RecordingListener implements V2Listener {
  final List<List<Object>> pcm = <List<Object>>[];
  final List<String> degraded = <String>[];
  final List<String> codecs = <String>[];
  final List<List<Object>> positions = <List<Object>>[];
  final List<String> peerList = <String>[];

  @override
  void onPcmReady(String peerId, Int16List samples) =>
      pcm.add(<Object>[peerId, samples]);

  @override
  void onPeerPosition(String peerId, double x, double y, double z) =>
      positions.add(<Object>[peerId, x, y, z]);

  @override
  void onDegraded(String reason) => degraded.add(reason);

  @override
  void onCodecConfigured(String roomCodec) => codecs.add(roomCodec);

  @override
  void onPeersListed(List<String> peers) => peerList.addAll(peers);
}

void main() {
  late VoiceConfig config;
  late RecordingControl control;
  late RecordingListener listener;
  late VoiceChannelV2 channel;

  setUp(() {
    config = VoiceConfig(
        server: 'relay', apiKey: 'k', peerId: 'flutter-A', useOpus: false);
    control = RecordingControl();
    listener = RecordingListener();
    channel = VoiceChannelV2(config, control, listener);
  });

  test('handshake URL advertises v2 capability', () {
    expect(channel.queryParams, contains('proto=2'));
    expect(channel.queryParams, contains('codec=pcm16')); // useOpus false
    expect(channel.queryParams, contains('frame_ms=20'));
    expect(channel.queryParams, contains('spatial=1'));
  });

  test('announce declares v2 intent on the control channel', () {
    channel.announce();
    final hello = jsonDecode(control.texts.single) as Map<String, dynamic>;
    expect(hello['type'], 'hello');
    expect(hello['proto'], 2);
    expect(hello['frame_ms'], 20);
  });

  test('pcm16 room: a shared-vector frame decodes through the WS carrier', () {
    channel.configureRoom('pcm16');
    expect(channel.isActive, isTrue); // v2 framing carries PCM too
    expect(channel.codecName, 'pcm16');

    final frame = Uint8List.fromList(_unhex(audioVector));
    expect(channel.tryHandleBinary(frame), isTrue);
    expect(listener.pcm, hasLength(1));
    expect(listener.pcm.first.first, 'peer-A');
    expect(listener.pcm.first[1], [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000]);
  });

  test('legacy v1 frames are refused (returns false), not consumed', () {
    channel.configureRoom('pcm16');
    final legacy = Uint8List.fromList([
      1, 0x72, // room 'r'
      1, 0x70, // peer 'p'
      0xE8, 0x03,
    ]);
    expect(channel.tryHandleBinary(legacy), isFalse);
  });

  test('udp_token control message configures the room codec from the relay', () {
    final consumed = channel.onControlText(jsonEncode(<String, Object?>{
      'type': 'udp_token',
      'token': 'tok',
      'host': '203.0.113.9',
      'port': 9000,
      'proto': 2,
      'room_codec': 'pcm16',
      'expires_in': 300,
    }));
    expect(consumed, isTrue);
    expect(listener.codecs, isNotEmpty);
    expect(listener.codecs.first, 'pcm16'); // what configureRoom pinned to
  });

  test('WS pong yields a measured round trip, not a printed constant', () {
    channel.configureRoom('pcm16');
    expect(channel.latencyMicros, 0);
    channel.measureLatency();
    final ping = jsonDecode(control.texts.last) as Map<String, dynamic>;
    expect(ping['type'], 'ping');
    expect(ping['ts_ns'], isA<int>());
    channel.onControlText('{"type":"pong","ts_ns":1,"server_ts_ns":2}');
    expect(channel.latencyMicros, greaterThanOrEqualTo(0));
  });

  test('measured round trips are reported back as stats, throttled to ~2 s',
      () async {
    // The relay records a WS peer's latency only from {"type":"stats",
    // "rtt_us":…} (main.go: peer.rttMicros.Store) — a pong alone never
    // reaches the dashboard. Same rule as the .NET/Java/web SDKs.
    channel.configureRoom('pcm16');
    channel.measureLatency();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    channel.onControlText('{"type":"pong","ts_ns":1,"server_ts_ns":2}');
    expect(channel.latencyMicros, greaterThan(0));

    final statsTexts = control.texts
        .where((String t) => t.startsWith('{"type":"stats"'))
        .toList();
    expect(statsTexts, hasLength(1));
    expect((jsonDecode(statsTexts.single) as Map)['rtt_us'],
        channel.latencyMicros);

    // A second sample inside the throttle window updates the getter but
    // never spams the control channel.
    channel.measureLatency();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    channel.onControlText('{"type":"pong","ts_ns":3,"server_ts_ns":4}');
    expect(
        control.texts.where((String t) => t.startsWith('{"type":"stats"')),
        hasLength(1));
  });

  test('sendCaptured emits seq-starting-at-1 v2 audio on the WS carrier', () {
    channel.configureRoom('pcm16');
    channel.setRoom('room-42');
    channel.gate.enabled = false;
    final samples = Int16List.fromList([1000, 2000, 3000, 4000]);
    expect(channel.sendCaptured(samples), isTrue);

    expect(control.binaries, hasLength(1));
    final pkt = CallumProtocol.tryDecode(control.binaries.single, 0,
        control.binaries.single.length)!;
    expect(pkt.type, CallumProtocol.typeAudio);
    expect(pkt.roomId, 'room-42');
    expect(pkt.peerId, 'flutter-A');
    expect(CallumProtocol.readAudioSeq(pkt.payload), 1); // ++seq starts at 1
    final decoded = Pcm.fromLe(CallumProtocol.audioFrame(pkt.payload));
    expect(decoded, samples);
  });

  test('noise gate ahead of the encoder: silence never hits the wire', () {
    channel.configureRoom('pcm16');
    channel.gate.hangoverMs = 0;
    channel.sendCaptured(Int16List.fromList([50, -50, 50, -50])); // quiet
    expect(control.binaries, isEmpty);
    channel.sendCaptured(Int16List.fromList([8000, -8000])); // speech
    expect(control.binaries, hasLength(1));
  });

  test('spatial publish encodes trimmed JSON through the carrier', () {
    channel.configureRoom('pcm16');
    channel.setRoom('room-42');
    channel.publishPosition(1.5, 0.0, -2.25, 1.0);
    final pkt = CallumProtocol.tryDecode(control.binaries.single, 0,
        control.binaries.single.length)!;
    expect(pkt.type, CallumProtocol.typeSpatial);
    expect(utf8.decode(pkt.payload), '{"x":1.5,"y":0,"z":-2.25,"gain":1}');
  });

  test('peer position packets place peers in the field', () {
    channel.configureRoom('pcm16');
    final json = '{"x":1.5,"y":0,"z":-2.25,"gain":1}';
    final frame = CallumProtocol.encodeSpatial('room-42', 'unity-B', json);
    expect(channel.tryHandleBinary(frame), isTrue);
    expect(listener.positions.single, ['unity-B', 1.5, 0.0, -2.25]);
  });

  test('error frames surface as degraded events', () {
    channel.onControlText('{"type":"error","error":"room is full"}');
    expect(listener.degraded.single, 'room is full');

    channel.tryHandleBinary(CallumProtocol.encode(
        CallumProtocol.typeError, 'room-42', 'server',
        Uint8List.fromList(utf8.encode('{"error":"unauthenticated"}'))));
    expect(listener.degraded.last, 'unauthenticated');
  });

  test('hello_ack lists current peers', () {
    // A client sets its room before it sends join/hello, so the ack that answers
    // them is answered for a room this client is in.
    channel.setRoom('room-42');
    channel.onControlText('{"type":"hello_ack","codec":"pcm16","peers":["unity-B","web-C"]}');
    expect(listener.peerList, ['unity-B', 'web-C']);
  });

  test('an ack for a room already left cannot repopulate the roster', () {
    channel.setRoom('room-42');
    channel.onControlText(
        '{"type":"join_ack","codec":"pcm16","room":"other","peers":["web-D"]}');
    expect(listener.peerList, isEmpty);

    channel.onControlText(
        '{"type":"join_ack","codec":"pcm16","room":"room-42","peers":["web-E"]}');
    expect(listener.peerList, ['web-E']);
  });
}

List<int> _unhex(String h) {
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Local copy of the PCM helper so the test asserts against the framing
/// bytes, not through the same code path it is testing twice.
class Pcm {
  static Int16List fromLe(Uint8List bytes) {
    final bd = ByteData.sublistView(bytes);
    final out = Int16List(bytes.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = bd.getInt16(i * 2, Endian.little);
    }
    return out;
  }
}
