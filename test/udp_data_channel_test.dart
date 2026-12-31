// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cloudfort_callum/src/callum_protocol.dart';
import 'package:cloudfort_callum/src/udp/udp_data_channel.dart';
import 'package:cloudfort_callum/src/udp/udp_socket.dart';
import 'package:flutter_test/flutter_test.dart';

/// A datagram pipe the test controls directly: everything the channel sends
/// is recorded, everything the test injects is delivered synchronously.
class FakeUdpSocket implements CallumUdpSocket {
  final List<List<int>> sent = <List<int>>[];
  void Function(Uint8List datagram, String host, int port)? _handler;
  void Function(Object error)? _errHandler;
  bool closed = false;
  String? lastHost;
  int lastPort = 0;

  @override
  int get localPort => 41234;

  @override
  void listen(
      void Function(Uint8List datagram, String remoteHost, int remotePort) handler,
      {void Function(Object error)? onError}) {
    _handler = handler;
    _errHandler = onError;
  }

  @override
  void send(Uint8List datagram, String host, int port) {
    sent.add(Uint8List.fromList(datagram));
    lastHost = host;
    lastPort = port;
  }

  void deliver(Uint8List datagram) =>
      _handler!(datagram, '203.0.113.9', 9000);

  void fail(Object error) => _errHandler!(error);

  @override
  void close() {
    closed = true;
  }
}

void main() {
  late FakeUdpSocket socket;
  late CallumUdpChannel channel;

  setUp(() {
    socket = FakeUdpSocket();
    channel = CallumUdpChannel(
      roomId: 'اتاق-42',
      peerId: 'flutter-A',
      socketFactory: () async => socket,
      hostResolver: (String host) async => '203.0.113.9',
      keepaliveInterval: const Duration(milliseconds: 60),
      handshakeTimeout: const Duration(seconds: 2),
    );
    addTearDown(() async {
      await channel.close();
    });
  });

  Future<void> pump() => Future<void>.delayed(Duration.zero);

  Uint8List ackDatagram() {
    return CallumProtocol.encode(
        CallumProtocol.typeAck, 'اتاق-42', 'flutter-A',
        Uint8List.fromList(utf8.encode(jsonEncode(<String, Object?>{
          'proto': 2,
          'codec': 'opus',
          'frame_ms': 20,
          'spatial': true,
          'peers': <String>['unity-B'],
          'server_ts_ns': 1700000000000000000,
          'token_expires_at': 1700000000,
        }))));
  }

  test('handshake: announces token-authenticated v2 and latches the ack', () async {
    UdpHandshakeResult? result;
    channel.start(
      host: 'relay.example',
      port: 9000,
      token: 'tok-123',
      codec: 'opus',
      frameMs: 20,
      spatial: true,
    ).then((UdpHandshakeResult? r) => result = r);

    await pump();
    expect(socket.sent, hasLength(1));
    final handshake =
        CallumProtocol.tryDecode(Uint8List.fromList(socket.sent.first), 0, socket.sent.first.length)!;
    expect(handshake.type, CallumProtocol.typeHandshake);
    final body = jsonDecode(utf8.decode(handshake.payload)) as Map<String, dynamic>;
    expect(body['token'], 'tok-123');
    expect(body['proto'], 2);
    expect(body['room'], 'اتاق-42'); // Persian ids ride the wire unchanged
    expect(body['codec'], 'opus');
    expect(socket.lastHost, '203.0.113.9');
    expect(socket.lastPort, 9000);

    socket.deliver(ackDatagram());
    await pump();
    expect(result, isNotNull);
    expect(result!.codec, 'opus');
    expect(result!.peers, ['unity-B']);
    expect(result!.tokenExpiresAt, 1700000000);
    expect(channel.isOpen, isTrue);
    expect(channel.bytesOut, greaterThan(0));
  });

  test('relay error during handshake ends start() with null', () async {
    final future = channel.start(
        host: 'relay',
        port: 9000,
        token: 'dead',
        codec: 'opus',
        frameMs: 20,
        spatial: false);
    await pump();
    socket.deliver(CallumProtocol.encode(
        CallumProtocol.typeError, 'اتاق-42', 'flutter-A',
        Uint8List.fromList(utf8.encode('{"error":"invalid or expired udp_token"}'))));
    expect(await future, isNull);
  });

  test('a lost handshake is sent again', () async {
    channel = CallumUdpChannel(
      roomId: 'اتاق-42',
      peerId: 'flutter-A',
      socketFactory: () async => socket,
      hostResolver: (String host) async => '203.0.113.9',
      handshakeResend: const Duration(milliseconds: 20),
    );
    final Future<UdpHandshakeResult?> started = channel.start(
        host: 'h', port: 1, token: 't', codec: 'opus', frameMs: 20, spatial: true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(socket.sent.length, greaterThan(1));
    socket.deliver(ackDatagram());
    expect(await started, isNotNull);
    final int sent = socket.sent.length;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(socket.sent.length, sent, reason: 'stops once answered');
  });

  test('a silent path is reported', () async {
    String? reason;
    channel.onClosed = (String r) => reason = r;
    final Future<UdpHandshakeResult?> started = channel.start(
        host: 'h', port: 1, token: 't', codec: 'opus', frameMs: 20, spatial: true);
    await pump();
    socket.deliver(ackDatagram());
    expect(await started, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 260));
    expect(reason, isNotNull);
    expect(channel.isOpen, isFalse);
  });

  test('handshake timeout returns null instead of hanging', () async {
    final short = CallumUdpChannel(
      roomId: 'room-42',
      peerId: 'flutter-A',
      socketFactory: () async => socket,
      hostResolver: (String host) async => '203.0.113.9',
      handshakeTimeout: const Duration(milliseconds: 30),
    );
    expect(await short.start(
        host: 'relay', port: 9000, token: 't', codec: 'pcm16',
        frameMs: 20, spatial: false), isNull);
    await short.close();
  });

  test('after the latch, audio and spatial datagrams reach onPacket', () async {
    final packets = <CallumPacket>[];
    channel.onPacket = packets.add;

    final future = channel.start(
        host: 'relay', port: 9000, token: 't', codec: 'opus',
        frameMs: 20, spatial: true);
    await pump();
    socket.deliver(ackDatagram());
    await future;

    socket.deliver(unhexish(audioVector));
    socket.deliver(unhexish(spatialVector));
    expect(packets.map((CallumPacket p) => p.type).toList(),
        [CallumProtocol.typeAudio, CallumProtocol.typeSpatial]);
    expect(CallumProtocol.readAudioSeq(packets.first.payload), 0x12345678);
  });

  test('keepalive pings go out and pongs measure RTT', () async {
    final future = channel.start(
        host: 'relay', port: 9000, token: 't', codec: 'opus',
        frameMs: 20, spatial: true);
    await pump();
    socket.deliver(ackDatagram());
    await future;

    final before = socket.sent.length;
    channel.sendPing();
    expect(socket.sent.length, before + 1);
    final ping = CallumProtocol.tryDecode(
        Uint8List.fromList(socket.sent.last), 0, socket.sent.last.length)!;
    expect(ping.type, CallumProtocol.typePing);
    final ts = CallumProtocol.readTsNs(ping.payload, 0);
    expect(ts, greaterThan(0));

    // Relay the pong exactly the way udp_v2.go does: same ids, 16-byte RTT
    // payload echoed with server_ts_ns appended.
    final pongPayload = Uint8List(16);
    CallumProtocol.writeBe64(pongPayload, 0, ts);
    CallumProtocol.writeBe64(pongPayload, 8, CallumProtocol.nowNs());
    socket.deliver(CallumProtocol.encode(
        CallumProtocol.typePong, 'اتاق-42', 'flutter-A', pongPayload));
    expect(channel.lastPongClientTsNs, ts);
    expect(channel.lastPongSendMicros, isNotNull);
  });

  test('close() says bye first so the relay frees the slot immediately', () async {
    final future = channel.start(
        host: 'relay', port: 9000, token: 't', codec: 'opus',
        frameMs: 20, spatial: true);
    await pump();
    socket.deliver(ackDatagram());
    await future;

    await channel.close();
    final bye = CallumProtocol.tryDecode(
        Uint8List.fromList(socket.sent.last), 0, socket.sent.last.length)!;
    expect(bye.type, CallumProtocol.typeBye);
    expect(socket.closed, isTrue);
    expect(channel.isOpen, isFalse);
  });

  test('garbage datagrams are dropped, not thrown', () async {
    final future = channel.start(
        host: 'relay', port: 9000, token: 't', codec: 'opus',
        frameMs: 20, spatial: true);
    await pump();
    socket.deliver(ackDatagram());
    await future;

    var delivered = 0;
    channel.onPacket = (CallumPacket _) => delivered++;
    socket.deliver(Uint8List.fromList([1, 2, 3, 4, 5])); // legacy v1
    socket.deliver(Uint8List.fromList([0xCF, 0x02])); // truncated v2
    expect(delivered, 0);
  });
}

Uint8List unhexish(String h) {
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
