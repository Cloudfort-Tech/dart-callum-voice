// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cloudfort_callum/cloudfort_callum.dart';
import 'package:cloudfort_callum/src/audio/mix_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A local relay that can refuse upgrades and drop its clients.
class _Relay {
  late HttpServer _server;
  final List<WebSocket> sockets = <WebSocket>[];
  final List<Map<String, dynamic>> received = <Map<String, dynamic>>[];

  /// HTTP statuses for the next upgrades; empty means accept.
  final List<int> refuse = <int>[];
  int requests = 0;

  String get address => '127.0.0.1:${_server.port}';

  int count(String type) => received.where((m) => m['type'] == type).length;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((HttpRequest request) async {
      requests++;
      if (refuse.isNotEmpty) {
        request.response.statusCode = refuse.removeAt(0);
        await request.response.close();
        return;
      }
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((dynamic data) {
        if (data is String) {
          received.add(jsonDecode(data) as Map<String, dynamic>);
        }
      });
    });
  }

  Future<void> stop() async {
    for (final WebSocket socket in sockets) {
      await socket.close();
    }
    await _server.close(force: true);
  }
}

class _Events extends VoiceEventListener {
  final List<String> log = <String>[];

  @override
  void onAuthFailed(String reason) => log.add('auth');

  @override
  void onError(dynamic error) => log.add('error $error');
}

Future<void> _until(String what, bool Function() condition) async {
  final Stopwatch watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  final TestWidgetsFlutterBinding binding =
      TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // the binding blocks real sockets otherwise

  late _Relay relay;
  late VoiceClient client;
  late VoiceConfig config;
  late _Events events;

  setUp(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('callum_voice'), (MethodCall call) async {
      return call.method == 'startCapture'
          ? <String, Object>{
              'started': true,
              'echoCancellation': true,
              'noiseSuppression': true,
              'autoGainControl': true,
            }
          : null;
    });
    binding.defaultBinaryMessenger.setMockStreamHandler(
        const EventChannel('callum_voice/capture'),
        MockStreamHandler.inline(onListen: (_, __) {}));

    relay = _Relay();
    await relay.start();
    config = VoiceConfig(
      server: relay.address,
      apiKey: 'test-key',
      peerId: 'me',
      reconnectDelayMs: 10,
      maxReconnectAttempts: 3,
      transportMode: CallumTransportMode.webSocket,
    );
    client = VoiceClient(config);
    events = _Events();
    client.setListener(events);
  });

  tearDown(() async {
    client.dispose();
    await relay.stop();
  });

  Future<void> joinGame() async {
    client.connect();
    await _until('connect', () => client.isConnected);
    client.joinRoom('game');
    await _until('join', () => relay.count('join') == 1);
  }

  test('failed attempts are retried and the room and mic come back', () async {
    await joinGame();
    client.enableMic();
    await _until('mic', () => client.isMicEnabled);
    relay.refuse.addAll(<int>[503, 503]);
    await relay.sockets.first.close();
    await _until('rejoin', () => relay.count('join') == 2);
    await _until('mic again', () => client.isMicEnabled);
    expect(client.isInRoom, isTrue);
    expect(client.currentRoom, 'game');
    expect(relay.requests, 4);
  });

  test('it gives up after maxReconnectAttempts', () async {
    await joinGame();
    relay.refuse.addAll(<int>[503, 503, 503, 503]);
    await relay.sockets.first.close();
    await _until('attempts', () => relay.requests == 4);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(relay.requests, 4);
    expect(client.state, VoiceClientState.disconnected);
  });

  test('disconnect() cancels a pending reconnect, connect() still works', () async {
    config.reconnectDelayMs = 60;
    await joinGame();
    await relay.sockets.first.close();
    await _until('reconnecting', () => client.state == VoiceClientState.reconnecting);
    expect(client.isConnected, isFalse);
    client.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(relay.requests, 1);
    expect(config.autoReconnect, isTrue);

    client.connect();
    await _until('connect again', () => client.isConnected);
    expect(client.isInRoom, isFalse);
  });

  test('a refused key is not retried', () async {
    await joinGame();
    relay.refuse.add(401);
    await relay.sockets.first.close();
    await _until('auth failure', () => events.log.contains('auth'));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(relay.requests, 2);
    expect(client.state, VoiceClientState.disconnected);
  });

  test('connected means the relay really answered', () async {
    relay.refuse.add(503);
    client.connect();
    await _until('failure', () => client.state == VoiceClientState.disconnected);
    expect(client.isConnected, isFalse);
  });

  test('leaving tells the relay, switching rooms only joins', () async {
    await joinGame();
    client.joinRoom('other');
    await _until('switch', () => relay.count('join') == 2);
    expect(relay.count('leave'), 0);
    client.leaveRoom();
    await _until('leave', () => relay.count('leave') == 1);
  });

  test('a refused join is undone and reported', () async {
    await joinGame();
    relay.sockets.first.add(jsonEncode(<String, String>{
      'type': 'error', 'request': 'join', 'room': 'game', 'error': 'room full',
    }));
    await _until('error', () => events.log.any((e) => e.contains('room full')));
    expect(client.isInRoom, isFalse);
    expect(client.isConnected, isTrue);
  });

  test('CallumClient restores its room after a drop', () async {
    final CallumClient facade = CallumClient('test-key',
        server: relay.address,
        useTls: false,
        transportMode: CallumTransportMode.webSocket,
        base: VoiceConfig(reconnectDelayMs: 10));
    final Future<void> joined = facade.joinRoom('game');
    await _until('join', () => relay.count('join') == 1);
    relay.sockets.first.add('{"type":"join_ack","codec":"pcm16","peers":[]}');
    await joined;
    await relay.sockets.first.close();
    await _until('rejoin', () => relay.count('join') == 2);
    expect(facade.isInRoom, isTrue);
    facade.dispose();
  });

  test('named hosts default to TLS', () {
    expect(VoiceClient.defaultsToTls('callem.cloudfort.ir'), isTrue);
    expect(VoiceClient.defaultsToTls('relay.example.com:8443'), isTrue);
    expect(VoiceClient.defaultsToTls('localhost:1111'), isFalse);
    expect(VoiceClient.defaultsToTls('10.0.2.2:1111'), isFalse);
    expect(VoiceClient.defaultsToTls('[::1]:1111'), isFalse);
  });

  test('an overflowing playback queue keeps the newest audio', () {
    final MixEngine mix = MixEngine(sampleRate: 48000, writePlayback: (_) {});
    mix.enqueuePeerAudio('p', Int16List(96000)); // full of silence
    mix.enqueuePeerAudio(
        'p', Int16List(480)..fillRange(0, 480, 16384)); // then speech
    expect(mix.peerRms('p'), closeTo(0.5, 0.001));
  });
}
