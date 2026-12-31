// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'audio/noise_gate.dart';
import 'audio/pcm.dart';
import 'audio/spatial_field.dart';
import 'callum_protocol.dart';
import 'codec/opus_backend.dart';
import 'codec/opus_codec.dart';
import 'codec/opus_handles.dart';
import 'udp/udp_data_channel.dart';
import 'voice_config.dart';

/// Writes produced by the channel onto the control connection.
abstract class V2Control {
  void sendText(String json);

  void sendBinary(Uint8List data);
}

abstract class V2Listener {
  /// Decoded PCM for a peer, ready for the playback mixer.
  void onPcmReady(String peerId, Int16List samples);

  /// A remote peer moved in the spatial field.
  void onPeerPosition(String peerId, double x, double y, double z);

  /// The relay refused the v2 upgrade or the data plane failed.
  void onDegraded(String reason);

  /// The room's negotiated codec ("opus" or "pcm16") is now pinned.
  void onCodecConfigured(String roomCodec);

  /// The relay listed the room's current peers (hello_ack / join_ack).
  void onPeersListed(List<String> peers);
}

/// Protocol v2 data plane: Opus carried over an authenticated UDP channel,
/// with the WebSocket control connection as the fallback path and identical
/// v2 framing on both. One instance is owned by [VoiceClient].
///
/// Port of `ir.cloudfort.callum.voice.VoiceChannelV2` (Java),
/// `Callum.Voice.VoiceChannelV2` (.NET/Unity) and `web/callum-v2.js`.
class VoiceChannelV2 {
  VoiceChannelV2(this.config, this.control, this.listener)
      : gate = NoiseGate(),
        field = SpatialField(
            minDistance: config.spatialMinDistance,
            maxDistance: config.spatialMaxDistance) {
    gate.enabled = config.enableNoiseGate;
    if (config.noiseGateThreshold > 0) gate.threshold = config.noiseGateThreshold;
    gate.hangoverMs =
        config.noiseGateHangoverMs < 0 ? 0 : config.noiseGateHangoverMs;
  }

  final VoiceConfig config;
  final V2Control control;
  final V2Listener listener;

  final NoiseGate gate;
  final SpatialField field;
  final Map<String, CallumOpusDecoder> decoders = <String, CallumOpusDecoder>{};

  CallumOpusEncoder? encoder;
  CallumUdpChannel? udp;

  int _sendSeq = 0;
  String _room = '';
  String _roomCodec = CallumProtocol.codecOpus;
  bool _roomUsesOpus = true;
  String? _udpToken;
  String? _udpHost;
  int _udpPort = 0;

  /// Monotonic microseconds at which the last WebSocket-control ping was
  /// sent; a `pong` control message turns it into a measured round trip.
  int _wsPingSentMonoUs = 0;

  bool _active = false;
  int _latencyMicros = 0;
  final Stopwatch _monotonic = Stopwatch();

  bool _receiveUnsupportedReported = false;
  bool _transmitUnsupportedReported = false;
  int _audioFramesReceived = 0;

  /// unix seconds at which the relay stops accepting the current UDP token.
  int _tokenExpiresAtSec = 0;
  bool _refreshRequested = false;

  /// Counts data-plane attempts. A handshake that finishes after its room was
  /// left carries an old number and is closed instead of becoming the plane.
  int _udpEpoch = 0;

  /// The epoch whose handshake is still running, or -1.
  int _bindingEpoch = -1;

  /// The transport mode this session was joined under. Captured at
  /// [setRoom]/[announce] so a mid-session `config.transportMode` flip
  /// applies on the next join rather than tearing the live plane down
  /// underneath the audio path.
  CallumTransportMode _sessionMode = CallumTransportMode.auto;
  bool _udpRequiredReported = false;

  /// Test seam: replaces socket creation/resolution so the transport-mode
  /// gate is assertable without a relay. Production leaves these null and the
  /// conditional-export defaults (native `dart:io`, web stub) apply — no
  /// `dart:io` type is named here, so the web compile stays safe.
  UdpSocketFactory? udpSocketFactoryOverride;
  UdpHostResolver? udpHostResolverOverride;

  /// The relay records a WebSocket peer's latency **only** from
  /// `{"type":"stats","rtt_us":N}` (`main.go`: `peer.rttMicros.Store`) — a
  /// pong alone never tells the server the measured round trip. Every
  /// successful probe therefore reports the number back, throttled like the
  /// .NET / Java / web SDKs so a fast probe loop cannot spam the control
  /// channel.
  static const int _statsIntervalMicros = 2 * 1000 * 1000;
  int _lastStatsMonoUs = 0;

  /// Announces v2 support on the handshake URL.
  String get queryParams =>
      '&proto=2&codec=${config.useOpus ? CallumProtocol.codecOpus : CallumProtocol.codecPcm16}'
      '&frame_ms=${config.opusFrameMilliseconds}'
      '&spatial=${config.enableSpatialAudio ? 1 : 0}';

  bool get isActive => _active;

  bool get hasUdp => udp?.isOpen ?? false;

  String get transportName => hasUdp ? 'udp' : 'websocket';

  String get codecName => encoder != null
      ? CallumProtocol.codecOpus
      : CallumProtocol.codecPcm16;

  /// Last measured round trip in microseconds — 0 until a PONG arrives.
  int get latencyMicros => _latencyMicros;

  int get audioFramesReceived => _audioFramesReceived;

  /// Frames the sequence numbers say never arrived, summed across peers.
  int get packetsLost => decoders.values.fold(0, (int s, d) => s + d.lostFrames);

  int get concealedFrames =>
      decoders.values.fold(0, (int s, d) => s + d.concealedFrames);

  int get framesEncoded => encoder?.framesEncoded ?? 0;

  int get bytesOut => encoder?.bytesOut ?? 0;

  /// True only when the encoder really carries in-band FEC redundancy
  /// (read back from libopus, not asked for).
  bool get usingInbandFec => encoder?.usesInbandFec ?? false;

  bool get usingDtx => encoder?.usesDtx ?? false;

  void setRoom(String roomId) {
    _room = roomId;
    _sessionMode = config.transportMode;
    _udpRequiredReported = false;
    // The relay pushes its credential at connect, before a room exists, and only
    // re-pushes it at the half-life. The room is the one handshake input that
    // arrives after the token, so a bind that waited for it never happens.
    unawaited(_bindUdp());
  }

  /// Pin the negotiated codec. The room's first joiner decides it, so a late
  /// joiner has to follow rather than insist: Opus and PCM frames never mix.
  void configureRoom(String codec) {
    _roomCodec = codec.isEmpty ? CallumProtocol.codecOpus : codec;
    // The room decides what arrives; the config only decides what we ask to send.
    _roomUsesOpus = _roomCodec == CallumProtocol.codecOpus;

    final bool wantOpus = _roomUsesOpus && config.useOpus;
    if (wantOpus && encoder == null) {
      try {
        final OpusEncoderHandle? handle = createOpusEncoder(
          sampleRate: config.sampleRate,
          frameMilliseconds: config.opusFrameMilliseconds,
          bitrateBitsPerSecond: config.opusBitrate,
          complexity: config.opusComplexity,
          inbandFec: config.enableOpusFec,
          expectedPacketLossPercent: config.expectedPacketLossPercent,
          dtx: config.enableOpusDtx,
        );
        if (handle != null) {
          encoder = CallumOpusEncoder(handle);
          if (!handle.usesInbandFec && config.enableOpusFec) {
            // The request did not reach the encoder: say so instead of
            // letting the app believe its FEC redundancy rides the wire.
            listener.onDegraded(
                'opus in-band FEC requested but not applied by ${opusLibraryName()}');
          }
        } else if (!isOpusAvailable()) {
          // Encoding is a codec-availability question, not a session failure:
          // the frame payload becomes PCM inside v2 and the app hears why.
          listener.onDegraded('opus native library unavailable; audio carries PCM in v2 framing');
        }
      } catch (e) {
        listener.onDegraded('opus encode unavailable: $e');
      }
    } else if (!wantOpus && encoder != null) {
      encoder!.close();
      encoder = null;
      clearPeers();
    }

    // v2 framing carries PCM too, so the channel is live as soon as the
    // relay has answered the handshake with a codec.
    _active = true;
    listener.onCodecConfigured(codecName);
  }

  // ── Control channel ────────────────────────────────────────────────

  bool onControlText(String text) {
    Map<String, Object?>? msg;
    try {
      final Object? decoded = jsonDecode(text);
      msg = decoded is Map<String, Object?> ? decoded : null;
    } catch (_) {
      msg = null;
    }
    if (msg == null) return false;
    final String type = '${msg['type'] ?? ''}';

    if (type == 'udp_token') {
      _udpToken = '${msg['token'] ?? ''}';
      _udpHost = '${msg['host'] ?? ''}';
      _udpPort = (msg['port'] as num?)?.toInt() ?? 0;
      _refreshRequested = false;
      final Object? roomCodec = msg['room_codec'];
      configureRoom(roomCodec is String && roomCodec.isNotEmpty ? roomCodec : _roomCodec);
      unawaited(_bindUdp());
      return true;
    }

    if (type == 'hello_ack' || type == 'join_ack') {
      final Object? codec = msg['codec'];
      if (codec is String && codec.isNotEmpty) configureRoom(codec);
      // An ack that answers a room this client already left must not repopulate the
      // roster, so the room it echoes is checked when it carries one (`hello_ack`
      // has no room field; `join_ack` does).
      final Object? peers = msg['peers'];
      final Object? echoedRoom = msg['room'];
      if (peers is List && _room.isNotEmpty &&
          (echoedRoom is! String || echoedRoom == _room)) {
        listener.onPeersListed(peers.map((Object? e) => '$e').toList(growable: false));
      }
      unawaited(_bindUdp());
      return true;
    }

    if (type == 'pong') {
      if (_wsPingSentMonoUs != 0 && _monotonic.isRunning) {
        _latencyMicros = _monotonic.elapsedMicroseconds - _wsPingSentMonoUs;
        if (_latencyMicros < 0) _latencyMicros = 0;
        _wsPingSentMonoUs = 0;
        _reportStats();
      }
      return true;
    }

    if (type == 'error') {
      listener.onDegraded('${msg['error'] ?? 'server rejected v2'}');
      return true;
    }

    return false;
  }

  /// Declares v2 intent so the relay pins the room codec and issues a UDP
  /// token, even for a server that accepts the join without them.
  void announce() {
    _sessionMode = config.transportMode;
    control.sendText(jsonEncode(<String, Object?>{
      'type': 'hello',
      'proto': 2,
      'codec': codecName,
      'frame_ms': config.opusFrameMilliseconds,
      'spatial': config.enableSpatialAudio,
      'bitrate_bps': config.opusBitrate,
      'client_ts_ns': CallumProtocol.nowNs(),
    }));
    // The token usually arrives while the client is still in the lobby, so the
    // join is what brings the data plane up. The relay waits for the join.
    unawaited(_bindUdp());
  }

  Future<void> _bindUdp() async {
    if (!config.useProtocolV2 || !config.enableUdp) return;
    // `webSocket` forbids the plane even when the relay issues a token;
    // `auto` and `udp` bind on a token. Nothing else about the session
    // changes — the v2 wire framing stays byte-identical on the carrier.
    if (_sessionMode == CallumTransportMode.webSocket) return;
    final String? token = _udpToken;
    final String? advertisedHost = _udpHost;
    if (token == null || token.isEmpty) {
      return;
    }
    if (_room.isEmpty || config.peerId.isEmpty) return;

    // The hosted control plane is served behind a domain/reverse proxy while
    // UDP only answers on a raw public IP (`194.62.43.188:1111` vs the
    // advertised `callem.cloudfort.ir`): an HTTP reverse proxy cannot carry
    // UDP, so the endpoint can be pinned independently of what the relay
    // advertises. Empty override = advertised value.
    final String host = config.udpHostOverride.isNotEmpty
        ? config.udpHostOverride
        : (advertisedHost ?? '');
    final int port =
        config.udpPortOverride != 0 ? config.udpPortOverride : _udpPort;
    if (host.isEmpty || port == 0) return;

    // A renewed token (the relay pushes one before the old one expires) only has to be
    // stored: tearing down a socket that already authenticated would drop audio for a
    // round-trip that is already live, and a second bind would race the first.
    // A plane that died earlier in this room is replaced.
    if (hasUdp || _bindingEpoch == _udpEpoch) return;
    udp = null;
    final int epoch = _udpEpoch;
    _bindingEpoch = epoch;

    try {
      await _bindUdpChannel(token, host, port, epoch);
    } finally {
      if (_bindingEpoch == epoch) _bindingEpoch = -1;
    }
  }

  Future<void> _bindUdpChannel(
      String token, String host, int port, int epoch) async {
    final CallumUdpChannel channel = CallumUdpChannel(
      roomId: _room,
      peerId: config.peerId,
      socketFactory: udpSocketFactoryOverride,
      hostResolver: udpHostResolverOverride,
      handshakeTimeout: Duration(
          seconds: config.udpHandshakeTimeoutSeconds < 1
              ? 5
              : config.udpHandshakeTimeoutSeconds),
    );
    channel.onPacket = _handleUdpPacket;
    channel.onClosed = (String reason) {
      if (epoch != _udpEpoch) return; // that room was left already
      if (identical(udp, channel)) {
        // It was working and died (network change): ask for one fresh attempt.
        // If that fails too, the relay's next renewed token tries again.
        udp = null;
        control.sendText('{"type":"udp_token_refresh"}');
      }
      // The keepalive path died: audio falls back to the control socket (still
      // v2-framed) and the app hears why, exactly like the Java listener.
      listener.onDegraded('udp: $reason');
    };

    UdpHandshakeResult? result;
    try {
      result = await channel.start(
        host: host,
        port: port,
        token: token,
        codec: codecName,
        frameMs: config.opusFrameMilliseconds,
        spatial: config.enableSpatialAudio,
      );
    } catch (e) {
      result = null;
      if (epoch == _udpEpoch) listener.onDegraded('udp: $e');
    }

    if (epoch != _udpEpoch) {
      await channel.close();
      return;
    }

    if (result != null) {
      udp = channel;
      _active = true;
      _udpRequiredReported = false;
      _tokenExpiresAtSec = result.tokenExpiresAt;
      _refreshRequested = false;
      if (result.codec.isNotEmpty) configureRoom(result.codec);
    } else {
      await channel.close();
      if (_sessionMode == CallumTransportMode.udp) {
        // Required means required: name the failure and the consequence,
        // rather than letting the app believe audio still flows.
        listener.onDegraded('udp transport required: handshake to $host:$port failed; audio is not falling back to the WebSocket carrier');
      } else {
        // UDP never latched (filtered port, dead token, silent relay). The
        // control channel still carries v2-framed audio; that is a real
        // shortfall against what was asked for, so the app hears it once here
        // instead of through a silent fallback.
        listener.onDegraded('udp data plane unavailable; audio rides the WebSocket carrier with v2 framing');
      }
    }
  }

  void _handleUdpPacket(CallumPacket packet) {
    if (packet.peerId == config.peerId) return; // our own echo, if any
    if (packet.type == CallumProtocol.typeAudio) {
      final int seq = CallumProtocol.readAudioSeq(packet.payload);
      if (seq < 0) return;
      _handleAudioPayload(packet.peerId, seq, CallumProtocol.audioFrame(packet.payload));
      return;
    }
    if (packet.type == CallumProtocol.typeSpatial) {
      _handleSpatialJson(packet.peerId, packet.payload);
      return;
    }
    if (packet.type == CallumProtocol.typePong) {
      final CallumUdpChannel? channel = udp;
      final int? sentAt = channel?.lastPongSendMicros;
      if (channel != null && sentAt != null && _monotonic.isRunning) {
        _latencyMicros = channel.monotonicMicros - sentAt;
        if (_latencyMicros < 0) _latencyMicros = 0;
        // A UDP-measured round trip still rides back on the *control*
        // channel: the relay's per-peer latency column is fed only there.
        _reportStats();
      }
      return;
    }
    if (packet.type == CallumProtocol.typeError) {
      final String body = utf8.decode(packet.payload, allowMalformed: true);
      Map<String, Object?>? json;
      try {
        final Object? decoded = jsonDecode(body);
        json = decoded is Map<String, Object?> ? decoded : null;
      } catch (_) {
        json = null;
      }
      listener.onDegraded('udp: ${json?['error'] ?? body}');
    }
  }

  // ── Binary frames (control-socket carrier) ─────────────────────────

  /// Consume a binary frame. Returns false for legacy v1 payloads so the
  /// client can still talk to a server that predates protocol v2.
  bool tryHandleBinary(Uint8List data) {
    final CallumPacket? pkt = CallumProtocol.tryDecode(data, 0, data.length);
    if (pkt == null) return false;
    if (pkt.peerId == config.peerId) return true;

    if (pkt.type == CallumProtocol.typeAudio) {
      final int seq = CallumProtocol.readAudioSeq(pkt.payload);
      if (seq < 0) return true;
      _handleAudioPayload(pkt.peerId, seq, CallumProtocol.audioFrame(pkt.payload));
      return true;
    }

    if (pkt.type == CallumProtocol.typeSpatial) {
      _handleSpatialJson(pkt.peerId, pkt.payload);
      return true;
    }

    if (pkt.type == CallumProtocol.typeAck) {
      final Object? decoded = _tryJson(pkt.payload);
      final Object? codec = decoded is Map ? decoded['codec'] : null;
      if (codec is String && codec.isNotEmpty) configureRoom(codec);
      return true;
    }

    if (pkt.type == CallumProtocol.typeError) {
      final Object? decoded = _tryJson(pkt.payload);
      final Object? err = decoded is Map ? decoded['error'] : null;
      final String body = utf8.decode(pkt.payload, allowMalformed: true);
      listener.onDegraded(err is String && err.isNotEmpty ? err : body);
      return true;
    }

    return true;
  }

  Map<String, Object?>? _tryJson(Uint8List payload) {
    try {
      final Object? decoded = jsonDecode(utf8.decode(payload, allowMalformed: true));
      return decoded is Map<String, Object?> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  void _handleAudioPayload(String peerId, int seq, Uint8List frame) {
    if (frame.isEmpty) return;
    _audioFramesReceived++;

    if (!_roomUsesOpus) {
      listener.onPcmReady(peerId, Pcm.fromBytes(frame));
      return;
    }

    if (!isOpusAvailable()) {
      // A room pinned to a codec this build cannot decode: the payload is
      // dropped and the app is told once, rather than playing noise.
      if (!_receiveUnsupportedReported) {
        _receiveUnsupportedReported = true;
        listener.onDegraded('opus native library unavailable; cannot decode this room');
      }
      return;
    }

    CallumOpusDecoder? decoder = decoders[peerId];
    if (decoder == null) {
      final OpusDecoderHandle? handle = createOpusDecoder(
        sampleRate: config.sampleRate,
        frameMilliseconds: config.opusFrameMilliseconds,
      );
      if (handle == null) return;
      decoder = CallumOpusDecoder(handle);
      decoders[peerId] = decoder;
    }
    final Int16List pcm = decoder.decode(seq, frame);
    if (pcm.isNotEmpty) listener.onPcmReady(peerId, pcm);
  }

  void _handleSpatialJson(String peerId, Uint8List payload) {
    if (payload.isEmpty || payload.length > 4096) return;
    final Object? decoded = _tryJson(payload);
    if (decoded is! Map) return; // malformed position dropped, playback survives
    final Object? x = decoded['x'];
    final Object? y = decoded['y'];
    final Object? z = decoded['z'];
    if (x is! num || y is! num || z is! num) return;
    listener.onPeerPosition(peerId, x.toDouble(), y.toDouble(), z.toDouble());
  }

  // ── Sending ────────────────────────────────────────────────────────

  /// Send captured microphone audio. Returns false when v2 is not carrying
  /// this session, which tells [VoiceClient] to fall back to legacy PCM.
  bool sendCaptured(Int16List samples) {
    if (!_active) return false;
    if (samples.isEmpty) return true;

    // The gate runs before the encoder so silence costs no bandwidth and the
    // receiver keeps its comfort-noise / DTX state.
    if (gate.enabled && !gate.shouldTransmit(samples)) return true;

    final CallumOpusEncoder? active = encoder;
    if (active == null) {
      if (_roomUsesOpus) {
        // The room speaks Opus and this build cannot encode it. Sending PCM
        // into it would corrupt every peer's stream, so the microphone stays
        // quiet and the app is told once why.
        if (!_transmitUnsupportedReported) {
          _transmitUnsupportedReported = true;
          listener.onDegraded('opus native library unavailable; microphone not transmitted');
        }
        return true;
      }
      _emit(Pcm.toBytes(samples));
      return true;
    }

    final List<Uint8List> frames = <Uint8List>[];
    active.encode(samples, (Uint8List packet) => frames.add(packet));
    for (final Uint8List frame in frames) {
      _emit(frame);
    }
    return true;
  }

  void _emit(Uint8List frame) {
    final int seq = ++_sendSeq;
    final Uint8List framed =
        CallumProtocol.encodeAudio(_room, config.peerId, seq, frame);
    final CallumUdpChannel? channel = udp;
    if (channel != null && channel.isOpen && _sessionMode != CallumTransportMode.webSocket) {
      channel.send(framed);
      return;
    }
    if (_sessionMode == CallumTransportMode.udp) {
      // Required means required: dropping the frame and saying so once beats
      // quietly moving audio onto the control socket. Returning through
      // sendCaptured's true path also keeps the legacy v1 PCM fallback from
      // engaging on the WebSocket.
      if (!_udpRequiredReported) {
        _udpRequiredReported = true;
        listener.onDegraded('udp transport required: audio frame dropped instead of riding the WebSocket carrier');
      }
      return;
    }
    control.sendBinary(framed);
  }

  /// Publish where the local listener is. Remote peers mix against this
  /// position, which is what turns the room into a spatial field.
  void publishPosition(double x, double y, double z, double gain) {
    field.setPosition(x, y, z);
    if (!config.enableSpatialAudio || !_active) return;

    final String json = CallumProtocol.spatialJson(x, y, z, gain);
    final Uint8List framed = CallumProtocol.encodeSpatial(_room, config.peerId, json);
    final CallumUdpChannel? channel = udp;
    if (channel != null && channel.isOpen) {
      channel.send(framed);
      return;
    }
    control.sendBinary(framed);
  }

  /// Take a fresh round-trip sample on whichever transport is primary.
  void measureLatency() {
    if (!_monotonic.isRunning) _monotonic.start();
    final CallumUdpChannel? channel = udp;
    if (channel != null && channel.isOpen) {
      channel.sendPing();
      return;
    }
    _wsPingSentMonoUs = _monotonic.elapsedMicroseconds;
    control.sendText(
        '{"type":"ping","ts_ns":${CallumProtocol.nowNs()}}');
  }

  /// Push the last measured round trip to the relay (`main.go` reads the
  /// dashboard's peer latency from nothing else). Throttled to one report
  /// per ~2 s, mirroring the .NET/Java/web SDKs.
  void _reportStats() {
    if (_latencyMicros <= 0) return;
    if (!_monotonic.isRunning) _monotonic.start();
    final int now = _monotonic.elapsedMicroseconds;
    if (_lastStatsMonoUs != 0 && now - _lastStatsMonoUs < _statsIntervalMicros) {
      return;
    }
    _lastStatsMonoUs = now;
    control.sendText('{"type":"stats","rtt_us":$_latencyMicros}');
  }

  /// Ask the relay for a replacement token before the current one dies, so
  /// the UDP plane survives the token TTL (`{"type":"udp_token"}` arriving
  /// re-handshakes automatically, the way the relay's same-address
  /// re-handshake rule intends).
  void keepTokenFresh() {
    final CallumUdpChannel? channel = udp;
    if (channel == null || !channel.isOpen) return;
    if (_tokenExpiresAtSec <= 0 || _refreshRequested) return;
    final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (nowSec < _tokenExpiresAtSec - 30) return;
    _refreshRequested = true;
    control.sendText('{"type":"udp_token_refresh"}');
  }

  /// Per-peer gains for a source position, used to place a stream in the field.
  SpatialGains gainsFor(double x, double y, double z, double sourceGain) {
    return field.gainsFor(x, y, z, sourceGain);
  }

  void forgetPeer(String peerId) {
    decoders.remove(peerId)?.close();
  }

  void clearPeers() {
    for (final CallumOpusDecoder decoder in decoders.values) {
      decoder.close();
    }
    decoders.clear();
  }

  /// Leaving a room stops the data plane; the channel is reusable on join.
  void deactivate() {
    _udpEpoch++;
    unawaited(_closeUdp());
    _active = false;
  }

  /// The connection is gone; the next one brings its own token.
  void forgetSession() {
    _room = '';
    _udpToken = null;
  }

  Future<void> _closeUdp() async {
    final CallumUdpChannel? existing = udp;
    udp = null;
    if (existing != null) await existing.close();
  }

  Future<void> dispose() async {
    _udpEpoch++;
    await _closeUdp();
    encoder?.close();
    encoder = null;
    clearPeers();
    _active = false;
  }
}
