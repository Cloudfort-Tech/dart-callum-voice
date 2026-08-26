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
}
