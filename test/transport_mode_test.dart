// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cloudfort_callum/cloudfort_callum.dart';
import 'package:cloudfort_callum/src/callum_protocol.dart';
import 'package:cloudfort_callum/src/udp/udp_socket.dart';
import 'package:cloudfort_callum/src/voice_channel_v2.dart';
import 'package:cloudfort_callum/src/voice_config.dart';
import 'package:flutter_test/flutter_test.dart';

/// Four transport-switch behaviours, asserted at the `VoiceChannelV2` seam
/// with a recording control channel and a fake UDP socket that answers the
/// v2 handshake — no network, no relay (and no `dart:io`, so this runs on any
/// `flutter test` target):
///
/// 1. `webSocket` mode never binds, even when the relay pushes a `udp_token`;
///    audio keeps riding the WebSocket with byte-identical v2 framing.
/// 2. `udp` mode does not carry audio over the WebSocket: with no bound plane
///    the frame is dropped and the failure is reported loudly once; a failed
///    handshake (including the web stub refusing to open a socket) surfaces
///    instead of degrading silently.
/// 3. `auto` mode still binds on a token push (today's behaviour).
/// 4. `udpHostOverride`/`udpPortOverride` beat the advertised endpoint — the
///    measured reason the overrides exist: the hosted control plane is behind
///    a domain/reverse proxy (`callem.cloudfort.ir`) while UDP only answers
///    on a raw public IP (`194.62.43.188:1111`).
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

/// A fake UDP socket that plays the relay: it records every datagram (with
/// the exact host:port it was aimed at) and answers a v2 HANDSHAKE with a
/// well-formed ACK so the channel latches like it would against the server.
class AckUdpSocket implements CallumUdpSocket {
  final List<Uint8List> sent = <Uint8List>[];
  String lastHost = '';
  int lastPort = 0;
  bool closed = false;

  void Function(Uint8List datagram, String remoteHost, int remotePort)?
      _handler;

  @override
  int get localPort => 41234;

  @override
  void listen(
      void Function(Uint8List datagram, String remoteHost, int remotePort)
          handler,
      {void Function(Object error)? onError}) {
    _handler = handler;
  }

  @override
  void send(Uint8List datagram, String host, int port) {
    sent.add(datagram);
    lastHost = host;
    lastPort = port;
    final CallumPacket? pkt =
        CallumProtocol.tryDecode(datagram, 0, datagram.length);
    if (pkt != null &&
        pkt.type == CallumProtocol.typeHandshake &&
        _handler != null) {
      _handler!(
          CallumProtocol.encode(CallumProtocol.typeAck, pkt.roomId, pkt.peerId,
              Uint8List.fromList(utf8.encode(
                  '{"proto":2,"codec":"pcm16","peers":[],"token_expires_at":0}'))),
          host,
          port);
    }
  }

  /// The relay answers a live session with an error datagram.
  void refuse(String reason) => _handler!(
      CallumProtocol.encode(CallumProtocol.typeError, 'room-42', 'flutter-A',
          Uint8List.fromList(utf8.encode('{"error":"$reason"}'))),
      lastHost,
      lastPort);

  @override
  void close() => closed = true;
}

void main() {
  late VoiceConfig config;
  late RecordingControl control;
  late RecordingListener listener;
  late VoiceChannelV2 channel;
  late int socketCalls;
  late AckUdpSocket socket;

  VoiceConfig makeConfig(CallumTransportMode mode,
      {String hostOverride = '', int portOverride = 0}) {
    final VoiceConfig c = VoiceConfig(
        server: 'relay',
        apiKey: 'k',
        peerId: 'flutter-A',
        useOpus: false,
        transportMode: mode,
        udpHostOverride: hostOverride,
        udpPortOverride: portOverride);
    return c;
  }

  setUp(() {
    socketCalls = 0;
    socket = AckUdpSocket();
    control = RecordingControl();
    listener = RecordingListener();
  });

  void wireChannel() {
    channel = VoiceChannelV2(config, control, listener);
    channel.udpSocketFactoryOverride = () async {
      socketCalls++;
      return socket;
    };
    channel.udpHostResolverOverride = (String host) async => host;
  }

  void pushToken(String host, int port) {
    expect(
        channel.onControlText(jsonEncode(<String, Object?>{
          'type': 'udp_token',
          'token': 'tok-1',
          'host': host,
          'port': port,
          'proto': 2,
          'room_codec': 'pcm16',
          'expires_in': 300,
        })),
        isTrue);
  }

  final Int16List loud = Int16List.fromList(List<int>.filled(960, 12000));

  test('webSocket mode never binds, even when a udp_token is issued', () async {
    config = makeConfig(CallumTransportMode.webSocket);
    wireChannel();
    channel.setRoom('room-42');

    pushToken('127.0.0.1', 4711);
    await pumpEventQueue();

    expect(socketCalls, 0,
        reason: 'webSocket mode must not even open a UDP socket');
    expect(channel.hasUdp, isFalse);
    expect(channel.transportName, 'websocket');

    // Audio still flows, byte-identical v2 framing on the WebSocket carrier.
    channel.gate.enabled = false;
    expect(channel.sendCaptured(loud), isTrue);
    expect(control.binaries, hasLength(1));
    final CallumPacket pkt =
        CallumProtocol.tryDecode(control.binaries.single, 0,
            control.binaries.single.length)!;
    expect(pkt.type, CallumProtocol.typeAudio);
    expect(pkt.roomId, 'room-42');
  });

  test('udp mode drops audio instead of falling back to the WebSocket', () {
    config = makeConfig(CallumTransportMode.udp);
    wireChannel();
    channel.setRoom('room-42');
    channel.configureRoom('pcm16');
    channel.gate.enabled = false;

    for (int i = 0; i < 3; i++) {
      // Must return true: false would hand the uplink to the legacy v1
      // WebSocket PCM path, which is exactly what "udp" forbids.
      expect(channel.sendCaptured(loud), isTrue);
    }
    expect(control.binaries, isEmpty,
        reason: 'udp mode must never put audio frames on the WebSocket');
    expect(
        listener.degraded.where((String r) => r.contains('udp transport required')),
        hasLength(1),
        reason: 'the miss is reported loudly once, not spammed per frame');
  });

  test('udp mode reports a failed handshake loudly, not as a silent fallback',
      () async {
    config = makeConfig(CallumTransportMode.udp);
    wireChannel();
    // The web stub equivalent: the platform refuses a UDP socket outright.
    channel.udpSocketFactoryOverride = () async => null;
    channel.setRoom('room-42');

    pushToken('194.62.43.188', 1111);
    await pumpEventQueue();

    expect(channel.hasUdp, isFalse);
    expect(
        listener.degraded.any((String r) => r.contains('udp transport required')),
        isTrue,
        reason: 'establishment failure in udp mode must name the consequence');
  });

  test('a token that arrives in the lobby is used on join', () async {
    config = makeConfig(CallumTransportMode.auto);
    wireChannel();
    pushToken('127.0.0.1', 4711);
    await pumpEventQueue();
    expect(socketCalls, 0);

    channel.setRoom('room-42');
    channel.announce();
    await pumpEventQueue();
    expect(channel.hasUdp, isTrue);
  });

  test('a dead UDP path asks for a new token and binds again', () async {
    config = makeConfig(CallumTransportMode.auto);
    wireChannel();
    channel.setRoom('room-42');
    pushToken('127.0.0.1', 4711);
    await pumpEventQueue();
    expect(channel.hasUdp, isTrue);

    socket.refuse('session expired');
    expect(channel.hasUdp, isFalse);
    expect(control.texts, contains('{"type":"udp_token_refresh"}'));

    socket = AckUdpSocket();
    pushToken('127.0.0.1', 4711);
    await pumpEventQueue();
    expect(socketCalls, 2);
    expect(channel.hasUdp, isTrue);
  });

  test('a handshake that outlives its room does not become the plane', () async {
    config = makeConfig(CallumTransportMode.auto);
    wireChannel();
    final Completer<String?> resolving = Completer<String?>();
    channel.udpHostResolverOverride = (String host) => resolving.future;
    channel.setRoom('room-42');
    pushToken('127.0.0.1', 4711);
    channel.deactivate();
    resolving.complete('127.0.0.1');
    await pumpEventQueue();
    expect(channel.hasUdp, isFalse);
    expect(socket.closed, isTrue);
  });

  test('auto mode still binds on a token push (today behaviour)', () async {
    config = makeConfig(CallumTransportMode.auto);
    wireChannel();
    channel.setRoom('room-42');

    pushToken('127.0.0.1', 4711);
    await pumpEventQueue();

    expect(channel.hasUdp, isTrue);
    expect(socket.lastHost, '127.0.0.1');
    expect(socket.lastPort, 4711);
    expect(utf8.decode(socket.sent.single, allowMalformed: true),
        contains('tok-1'));

    // Audio rides the UDP plane, never the control socket.
    channel.gate.enabled = false;
    expect(channel.sendCaptured(loud), isTrue);
    expect(control.binaries, isEmpty);
    expect(socket.sent.length, 2);
    final CallumPacket pkt = CallumProtocol.tryDecode(socket.sent.last, 0,
        socket.sent.last.length)!;
    expect(pkt.type, CallumProtocol.typeAudio);
    expect(listener.degraded, isEmpty,
        reason: 'auto must not degrade a successful bind');
  });

  test('a token issued before the room still brings the plane up on join',
      () async {
    // The relay pushes its credential at connect, before any room is chosen, and
    // only re-pushes it at the half-life. A client that binds on the token alone
    // therefore stays on the WebSocket plane for the whole call it actually joined.
    config = makeConfig(CallumTransportMode.auto);
    wireChannel();

    pushToken('127.0.0.1', 4711);
    await pumpEventQueue();
    expect(socketCalls, 0,
        reason: 'the room travels in the UDP handshake, so none can be opened yet');
    expect(channel.hasUdp, isFalse);

    channel.setRoom('room-42');
    await pumpEventQueue();
    expect(channel.hasUdp, isTrue);
    expect(channel.transportName, 'udp');
  });

  test('udp endpoint override beats the advertised host and port', () async {
    // The reverse-proxy case measured on the hosted control plane: the relay
    // advertises its proxied domain, UDP only answers on the raw public IP.
    config = makeConfig(CallumTransportMode.auto,
        hostOverride: '194.62.43.188', portOverride: 1111);
    wireChannel();
    channel.setRoom('room-42');

    pushToken('callem.cloudfort.ir', 443);
    await pumpEventQueue();

    expect(channel.hasUdp, isTrue);
    expect(socket.lastHost, '194.62.43.188');
    expect(socket.lastPort, 1111);
  });

  test('mode captured at join: a mid-session flip applies on the next join',
      () async {
    config = makeConfig(CallumTransportMode.auto);
    wireChannel();
    channel.setRoom('room-42');
    pushToken('127.0.0.1', 4711);
    await pumpEventQueue();
    expect(channel.hasUdp, isTrue);
    channel.gate.enabled = false;

    // Flip to webSocket mid-session: the live plane is NOT torn down.
    config.transportMode = CallumTransportMode.webSocket;
    expect(channel.sendCaptured(loud), isTrue);
    expect(socket.sent.length, 2, reason: 'still on the live UDP plane');
    expect(control.binaries, isEmpty);

    // The next join boundary re-captures the mode; no UDP bind re-happens.
    channel.setRoom('room-42');
    expect(channel.sendCaptured(loud), isTrue);
    expect(control.binaries, hasLength(1));
  });

  test('CallumClient named constructors select the mode (object construction)',
      () {
    final CallumClient udp = CallumClient.overUdp('vc_live_test_key',
        udpHostOverride: '194.62.43.188', udpPortOverride: 1111);
    addTearDown(udp.dispose);
    expect(udp.config.transportMode, CallumTransportMode.udp);
    expect(udp.config.udpHostOverride, '194.62.43.188');
    expect(udp.config.udpPortOverride, 1111);

    final CallumClient web = CallumClient.overWebSocket('vc_live_test_key');
    addTearDown(web.dispose);
    expect(web.config.transportMode, CallumTransportMode.webSocket);

    final CallumClient auto = CallumClient('vc_live_test_key');
    addTearDown(auto.dispose);
    expect(auto.config.transportMode, CallumTransportMode.auto);

    // The one-variable switch without rebuilding the client.
    auto.setTransportMode(CallumTransportMode.webSocket);
    expect(auto.transportMode, CallumTransportMode.webSocket);
    auto.setUdpEndpointOverride(host: '194.62.43.188', port: 1111);
    expect(auto.config.udpHostOverride, '194.62.43.188');
    expect(auto.config.udpPortOverride, 1111);
  });

  test('construction surface: named clients carry the canonical modes', () {
    // These reference the published facade only through the config object so
    // the test never touches the network.
    final VoiceConfig udp =
        makeConfig(CallumTransportMode.udp, hostOverride: '194.62.43.188', portOverride: 1111);
    expect(udp.transportMode, CallumTransportMode.udp);
    expect(udp.udpHostOverride, '194.62.43.188');
    expect(udp.udpPortOverride, 1111);

    final VoiceConfig web = makeConfig(CallumTransportMode.webSocket);
    expect(web.transportMode, CallumTransportMode.webSocket);

    expect(VoiceConfig().transportMode, CallumTransportMode.auto,
        reason: 'the default stays auto (today behaviour)');
  });
}
