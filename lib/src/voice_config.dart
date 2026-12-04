// Copyright Cloudfort. All Rights Reserved.

/// Which data-plane transport the SDK is allowed (or required) to use for
/// audio. The control connection is always WebSocket; this decides whether
/// the authenticated UDP plane carries the v2 audio frames.
///
/// * [auto] — bind UDP when the relay issues a `udp_token`, otherwise keep
///   the WebSocket data plane (today's default behaviour, byte-identical v2
///   framing on either carrier).
/// * [webSocket] — never open a UDP socket, even when a token is issued.
/// * [udp] — the UDP plane is **required**: audio frames are not carried over
///   the WebSocket, and failing to establish UDP is reported loudly through
///   the `degraded` event instead of silently falling back.
///
/// Canonical name shared with the Swift, .NET/Unity, Java/Unreal and
/// React-Native/web SDKs (`CallumTransportMode`).
enum CallumTransportMode { auto, webSocket, udp }

/// Configuration for connecting to the voice chat service.
///
/// Mirrors `ir.cloudfort.callum.voice.VoiceConfig` (Java) and
/// `Callum.Voice.VoiceConfiguration` (.NET); every v2 field here changes what
/// actually reaches the relay or libopus — none are decorative.
class VoiceConfig {
  /// Server address (e.g. "callem.cloudfort.ir"). Do NOT include scheme or port.
  String server;

  /// API key obtained from account registration (vc_live_...)
  String apiKey;

  /// Unique identifier for this peer / user
  String peerId;

  /// Use WSS (TLS) instead of WS. Null means plain WS — the Java SDK's
  /// default for LAN/dev relays; the hosted product endpoint speaks WSS, so
  /// `CallumClient` sets this true unless you pass a base config otherwise.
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

  /// Speak protocol v2 (Opus, spatial, UDP data plane). Default true.
  bool useProtocolV2;

  /// Prefer the authenticated UDP data plane over the control socket.
  /// Coarse legacy switch: false disables UDP in every [transportMode]; when
  /// true, [transportMode] is the authority on whether the plane is optional,
  /// forbidden or required.
  bool enableUdp;

  /// The first-class TCP-vs-UDP switch (default [CallumTransportMode.auto],
  /// which is the historic behaviour). Applies on the next join; flipping it
  /// mid-session never tears down a live session by itself.
  CallumTransportMode transportMode;

  /// Pin the UDP endpoint host ('' = use the host the relay advertises).
  /// Needed because the hosted control plane sits behind a domain/reverse
  /// proxy (`callem.cloudfort.ir`) while UDP only answers on the raw public
  /// IP (`194.62.43.188:1111`) — an HTTP reverse proxy cannot carry UDP.
  String udpHostOverride;

  /// Pin the UDP endpoint port (0 = use the port the relay advertises).
  int udpPortOverride;

  /// Transmit Opus when the room pins it; false keeps PCM inside v2 framing.
  bool useOpus;

  /// Opus frame size in ms — one of 2/3/5/10/20/40/60 (default 20).
  int opusFrameMilliseconds;

  /// Opus target bitrate in bits/s (default 24000 — measured 2026-12-04:
  /// 20 ms @ 24 kbps with in-band FEC is 49–86 B per speech frame, ~34 kbps
  /// on the wire, against 768 kbps for the same audio as PCM).
  int opusBitrate;

  /// Encoder complexity 0–10; -1 leaves the libopus default.
  int opusComplexity;

  /// Ask libopus for in-band FEC in every packet (default true). Read back
  /// from the encoder afterwards, so stats report what really rides the wire.
  bool enableOpusFec;

  /// Expected packet loss percent, 0–100 (the libopus range), sizing how much
  /// redundancy FEC carries.
  int expectedPacketLossPercent;

  /// Discontinuous transmission: skip silence instead of encoding it.
  bool enableOpusDtx;

  /// How long to wait for the UDP handshake before falling back to the
  /// control socket.
  int udpHandshakeTimeoutSeconds;

  /// Gate the microphone before the encoder (default true).
  bool enableNoiseGate;

  /// RMS (0–1) at which the gate opens; 0 keeps the adaptive noise floor.
  double noiseGateThreshold;

  /// How long the gate stays open after speech stops, in ms.
  int noiseGateHangoverMs;

  /// Exchange positions and pan remote peers (default true).
  bool enableSpatialAudio;

  /// Full level within this distance.
  double spatialMinDistance;

  /// Fully attenuated beyond this distance.
  double spatialMaxDistance;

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
    this.useProtocolV2 = true,
    this.enableUdp = true,
    this.transportMode = CallumTransportMode.auto,
    this.udpHostOverride = '',
    this.udpPortOverride = 0,
    this.useOpus = true,
    this.opusFrameMilliseconds = 20,
    this.opusBitrate = 24000,
    this.opusComplexity = 10,
    this.enableOpusFec = true,
    this.expectedPacketLossPercent = 10,
    this.enableOpusDtx = false,
    this.udpHandshakeTimeoutSeconds = 5,
    this.enableNoiseGate = true,
    this.noiseGateThreshold = 0.012,
    this.noiseGateHangoverMs = 220,
    this.enableSpatialAudio = true,
    this.spatialMinDistance = 1.0,
    this.spatialMaxDistance = 60.0,
  });
}
