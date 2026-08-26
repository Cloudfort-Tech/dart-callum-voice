// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'voice_client_state.dart';
import 'voice_config.dart';
import 'voice_event_listener.dart';

/// Peer state for speaking detection
class _PeerState {
  final String peerId;
  bool isSpeaking = false;
  double rmsLevel = 0.0;
  final List<int> _ring = List.filled(96000, 0);
  int _writePos = 0;
  int _length = 0;

  _PeerState(this.peerId);

  void enqueue(List<int> samples) {
    if (_length + samples.length > _ring.length) {
      int drop = _length + samples.length - _ring.length;
      _length -= drop;
    }

    for (int i = 0; i < samples.length; i++) {
      _ring[(_writePos + i) % _ring.length] = samples[i];
    }
    _writePos = (_writePos + samples.length) % _ring.length;
    _length += samples.length;
  }

  double computeRms() {
    int count = _length < 480 ? _length : 480;
    if (count == 0) return 0.0;

    double sum = 0.0;
    int start = (_writePos - count + _ring.length) % _ring.length;
    for (int i = 0; i < count; i++) {
      double v = _ring[(start + i) % _ring.length] / 32768.0;
      sum += v * v;
    }
    return sqrt(sum / count);
  }

  void clear() {
    _writePos = 0;
    _length = 0;
    isSpeaking = false;
    rmsLevel = 0.0;
  }
}

/// Cross-platform voice-chat client for Flutter
class VoiceClient {
  static const double _speakingRmsThreshold = 0.012;
  static const Duration _speakingCheckInterval = Duration(milliseconds: 80);

  final VoiceConfig config;
  VoiceEventListener? _listener;

  WebSocketChannel? _webSocket;
  VoiceClientState _state = VoiceClientState.disconnected;
  String? _currentRoom;
  bool _micEnabled = false;
  bool _speakerEnabled = false;
  int _reconnectAttempts = 0;
  String? _prevRoom;
  bool _prevMicEnabled = false;

  final Map<String, _PeerState> _peers = {};
  Timer? _speakingTimer;
  Timer? _reconnectTimer;

  VoiceClient(this.config);

  /// Set event listener
  void setListener(VoiceEventListener? listener) {
    _listener = listener;
  }

  /// Get current state
  VoiceClientState get state => _state;

  /// Check if connected
  bool get isConnected => _state.index >= VoiceClientState.connected.index;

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

  /// Connect to server
  void connect() {
    if (_state.index >= VoiceClientState.connected.index) return;

    _setState(VoiceClientState.connecting);

    final scheme = config.useTls ?? false ? 'wss' : 'ws';
    final encodedPeerId = Uri.encodeComponent(config.peerId);
    final encodedApiKey = Uri.encodeComponent(config.apiKey);

    final url = '$scheme://${config.server}/ws?room=__lobby__&peer=$encodedPeerId&api_key=$encodedApiKey';

    try {
      _webSocket = WebSocketChannel.connect(Uri.parse(url));

      _webSocket!.stream.listen(
        (message) {
          if (message is String) {
            _handleTextMessage(message);
          } else if (message is List<int>) {
            _handleBinaryMessage(message);
          }
        },
        onDone: () {
          _handleClose(_webSocket?.closeCode, _webSocket?.closeReason);
          _handleDisconnect();
        },
        onError: (error) {
          _handleClose(_webSocket?.closeCode, _webSocket?.closeReason);
          _raiseError(error);
          _handleDisconnect();
        },
      );

      // NOTE: web_socket_channel doesn't expose a connection-complete event.
      // We use a short delay as a pragmatic workaround. Auth failures are
      // detected via close codes in _handleClose(). If the connection fails,
      // onDone/onError will fire and handleDisconnect() will clean up.
      Future.delayed(const Duration(milliseconds: 200), () {
        _handleWebSocketConnected();
      });
    } catch (e) {
      _raiseError(e);
      _setState(VoiceClientState.disconnected);
    }
  }

  /// Disconnect from server
  void disconnect() {
    config.autoReconnect = false;
    _cleanup();
    _setState(VoiceClientState.disconnected);
    _listener?.onDisconnected();
  }

  /// Join a room
  void joinRoom(String roomId) {
    if (_state.index < VoiceClientState.connected.index) {
      _raiseError(Exception('Not connected'));
      return;
    }

    if (_currentRoom != null) {
      leaveRoom();
    }

    final joinObj = {
      'type': 'join',
      'room': roomId,
      'peer': config.peerId,
      'sampleRate': config.sampleRate,
    };

    _sendText(jsonEncode(joinObj));

    _currentRoom = roomId;
    _setState(VoiceClientState.inRoom);

    // Start speaking detection timer
    _speakingTimer = Timer.periodic(_speakingCheckInterval, (_) {
      _checkSpeaking();
    });

    _listener?.onRoomJoined(roomId);
  }

  /// Leave current room
  void leaveRoom() {
    if (_currentRoom == null) return;

    _stopMic();
    _speakingTimer?.cancel();
    _speakingTimer = null;

    final room = _currentRoom;

    final peerIds = _peers.keys.toList();
    _peers.clear();
    for (final peerId in peerIds) {
      _listener?.onPeerLeft(peerId);
    }

    _currentRoom = null;
    _setState(VoiceClientState.connected);
    _listener?.onRoomLeft(room ?? '');
  }

  /// Enable microphone
  void enableMic() {
    if (_micEnabled) return;
    if (_state != VoiceClientState.inRoom) {
      _raiseError(Exception('Must be in a room to enable mic'));
      return;
    }

    // TODO: Implement actual microphone capture using platform channels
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

  /// Enable speaker
  void enableSpeaker() {
    if (_speakerEnabled) return;
    _speakerEnabled = true;
    // TODO: Implement speaker routing using platform channels
    _listener?.onSpeakerEnabled();
  }

  /// Disable speaker
  void disableSpeaker() {
    if (!_speakerEnabled) return;
    _speakerEnabled = false;
    // TODO: Implement speaker routing using platform channels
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

  /// Check if peer is speaking
  bool isPeerSpeaking(String peerId) {
    return _peers[peerId]?.isSpeaking ?? false;
  }

  /// Dispose and cleanup
  void dispose() {
    config.autoReconnect = false;
    _cleanup();
  }

  // MARK: - Private Methods

  void _handleWebSocketConnected() {
    _setState(VoiceClientState.connected);
    _reconnectAttempts = 0;
    _listener?.onConnected();

    if (_prevRoom != null) {
      final restoreMic = _prevMicEnabled;
      final room = _prevRoom;
      _prevRoom = null;
      _prevMicEnabled = false;

      joinRoom(room!);
      if (restoreMic) {
        enableMic();
      }
    }
  }

  void _handleTextMessage(String text) {
    try {
      final json = jsonDecode(text);
      if (json is Map<String, dynamic>) {
        final type = json['type'];
        if (type == 'udp_token') {
          // Handle UDP token if needed
        }
      }
    } catch (e) {
      _raiseError(e);
    }
  }

  void _handleBinaryMessage(List<int> data) {
    if (data.length < 4) return;

    final roomLen = data[0];
    if (data.length < 2 + roomLen) return;

    final peerLen = data[1 + roomLen];
    if (data.length < 2 + roomLen + peerLen) return;

    final peerIdBytes = data.sublist(2 + roomLen, 2 + roomLen + peerLen);
    final peerId = utf8.decode(peerIdBytes);

    if (peerId == config.peerId) return;

    final audioOffset = 2 + roomLen + peerLen;
    final audioLen = data.length - audioOffset;
    if (audioLen == 0) return;

    final sampleCount = audioLen ~/ 2;
    final samples = <int>[];
    
    final byteData = ByteData.sublistView(Uint8List.fromList(data));
    for (int i = 0; i < sampleCount; i++) {
      final offset = audioOffset + (i * 2);
      if (offset + 1 < data.length) {
        final sample = data[offset] | (data[offset + 1] << 8);
        samples.add(sample > 32767 ? sample - 65536 : sample);
      }
    }

    _handlePeerAudio(peerId, samples);
  }

  void _handlePeerAudio(String peerId, List<int> samples) {
    if (!_peers.containsKey(peerId)) {
      _peers[peerId] = _PeerState(peerId);
      _listener?.onPeerJoined(peerId);
    }

    _peers[peerId]?.enqueue(samples);
  }

  void _checkSpeaking() {
    for (final entry in _peers.entries) {
      final peerId = entry.key;
      final peer = entry.value;

      final rms = peer.computeRms();
      final wasSpeaking = peer.isSpeaking;
      final isSpeaking = rms > _speakingRmsThreshold;

      if (isSpeaking != wasSpeaking) {
        peer.isSpeaking = isSpeaking;
        if (isSpeaking) {
          _listener?.onPeerSpeaking(peerId);
        } else {
          _listener?.onPeerStopped(peerId);
        }
      }

      peer.rmsLevel = rms;
    }
  }

  void _sendText(String text) {
    if (_webSocket != null) {
      _webSocket!.sink.add(text);
    }
  }

  void _handleClose(int? closeCode, String? closeReason) {
    if (closeCode == 1008 || closeCode == 4001) {
      _listener?.onAuthFailed(closeReason ?? 'Authentication failed');
      config.autoReconnect = false;
    }
  }

  void _handleDisconnect() {
    final wasConnected = _state.index >= VoiceClientState.connected.index;

    _prevRoom = _currentRoom;
    _prevMicEnabled = _micEnabled;

    _cleanup();

    if (!wasConnected) return;

    _setState(VoiceClientState.disconnected);
    _listener?.onDisconnected();

    if (config.autoReconnect && _reconnectAttempts < config.maxReconnectAttempts) {
      _reconnectAttempts++;
      _setState(VoiceClientState.reconnecting);
      _listener?.onReconnecting(_reconnectAttempts);

      _reconnectTimer = Timer(Duration(milliseconds: config.reconnectDelayMs), () {
        connect();
      });
    }
  }

  void _cleanup() {
    _stopMic();

    _speakingTimer?.cancel();
    _speakingTimer = null;

    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    final peerIds = _peers.keys.toList();
    _peers.clear();
    for (final peerId in peerIds) {
      _listener?.onPeerLeft(peerId);
    }

    _webSocket?.sink.close();
    _webSocket = null;

    _currentRoom = null;
  }

  void _stopMic() {
    if (!_micEnabled) return;
    // TODO: Stop actual microphone capture
    _micEnabled = false;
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
