// Copyright Cloudfort. All Rights Reserved.

import 'voice_client_state.dart';

/// Abstract class for receiving voice client events
abstract class VoiceEventListener {
  /// Connection established
  void onConnected() {}

  /// Connection lost
  void onDisconnected() {}

  /// Reconnection attempt in progress
  void onReconnecting(int attempt) {}

  /// Authentication failed
  void onAuthFailed(String reason) {}

  /// Joined a room
  void onRoomJoined(String roomId) {}

  /// Left a room
  void onRoomLeft(String roomId) {}

  /// New peer joined the room
  void onPeerJoined(String peerId) {}

  /// Peer left the room
  void onPeerLeft(String peerId) {}

  /// Peer started speaking
  void onPeerSpeaking(String peerId) {}

  /// Peer stopped speaking
  void onPeerStopped(String peerId) {}

  /// Microphone enabled
  void onMicEnabled() {}

  /// Microphone disabled
  void onMicDisabled() {}

  /// Speaker enabled
  void onSpeakerEnabled() {}

  /// Speaker disabled
  void onSpeakerDisabled() {}

  /// Error occurred
  void onError(dynamic error) {}

  /// Connection state changed
  void onStateChanged(VoiceClientState newState) {}

  /// v2: the data plane could not honour what was requested — UDP never
  /// came up, the room codec is unavailable to this build, or a platform
  /// effect was requested but not provided. The reason is the raw truth, and
  /// it clears once the plane recovers.
  void onTransportDegraded(String reason) {}

  /// v2: a measured round-trip time in microseconds, produced by the SDK's
  /// periodic ping/pong probe — never a printed constant.
  void onLatencyMeasured(int latencyMicros) {}

  /// v2: the room pinned its wire codec ("opus" or "pcm16").
  void onCodecChanged(String codec) {}

  /// v2: a remote peer published a new position in the spatial field.
  void onPeerMoved(String peerId, double x, double y, double z) {}
}
