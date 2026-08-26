// Copyright Cloudfort. All Rights Reserved.

/// Configuration for connecting to the voice chat service
class VoiceConfig {
  /// Server address (e.g. "callem.cloudfort.ir"). Do NOT include scheme or port.
  String server;

  /// API key obtained from account registration (vc_live_...)
  String apiKey;

  /// Unique identifier for this peer / user
  String peerId;

  /// Use WSS (TLS) instead of WS. Auto-detected when null.
  bool? useTls;

  /// Audio sample rate in Hz (default 48000)
  int sampleRate;

  /// Automatically reconnect on unexpected disconnect
  bool autoReconnect;

  /// Maximum reconnection attempts before giving up
  int maxReconnectAttempts;

  /// Delay between reconnection attempts in milliseconds
  int reconnectDelayMs;

  /// Enable platform echo cancellation
  bool echoCancellation;

  /// Enable platform noise suppression
  bool noiseSuppression;

  /// Enable platform automatic gain control
  bool autoGainControl;

  VoiceConfig({
    this.server = '',
    this.apiKey = '',
    this.peerId = '',
    this.useTls,
    this.sampleRate = 48000,
    this.autoReconnect = true,
    this.maxReconnectAttempts = 5,
    this.reconnectDelayMs = 2000,
    this.echoCancellation = true,
    this.noiseSuppression = true,
    this.autoGainControl = true,
  });
}
