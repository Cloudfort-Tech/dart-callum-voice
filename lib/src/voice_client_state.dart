// Copyright Cloudfort. All Rights Reserved.

/// Connection state of the VoiceClient
enum VoiceClientState {
  /// Not connected, not attempting to connect
  disconnected,

  /// Establishing WebSocket connection
  connecting,

  /// Connected to server, not yet in a room
  connected,

  /// Joined a room and ready for audio
  inRoom,

  /// Attempting to reconnect after an unexpected disconnect
  reconnecting,
}
