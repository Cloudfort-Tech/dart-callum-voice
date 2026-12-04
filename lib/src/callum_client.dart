// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:math' as math;

import 'voice_client.dart';
import 'voice_client_state.dart';
import 'voice_config.dart';

/// The documented one-line entry point of the Cloudfort Callum SDK:
///
/// ```dart
/// import 'package:cloudfort_callum/cloudfort_callum.dart';
///
/// final client = CallumClient('vc_live_YOUR_API_KEY');
/// await client.joinRoom('game-lobby');
/// ```
///
/// It is a [VoiceClient] with the hosted-product defaults filled in: relay
/// host `callem.cloudfort.ir`, WSS (the public endpoint is TLS-terminated at
/// the proxy), protocol v2 enabled, and a generated peer id when the caller
/// does not supply one. Everything the richer API offers — `VoiceConfig`
/// knobs, `VoiceEventListener`, UDP/Opus/spatial/latency surface — is
/// inherited unchanged.
class CallumClient extends VoiceClient {
  /// The hosted Callum relay. The site's Flutter docs join `game-lobby` on
  /// this host without further configuration.
  static const String defaultRelayHost = 'callem.cloudfort.ir';

  /// Upper bound for the awaits this facade performs: socket bring-up and
  /// the relay pinning the room codec.
  static const Duration connectTimeout = Duration(seconds: 10);
  static const Duration codecPinTimeout = Duration(seconds: 5);

  CallumClient(
    String apiKey, {
    String server = defaultRelayHost,
    String? peerId,
    bool useTls = true,
    VoiceConfig? base,
    CallumTransportMode transportMode = CallumTransportMode.auto,
    String udpHostOverride = '',
    int udpPortOverride = 0,
  }) : super(_resolveConfig(apiKey, server, peerId, useTls, base,
            transportMode, udpHostOverride, udpPortOverride));

  /// "Different object construction" for the UDP plane: audio requires the
  /// authenticated UDP data plane and never rides the WebSocket; a UDP
  /// failure is reported loudly instead of silently degrading.
  CallumClient.overUdp(
    String apiKey, {
    String server = defaultRelayHost,
    String? peerId,
    bool useTls = true,
    VoiceConfig? base,
    String udpHostOverride = '',
    int udpPortOverride = 0,
  }) : this(
          apiKey,
          server: server,
          peerId: peerId,
          useTls: useTls,
          base: base,
          transportMode: CallumTransportMode.udp,
          udpHostOverride: udpHostOverride,
          udpPortOverride: udpPortOverride,
        );

  /// The TCP-only counterpart: never opens a UDP socket even when the relay
  /// issues a `udp_token`; audio rides the WebSocket with byte-identical v2
  /// framing.
  CallumClient.overWebSocket(
    String apiKey, {
    String server = defaultRelayHost,
    String? peerId,
    bool useTls = true,
    VoiceConfig? base,
  }) : this(
          apiKey,
          server: server,
          peerId: peerId,
          useTls: useTls,
          base: base,
          transportMode: CallumTransportMode.webSocket,
        );

  static VoiceConfig _resolveConfig(
      String apiKey, String server, String? peerId, bool useTls, VoiceConfig? base,
      CallumTransportMode transportMode, String udpHostOverride, int udpPortOverride) {
    final VoiceConfig config = base ?? VoiceConfig();
    config.apiKey = apiKey;
    config.server = server;
    config.peerId = (peerId != null && peerId.isNotEmpty) ? peerId : generatePeerId();
    config.useTls = useTls;
    config.transportMode = transportMode;
    config.udpHostOverride = udpHostOverride;
    config.udpPortOverride = udpPortOverride;
    return config;
  }

  static final math.Random _random = math.Random.secure();

  /// A collision-unlikely peer id for callers who do not manage identity:
  /// `flutter-` + wall-clock hex + 32 bits of entropy. Like every other
  /// Callum client it travels as UTF-8 and clamps at 255 bytes, so it must
  /// stay short and printable.
  static String generatePeerId() {
    final String stamp = DateTime.now().millisecondsSinceEpoch.toRadixString(16);
    final String entropy =
        _random.nextInt(0x100000000).toRadixString(16).padLeft(8, '0');
    return 'flutter-$stamp-$entropy';
  }

  /// The documented join: connects (once) if the caller has not, sends the
  /// v2 `join` plus the `hello` codec declaration, and completes when the
  /// relay has pinned the room codec (`hello_ack` / `join_ack` / UDP ack) —
  /// or after [codecPinTimeout] on a server that negotiates nothing, so the
  /// await always resolves on a usable session instead of hanging.
  @override
  Future<void> joinRoom(String roomId) async {
    await _ensureConnected();
    final Future<void> pinned =
        whenCodecPinned(timeout: codecPinTimeout);
    super.joinRoom(roomId);
    await pinned;
  }

  Future<void> _ensureConnected() async {
    if (isConnected) return;
    if (state == VoiceClientState.disconnected) {
      connect();
    }
    final DateTime deadline = DateTime.now().add(connectTimeout);
    while (!isConnected) {
      if (!DateTime.now().isBefore(deadline)) {
        throw TimeoutException(
            'voice relay did not accept the connection', connectTimeout);
      }
      // Auth failure stops reconnecting (see VoiceClient._handleClose), so a
      // drop back to `disconnected` here is terminal, not a retry in flight.
      if (state == VoiceClientState.disconnected) {
        throw StateError('voice connection to ${config.server} failed');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}
