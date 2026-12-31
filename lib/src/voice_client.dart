// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'audio/mix_engine.dart';
import 'audio/pcm.dart';
import 'audio/spatial_field.dart';
import 'callum_protocol.dart';
import 'platform_audio.dart';
import 'voice_channel_v2.dart';
import 'voice_client_state.dart';
import 'voice_config.dart';
import 'voice_event_listener.dart';
import 'voice_stats.dart';

/// Cross-platform voice-chat client for Flutter.
///
/// Protocol v2 is the primary path: an authenticated UDP data plane (or the
/// same v2 frames on the WebSocket when UDP cannot be honoured), Opus with
/// in-band FEC when the room pins it, a noise gate ahead of the encoder, 3D
/// spatial placement of remote peers, and a measured round-trip time from a
/// periodic probe. A server that predates v2 keeps working over the legacy
/// PCM path unchanged.
class VoiceClient {
  static const double _speakingRmsThreshold = 0.012;
  static const Duration _speakingCheckInterval = Duration(milliseconds: 80);

  /// Measured-latency probe cadence, matching the Java client: a first
  /// sample once the pipeline has had 1.5 s to come up, then every 5 s.
  static const Duration _latencyProbeFirst = Duration(milliseconds: 1500);
  static const Duration _latencyProbeInterval = Duration(seconds: 5);

  final VoiceConfig config;
  VoiceEventListener? _listener;

  WebSocketChannel? _webSocket;
  VoiceChannelV2? _channel;
  PlatformAudio? _platform;
  MixEngine? _mix;

  VoiceClientState _state = VoiceClientState.disconnected;
  String? _currentRoom;
  bool _micEnabled = false;
  bool _speakerEnabled = false;
  bool _speakerphone = false;
  int _reconnectAttempts = 0;
  String? _prevRoom;
  bool _prevMicEnabled = false;

  /// False once the app disconnected or the relay refused the key: no retry.
  bool _mayReconnect = false;

  final Map<String, _PeerTrack> _peers = <String, _PeerTrack>{};

  /// Per-peer spatial source gain, applied on top of the field pan.
  final Map<String, double> _peerSourceGains = <String, double>{};

  Timer? _speakingTimer;
  Timer? _reconnectTimer;
  Timer? _latencyTimer;

  String? _degradedReason;
  int _lastLatencyMicros = 0;
  bool _micStarting = false;

  VoiceClient(this.config) {
    if (config.useProtocolV2) {
      _channel = VoiceChannelV2(config, _Control(this), _ChannelListener(this));
    }
  }

  /// Set event listener
  void setListener(VoiceEventListener? listener) {
    _listener = listener;
  }

  /// Get current state
  VoiceClientState get state => _state;

  /// Check if connected
  bool get isConnected =>
      // `reconnecting` comes after `inRoom` in the enum but has no connection.
      _state == VoiceClientState.connected || _state == VoiceClientState.inRoom;

  /// Check if in room
  bool get isInRoom => _state == VoiceClientState.inRoom;

  /// Check if mic is enabled
  bool get isMicEnabled => _micEnabled;

  /// Check if speaker is enabled
  bool get isSpeakerEnabled => _speakerEnabled;

  /// Get current room
  String? get currentRoom => _currentRoom;

  /// Get peers
  List<String> get peers => _peers.keys.toList();

  /// `"udp"` while the authenticated v2 data plane is up, `"websocket"`
  /// while frames ride the control connection.
  String get transport => _channel?.transportName ?? 'websocket';

  /// True when voice travels over UDP rather than the control connection.
  bool get isUsingUdp => _channel?.hasUdp ?? false;

  /// The transport mode the next join will run under.
  CallumTransportMode get transportMode => config.transportMode;

  /// Flip the UDP-vs-WebSocket data plane at runtime (the "one variable"
  /// switch). Applies on the next join; a live session is left intact — its
  /// bound plane keeps carrying audio until leave/disconnect. [auto] binds on
  /// a relay `udp_token`, [webSocket] never opens a UDP socket, [udp]
  /// requires the plane and reports a failed establishment loudly instead of
  /// degrading silently. On web (no raw sockets in browsers) `udp` degrades
  /// honestly through the same loud path, and `auto`/`webSocket` keep the
  /// documented `degraded` behaviour unchanged.
  void setTransportMode(CallumTransportMode mode) {
    config.transportMode = mode;
  }

  /// Pin the UDP endpoint independently of the advertised one (''/0 = use the
  /// advertised value). The hosted control plane is behind a domain/reverse
  /// proxy (`callem.cloudfort.ir`) while UDP only answers on the raw public
  /// IP (`194.62.43.188:1111`); an HTTP reverse proxy cannot carry UDP, so
  /// the two must be settable apart. Applies to the next bind.
  void setUdpEndpointOverride({String host = '', int port = 0}) {
    config.udpHostOverride = host;
    config.udpPortOverride = port;
  }

  /// `"opus"` once the room codec is negotiated, otherwise `"pcm16"`.
  String get audioCodec => _channel?.codecName ?? 'pcm16';

  /// Last measured round-trip time in microseconds, 0 before the first
  /// sample. Every number here comes from a ping/pong round trip.
  int get latencyMicros => _channel?.latencyMicros ?? 0;

  /// Last measured round-trip time in milliseconds.
  double get latencyMs => latencyMicros / 1000.0;

  /// Why v2 did not come up (or dropped), or null while the data plane is
  /// healthy. Cleared automatically when UDP recovers.
  String? get degradedReason => _degradedReason;

  /// Microphone level (RMS, 0–1) as the noise gate measured it.
  double get microphoneLevel => _channel?.gate.lastLevel ?? 0;

  /// Callers waiting for the relay to pin the v2 codec (the documented
  /// `await client.joinRoom(...)` completes on this). Resolved by the first
  /// `hello_ack` / `join_ack` / `udp_token` / UDP ack — or by the caller's
  /// own timeout when a legacy server negotiates nothing.
  final List<Completer<void>> _codecWaiters = <Completer<void>>[];

  /// A future that resolves once protocol v2 carries this session (immediate
  /// when it already does). Resolves quietly on timeout or disconnect so an
  /// awaited join never hangs; inspect [getStats] if you need to know whether
  /// v2 actually came up.
  Future<void> whenCodecPinned({Duration timeout = const Duration(seconds: 5)}) {
    final VoiceChannelV2? channel = _channel;
    if (channel == null || channel.isActive) return Future<void>.value();
    final Completer<void> waiter = Completer<void>();
    _codecWaiters.add(waiter);
    return waiter.future.timeout(timeout, onTimeout: () {});
  }

  void _completeCodecWaiters() {
    if (_codecWaiters.isEmpty) return;
    final List<Completer<void>> waiters = List<Completer<void>>.of(_codecWaiters);
    _codecWaiters.clear();
    for (final Completer<void> waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  /// Force the noise gate open or closed at runtime.
  void setNoiseGateEnabled(bool enabled) {
    final VoiceChannelV2? channel = _channel;
    if (channel != null) channel.gate.enabled = enabled;
  }

  /// Connect to server
  void connect() {
    if (isConnected || _state == VoiceClientState.connecting) return;

    // Called while a reconnect is waiting, this simply runs it now.
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (_state != VoiceClientState.reconnecting) {
      _reconnectAttempts = 0;
    } else if (_webSocket != null) {
      return; // an attempt is already running
    }
    _mayReconnect = true;
    _openSocket();
  }

  void _openSocket() {
    // A retry stays `reconnecting` until it succeeds or the attempts run out.
    if (_state != VoiceClientState.reconnecting) {
      _setState(VoiceClientState.connecting);
    }

    final scheme = (config.useTls ?? defaultsToTls(config.server)) ? 'wss' : 'ws';
    final encodedPeerId = Uri.encodeComponent(config.peerId);
    final encodedApiKey = Uri.encodeComponent(config.apiKey);

    var url =
        '$scheme://${config.server}/ws?room=__lobby__&peer=$encodedPeerId&api_key=$encodedApiKey';
    if (_channel != null) url += _channel!.queryParams;

    final WebSocketChannel socket;
    try {
      socket = WebSocketChannel.connect(Uri.parse(url));
    } catch (e) {
      _raiseError(e);
      _handleDisconnect();
      return;
    }
    _webSocket = socket;

    // Every handler ignores a socket that was already replaced or closed: its
    // late events must not tear down the connection that took its place.
    void lost(Object? error) {
      if (!identical(_webSocket, socket)) return;
      _handleClose(socket.closeCode, socket.closeReason);
      if (error != null) {
        if (_refusedKey.hasMatch('$error')) {
          _mayReconnect = false;
          _listener?.onAuthFailed('Authentication failed');
        }
        _raiseError(error);
      }
      _handleDisconnect();
    }

    socket.stream.listen(
      (message) {
        if (!identical(_webSocket, socket)) return;
        if (message is String) {
          _handleTextMessage(message);
        } else if (message is List<int>) {
          _handleBinaryMessage(message is Uint8List
              ? message
              : Uint8List.fromList(message));
        }
      },
      onDone: () => lost(null),
      onError: (Object error) => lost(error),
    );

    // The relay can speak before `ready` completes here; those messages are
    // handled above and only store what a later join needs.
    unawaited(socket.ready.then<void>((_) {
      if (identical(_webSocket, socket)) _handleWebSocketConnected();
    }, onError: (Object error) => lost(error)));
  }

  /// How dart:io words an upgrade the relay answered with 401/403.
  static final RegExp _refusedKey = RegExp(r'HTTP status code: (401|403)\b');

  /// TLS unless the relay is local or a bare IP address, which cannot have a
  /// public certificate. The API key travels in the URL, so a named host must
  /// not default to plain text.
  static bool defaultsToTls(String server) {
    final String authority = server.trim().toLowerCase().split('/').first;
    if (authority.startsWith('[')) return false; // IPv6 literal
    final String host = authority.split(':').first;
    return !(host.isEmpty ||
        host == 'localhost' ||
        host.endsWith('.local') ||
        RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host));
  }

  /// Disconnect from server
  void disconnect() {
    _mayReconnect = false;
    _prevRoom = null;
    _prevMicEnabled = false;
    _cleanup();
    _setState(VoiceClientState.disconnected);
    _listener?.onDisconnected();
  }

  /// Join a room
  void joinRoom(String roomId) => _join(roomId);

  // Internal callers must not go through [joinRoom]: a subclass may make it wait.
  void _join(String roomId) {
    if (!isConnected) {
      _raiseError(Exception('Not connected'));
      return;
    }

    if (_currentRoom != null) {
      // The join itself moves this peer on the relay, so no leave is sent.
      _exitRoom(tellRelay: false);
    }

    final joinObj = <String, Object?>{
      'type': 'join',
      'room': roomId,
      'peer': config.peerId,
      'sampleRate': config.sampleRate,
    };
    if (_channel != null) {
      // Declared in the join too, so a relay pins the room codec even when it
      // never saw the handshake URL (proxy rewrites, older entry points).
      joinObj['proto'] = 2;
      joinObj['codec'] = config.useOpus ? 'opus' : 'pcm16';
      joinObj['frame_ms'] = config.opusFrameMilliseconds;
      joinObj['spatial'] = config.enableSpatialAudio;
    }
    _sendText(jsonEncode(joinObj));

    // Declares v2 intent so the relay pins the room codec and issues a UDP
    // token, even for a server that accepts the join without them.
    _channel?.setRoom(roomId);
    _channel?.announce();

    _currentRoom = roomId;
    _setState(VoiceClientState.inRoom);

    _ensureMix();

    _speakingTimer = Timer.periodic(_speakingCheckInterval, (_) {
      _checkSpeaking();
    });

    // The advertised latency has to come from a measured round trip, so the
    // probe runs on a timer instead of only when an app remembers to ask.
    if (_channel != null) {
      _latencyTimer = Timer(_latencyProbeFirst, () {
        _latencyTick();
        _latencyTimer =
            Timer.periodic(_latencyProbeInterval, (_) => _latencyTick());
      });
    }

    _listener?.onRoomJoined(roomId);
  }

  /// Leave current room
  void leaveRoom() => _exitRoom(tellRelay: true);

  void _exitRoom({required bool tellRelay}) {
    if (_currentRoom == null) return;
    // Otherwise the relay keeps the seat and goes on sending the room's audio.
    if (tellRelay) _sendText('{"type":"leave"}');

    _stopMic();
    _stopTimers();

    final room = _currentRoom;

    final peerIds = _peers.keys.toList();
    _peers.clear();
    _peerSourceGains.clear();
    for (final peerId in peerIds) {
      _listener?.onPeerLeft(peerId);
    }

    _channel?.clearPeers();
    _channel?.deactivate();
    _mix?.stop();
    _mix?.clearPeers();
    unawaited(_platform?.stopPlayback() ?? Future<void>.value());

    _currentRoom = null;
    _setState(VoiceClientState.connected);
    _listener?.onRoomLeft(room ?? '');
  }

  /// Enable microphone — starts the real native capture pipeline
  /// (AudioRecord / AVAudioEngine), runs the noise gate, and feeds the v2
  /// encoder. On platforms with no capture implementation this reports a
  /// `degraded` event instead of pretending audio flows.
  void enableMic() {
    if (_micEnabled || _micStarting) return;
    if (_state != VoiceClientState.inRoom) {
      _raiseError(Exception('Must be in a room to enable mic'));
      return;
    }
    _micStarting = true;
    unawaited(_startCapture());
  }

  Future<void> _startCapture() async {
    _platform ??= PlatformAudio();
    final PlatformAudio platform = _platform!;
    platform.setCaptureListener(_onCapturedFrame, (Object error) {
      _raiseError(error);
    });

    PlatformAudioStatus? status;
    try {
      status = await platform.startCapture(
        sampleRate: config.sampleRate,
        frameMilliseconds: config.opusFrameMilliseconds,
        echoCancellation: config.echoCancellation,
        noiseSuppression: config.noiseSuppression,
        autoGainControl: config.autoGainControl,
        speakerphone: _speakerphone,
      );
    } catch (e) {
      status = null;
    }
    _micStarting = false;

    if (status == null) {
      _notifyDegraded('platform microphone unavailable in this build');
      return;
    }
    if (!status.started) {
      _notifyDegraded('microphone failed: ${status.message}');
      return;
    }

    final List<String> requested = <String>[
      if (config.echoCancellation) 'echoCancellation',
      if (config.noiseSuppression) 'noiseSuppression',
      if (config.autoGainControl) 'autoGainControl',
    ];
    final List<String> missing = status.missing(requested);
    if (missing.isNotEmpty) {
      // Report honestly which processors the device did not attach; the
      // SDK's own gate and suppression are still running.
      _notifyDegraded('platform effects not provided: ${missing.join(", ")}');
    }

    if (_state != VoiceClientState.inRoom) {
      // The room was left while the platform was starting the microphone.
      unawaited(platform.stopCapture());
      return;
    }

    _micEnabled = true;
    _listener?.onMicEnabled();
  }

  /// Disable microphone
  void disableMic() {
    if (!_micEnabled) return;
    _stopMic();
    _listener?.onMicDisabled();
  }

  /// Toggle microphone
  bool toggleMic() {
    if (_micEnabled) {
      disableMic();
      return false;
    } else {
      enableMic();
      return true;
    }
  }

  /// Enable speaker — starts the mixer (per-peer spatial gains applied to
  /// the stereo mix) and the native playback sink.
  void enableSpeaker() {
    if (_speakerEnabled) return;
    _ensureMix();
    _speakerEnabled = true;
    unawaited(_platform?.startPlayback(sampleRate: config.sampleRate) ??
        Future<void>.value());
    _mix?.start();
    _listener?.onSpeakerEnabled();
  }

  /// Disable speaker
  void disableSpeaker() {
    if (!_speakerEnabled) return;
    _speakerEnabled = false;
    _mix?.stop();
    unawaited(_platform?.stopPlayback() ?? Future<void>.value());
    _listener?.onSpeakerDisabled();
  }

  /// Toggle speaker
  bool toggleSpeaker() {
    if (_speakerEnabled) {
      disableSpeaker();
      return false;
    } else {
      enableSpeaker();
      return true;
    }
  }

  /// Route output to the loudspeaker (true) or the earpiece (false).
  void setSpeakerphone(bool on) {
    _speakerphone = on;
    unawaited(_platform?.setSpeakerphone(on) ?? Future<void>.value());
  }

  /// Playback volume, 0.0–2.0.
  void setVolume(double volume) {
    unawaited(_platform?.setVolume(volume) ?? Future<void>.value());
  }

  /// Check if peer is speaking
  bool isPeerSpeaking(String peerId) {
    return _peers[peerId]?.isSpeaking ?? false;
  }

  // ── v2 surface: transport, codec, latency, spatial field ──────────

  /// Publish where the local listener is. Remote peers are panned against
  /// this position, which is what turns the room into a spatial field.
  /// Returns false when protocol v2 is off or the session is not live.
  bool setPosition(double x, double y, double z, [double gain = 1.0]) {
    final VoiceChannelV2? channel = _channel;
    if (channel == null || !channel.isActive) return false;
    channel.publishPosition(x, y, z, gain);
    return true;
  }

  /// Which way the listener is facing, in radians, for azimuth-only panning.
  void setListenerYaw(double radians) {
    _channel?.field.yawRadians = radians;
  }

  /// Place a remote peer in the local 3D field without waiting for its next
  /// position packet: the mixer pans and attenuates it toward (x, y, z) with
  /// [gain] as its source level, slewing to avoid click artifacts. Returns
  /// false when v2 is not live; this placement is local and never sent.
  bool setPeerPosition(String peerId, double x, double y, double z,
      [double gain = 1.0]) {
    final VoiceChannelV2? channel = _channel;
    if (channel == null || !channel.isActive) return false;
    _peerSourceGains[peerId] = gain;
    final SpatialGains gains = channel.gainsFor(x, y, z, gain);
    _ensureMix().setPeerGains(peerId, gains.left, gains.right);
    return true;
  }

  /// Per-peer left/right gains for a source position in the local field.
  SpatialGains? gainsFor(double x, double y, double z, [double sourceGain = 1.0]) {
    return _channel?.gainsFor(x, y, z, sourceGain);
  }

  /// Ask the relay for a fresh round-trip sample; the result arrives on
  /// [VoiceEventListener.onLatencyMeasured].
  void measureLatency() {
    _channel?.measureLatency();
  }

  /// Everything the SDK measures about this session, as one snapshot.
  VoiceStats getStats() {
    final VoiceStats stats = VoiceStats()
      ..state = _state
      ..room = _currentRoom
      ..peers = _peers.length
      ..micEnabled = _micEnabled
      ..speakerEnabled = _speakerEnabled
      ..transport = transport
      ..codec = audioCodec
      ..latencyMicros = latencyMicros
      ..microphoneLevel = microphoneLevel
      ..degradedReason = _degradedReason
      ..echoCancellationApplied = _platform?.echoCancellationApplied ?? false
      ..noiseSuppressionApplied = _platform?.noiseSuppressionApplied ?? false
      ..autoGainControlApplied = _platform?.autoGainControlApplied ?? false;

    final VoiceChannelV2? channel = _channel;
    if (channel != null) {
      stats.protocolV2 = channel.isActive;
      stats.audioFramesReceived = channel.audioFramesReceived;
      stats.packetsLost = channel.packetsLost;
      stats.framesConcealed = channel.concealedFrames;
      stats.framesEncoded = channel.framesEncoded;
      stats.bytesTransmitted = channel.bytesOut;
      stats.inbandFec = channel.usingInbandFec;
    }
    return stats;
  }

  /// Dispose and cleanup
  void dispose() {
    _mayReconnect = false;
    _cleanup();
    unawaited(_channel?.dispose() ?? Future<void>.value());
    unawaited(_platform?.dispose() ?? Future<void>.value());
    _channel = null;
    _platform = null;
  }

  // MARK: - Private methods

  MixEngine _ensureMix() {
    return _mix ??= MixEngine(
      sampleRate: config.sampleRate,
      writePlayback: (Uint8List bytes) {
        final PlatformAudio? platform = _platform;
        if (platform != null) {
          unawaited(platform.writePlayback(bytes));
        }
      },
    );
  }

  void _latencyTick() {
    final VoiceChannelV2? channel = _channel;
    if (channel == null) return;
    _reportLatency();
    // A data plane that came up after a failure is no longer degraded.
    if (channel.hasUdp) _degradedReason = null;
    channel.measureLatency();
    channel.keepTokenFresh();
  }

  void _onCapturedFrame(Int16List frame) {
    final VoiceChannelV2? channel = _channel;
    if (channel != null && channel.sendCaptured(frame)) return;

    // Legacy v1: raw PCM with the old length-prefixed header, exactly the
    // bytes the relay has always relayed for non-v2 peers.
    final room = _currentRoom;
    if (room == null) return;
    _sendBinary(_encodeLegacyAudio(room, config.peerId, frame));
  }

  static Uint8List _encodeLegacyAudio(String room, String peer, Int16List samples) {
    final roomBytes = CallumProtocol.clampId(room);
    final peerBytes = CallumProtocol.clampId(peer);
    final pcm = Pcm.toBytes(samples);
    final out = Uint8List(1 + roomBytes.length + 1 + peerBytes.length + pcm.length);
    var at = 0;
    out[at++] = roomBytes.length;
    out.setRange(at, at + roomBytes.length, roomBytes);
    at += roomBytes.length;
    out[at++] = peerBytes.length;
    out.setRange(at, at + peerBytes.length, peerBytes);
    at += peerBytes.length;
    out.setRange(at, out.length, pcm);
    return out;
  }

  void _handleWebSocketConnected() {
    _setState(VoiceClientState.connected);
    _reconnectAttempts = 0;
    _listener?.onConnected();

    if (_prevRoom != null) {
      final restoreMic = _prevMicEnabled;
      final room = _prevRoom;
      _prevRoom = null;
      _prevMicEnabled = false;

      _join(room!);
      if (restoreMic) {
        enableMic();
      }
    }
  }

  /// The relay refused a join (room full, room limit of the plan). The client is
  /// already "in" that room locally, so undo it instead of leaving a silent room.
  bool _handleJoinRefused(String text) {
    if (!text.contains('"error"')) return false;
    Object? json;
    try {
      json = jsonDecode(text);
    } catch (_) {
      return false;
    }
    if (json is! Map || json['type'] != 'error' || json['request'] != 'join') {
      return false;
    }
    final String room = '${json['room'] ?? ''}';
    if (room == _currentRoom) _exitRoom(tellRelay: true);
    _raiseError(Exception("Could not join room '$room': ${json['error'] ?? 'refused'}"));
    return true;
  }

  void _handleTextMessage(String text) {
    if (_handleJoinRefused(text)) return;

    // The v2 channel owns its control messages (udp_token, hello_ack,
    // pong, error); anything else is the app's business.
    if (_channel != null && _channel!.onControlText(text)) return;

    try {
      final json = jsonDecode(text);
      if (json is Map<String, dynamic> && json['type'] == 'error') {
        _notifyDegraded('${json['error'] ?? 'server error'}');
      }
    } catch (_) {
      // Not JSON: not ours to interpret.
    }
  }

  void _handleBinaryMessage(Uint8List data) {
    if (_channel != null && _channel!.tryHandleBinary(data)) return;

    if (data.length < 4) return;

    final roomLen = data[0];
    if (data.length < 2 + roomLen) return;

    final peerLen = data[1 + roomLen];
    if (data.length < 2 + roomLen + peerLen) return;

    final peerId = CallumProtocol.decodeId(data, 2 + roomLen, peerLen);
    if (peerId == config.peerId) return;

    final audioOffset = 2 + roomLen + peerLen;
    final audioLen = data.length - audioOffset;
    if (audioLen == 0) return;

    _handlePeerAudio(peerId, Pcm.fromBytes(Uint8List.sublistView(data, audioOffset)));
  }

  void _handlePeerAudio(String peerId, Int16List samples) {
    if (!_peers.containsKey(peerId)) {
      _peers[peerId] = _PeerTrack(peerId);
      _listener?.onPeerJoined(peerId);
    }
    _ensureMix().enqueuePeerAudio(peerId, samples);
  }

  void _onPeerPositionChanged(String peerId, double x, double y, double z) {
    _listener?.onPeerMoved(peerId, x, y, z);

    final VoiceChannelV2? channel = _channel;
    if (!config.enableSpatialAudio || channel == null) return;

    // The pan is computed here against the local listener position and handed
    // to the mixer, which slews to it: a peer moving behind you changes the
    // stereo image without a step in the audio.
    final SpatialGains gains = channel.gainsFor(
        x, y, z, _peerSourceGains[peerId] ?? 1.0);
    _ensureMix().setPeerGains(peerId, gains.left, gains.right);
  }

  void _checkSpeaking() {
    final MixEngine? mix = _mix;
    for (final entry in _peers.entries) {
      final peerId = entry.key;
      final track = entry.value;

      final rms = mix?.peerRms(peerId) ?? 0.0;
      final isSpeaking = rms > _speakingRmsThreshold;

      if (isSpeaking != track.isSpeaking) {
        track.isSpeaking = isSpeaking;
        if (isSpeaking) {
          _listener?.onPeerSpeaking(peerId);
        } else {
          _listener?.onPeerStopped(peerId);
        }
      }
      track.rmsLevel = rms;
    }
  }

  void _sendText(String text) {
    _webSocket?.sink.add(text);
  }

  void _sendBinary(Uint8List data) {
    final webSocket = _webSocket;
    if (webSocket == null) return;
    try {
      webSocket.sink.add(data);
    } catch (e) {
      _raiseError(e);
    }
  }

  void _reportLatency() {
    final micros = latencyMicros;
    if (micros == 0 || micros == _lastLatencyMicros) return;
    _lastLatencyMicros = micros;
    _listener?.onLatencyMeasured(micros);
  }

  void _notifyDegraded(String reason) {
    _degradedReason = reason;
    _listener?.onTransportDegraded(reason);
  }

  void _handleClose(int? closeCode, String? closeReason) {
    if (closeCode == 1008 || closeCode == 4001) {
      _listener?.onAuthFailed(closeReason ?? 'Authentication failed');
      _mayReconnect = false;
    }
  }

  void _handleDisconnect() {
    final bool wasLive = isConnected;
    final bool wasRetrying = _state == VoiceClientState.reconnecting;

    // A failed attempt has no room of its own: keep the one to go back to.
    if (_currentRoom != null) {
      _prevRoom = _currentRoom;
      _prevMicEnabled = _micEnabled;
    }

    _cleanup();

    if (wasLive) {
      _setState(VoiceClientState.disconnected);
      _listener?.onDisconnected();
    }

    if ((wasLive || wasRetrying) &&
        _mayReconnect &&
        config.autoReconnect &&
        _reconnectAttempts < config.maxReconnectAttempts) {
      _reconnectAttempts++;
      _setState(VoiceClientState.reconnecting);
      _listener?.onReconnecting(_reconnectAttempts);

      _reconnectTimer = Timer(Duration(milliseconds: config.reconnectDelayMs), () {
        _reconnectTimer = null;
        if (_mayReconnect) _openSocket();
      });
      return;
    }

    _prevRoom = null;
    _prevMicEnabled = false;
    _setState(VoiceClientState.disconnected);
  }

  void _stopTimers() {
    _speakingTimer?.cancel();
    _speakingTimer = null;
    _latencyTimer?.cancel();
    _latencyTimer = null;
  }

  void _cleanup() {
    _stopMic();
    _stopTimers();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    // A session torn down never pins a codec: release awaited joins rather
    // than making them ride their timeout.
    _completeCodecWaiters();

    final peerIds = _peers.keys.toList();
    _peers.clear();
    _peerSourceGains.clear();
    for (final peerId in peerIds) {
      _listener?.onPeerLeft(peerId);
    }

    _channel?.clearPeers();
    _channel?.deactivate();
    _channel?.forgetSession();
    unawaited(_platform?.stopCapture() ?? Future<void>.value());
    _mix?.stop();
    _mix?.clearPeers();

    final WebSocketChannel? socket = _webSocket;
    _webSocket = null; // first, so its close event is recognised as stale
    if (socket != null) {
      unawaited(socket.sink.close().then<void>((_) {}, onError: (Object _) {}));
    }

    _currentRoom = null;
  }

  void _stopMic() {
    if (!_micEnabled) return;
    _micEnabled = false;
    unawaited(_platform?.stopCapture() ?? Future<void>.value());
  }

  void _setState(VoiceClientState newState) {
    if (_state == newState) return;
    _state = newState;
    _listener?.onStateChanged(newState);
  }

  void _raiseError(dynamic error) {
    _listener?.onError(error);
  }
}

/// Speaking-detection state for one remote peer.
class _PeerTrack {
  final String peerId;
  bool isSpeaking = false;
  double rmsLevel = 0.0;

  _PeerTrack(this.peerId);
}

/// Bridges the channel's control writes onto the client's socket.
class _Control implements V2Control {
  _Control(this._client);

  final VoiceClient _client;

  @override
  void sendText(String json) => _client._sendText(json);

  @override
  void sendBinary(Uint8List data) => _client._sendBinary(data);
}

/// Bridges the channel's callbacks onto the client's mixer and listeners.
class _ChannelListener implements V2Listener {
  _ChannelListener(this._client);

  final VoiceClient _client;

  @override
  void onPcmReady(String peerId, Int16List samples) =>
      _client._handlePeerAudio(peerId, samples);

  @override
  void onPeerPosition(String peerId, double x, double y, double z) =>
      _client._onPeerPositionChanged(peerId, x, y, z);

  @override
  void onDegraded(String reason) => _client._notifyDegraded(reason);

  @override
  void onCodecConfigured(String roomCodec) {
    _client._completeCodecWaiters();
    _client._listener?.onCodecChanged(roomCodec);
  }

  @override
  void onPeersListed(List<String> peers) {
    for (final peerId in peers) {
      if (peerId == _client.config.peerId) continue;
      if (!_client._peers.containsKey(peerId)) {
        _client._peers[peerId] = _PeerTrack(peerId);
        _client._listener?.onPeerJoined(peerId);
      }
    }
  }
}
