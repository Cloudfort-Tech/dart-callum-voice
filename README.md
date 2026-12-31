# cloudfort_callum — Callum Voice SDK for Flutter

A **Flutter plugin** for cross-platform real-time voice communication over the Callum Go relay.  
Works fully on **Android** and **iOS** (native capture + playback). **Web** connects and speaks protocol v2 over the WebSocket carrier with PCM inside v2 framing (browsers cannot open raw UDP and this build carries no WASM Opus loader — see [Platform limits](#measured-vs-platform-limits)). **Desktop** (Windows/macOS/Linux) runs the full network stack — v2 framing, UDP data plane, spatial mixing — through `dart:io`; microphone capture needs the native plugin and is currently implemented for Android/iOS only, so `enableMic()` on desktop surfaces a `degraded` event instead of pretending.  
Protocol **v2**: binary framing over an authenticated **UDP data plane** (no head-of-line blocking) with the **WebSocket control connection** as a byte-identical fallback carrier, **Opus HD with in-band FEC** through libopus, 3D spatial mixing, a noise gate ahead of the encoder, and *measured* round-trip latency.  
All **capture/playback** goes through the native plugin (`AudioRecord`/`AudioTrack` on Android, `AVAudioEngine` on iOS); all **framing, codec policy, mixing, gating and positioning** logic is in this package.

Interop: this SDK speaks the exact same wire format as the Go relay, the web JS SDK, and the .NET / Java / Unity / Kotlin clients — see the shared hex vectors pinned by `test/callum_protocol_test.dart`.

---

## Table of Contents

- [Architecture](#architecture)
- [File Structure](#file-structure)
- [Communication Protocol](#communication-protocol)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Complete Example](#complete-example)
- [API Reference](#api-reference)
- [VoiceConfig](#voiceconfig)
- [VoiceEventListener](#voiceeventlistener)
- [Platform Channels](#platform-channels)
- [Permissions](#permissions)
- [Important Notes](#important-notes)
- [Measured vs platform limits](#measured-vs-platform-limits)

---

## Architecture

```
┌────────────────────────────────────────────────────────────────────┐
│                   Callum.Voice Flutter SDK (v2)                    │
│                                                                    │
│  VoiceClient ──► VoiceChannelV2 ──┬──► CallumUdpChannel ──► UDP    │
│      │            │               │    (RawDatagramSocket,         │
│      │            │               │     v2 framing, 10 s keepalive)│
│      │            │               └──► WebSocket binary ──► WS     │
│      │            │                    (same v2 framing, fallback) │
│      │            ├──► NoiseGate (adaptive floor + hangover)       │
│      │            ├──► CallumOpusEncoder / per-peer decoders       │
│      │            │      (dart:ffi → libopus, in-band FEC, DTX)    │
│      │            └──► RTT probes → latencyMicros (measured)       │
│      ├──► MixEngine: per-peer rings, spatial pan w/ gain slew      │
│      └──► PlatformAudio (MethodChannel/EventChannel)               │
│               Android: AudioRecord/AudioTrack + AudioFX            │
│               iOS:     AVAudioEngine + VPIO + AVAudioPlayerNode    │
│  CallumProtocol: v2 framing + UTF-8-boundary-safe id clamp         │
└──────────────────────────────┬─────────────────────────────────────┘
                               ▼
                  Go relay (WS control + UDP data plane)
```

The WebSocket control channel negotiates v2 (`hello` / `join` with `proto=2`, `hello_ack`/`join_ack` with the room codec and current `peers`, `udp_token` with `{token,host,port,room_codec,expires_in}`), then the UDP plane carries audio. Once v2 is negotiated, **binary frames on the WebSocket use the identical v2 framing** — a UDP peer and a WS peer exchange byte-identical packets.

---

## File Structure

```
cloudfort_callum/
├── lib/
│   ├── cloudfort_callum.dart          # Library exports (documented import path)
│   └── src/
│       ├── callum_client.dart         # CallumClient('api-key') — docs entry point
│       ├── callum_protocol.dart       # v2 framing + UTF-8-safe id clamp
│       ├── voice_channel_v2.dart      # v2 data plane (UDP + WS binary + stats)
│       ├── voice_client.dart          # Core client logic
│       ├── voice_client_state.dart    # Connection state enum
│       ├── voice_config.dart          # Configuration class (v1 + v2)
│       ├── voice_event_listener.dart  # Event callback interface
│       ├── voice_stats.dart           # getStats() snapshot
│       ├── platform_audio.dart        # Method/Event channel bridge
│       ├── audio/
│       │   ├── pcm.dart               # int16 ↔ LE bytes, stereo mix
│       │   ├── noise_gate.dart        # Adaptive floor + hangover gate
│       │   ├── spatial_field.dart     # Listener-relative equal-power pan
│       │   └── mix_engine.dart        # Per-peer rings + stereo mixer
│       ├── codec/
│       │   ├── opus_handles.dart      # libopus constants + abstract handles
│       │   ├── opus_codec.dart        # Encoder/decoder policy (FEC-first gap fill)
│       │   ├── opus_backend.dart      # Conditional export (ffi / stub)
│       │   ├── opus_backend_ffi.dart  # dart:ffi binding to libopus
│       │   └── opus_backend_stub.dart # Web: reports Opus unavailable
│       └── udp/
│           ├── udp_socket.dart        # RawDatagramSocket abstraction
│           ├── udp_transport.dart     # Conditional export (io / stub)
│           ├── udp_transport_io.dart  # dart:io UDP
│           ├── udp_transport_stub.dart# Web: UDP unavailable
│           └── udp_data_channel.dart  # Handshake, keepalive, token, RTT
├── android/
│   └── src/main/kotlin/ir/cloudfort/callum/voice/
│       └── CallumVoicePlugin.kt       # AudioRecord/AudioTrack + AudioFX
├── ios/
│   └── Classes/
│       ├── CallumVoicePlugin.h        # iOS plugin header
│       ├── CallumVoicePlugin.m        # iOS plugin ObjC bridge
│       └── SwiftCallumVoicePlugin.swift  # AVAudioEngine + VPIO
├── test/                              # Wire vectors, codec policy, DSP, UDP
├── pubspec.yaml
└── README.md                          # This file
```

---

## Communication Protocol

### Control connection (WebSocket)
```
ws(s)://{server}/ws?room=__lobby__&peer={peerId}&api_key={apiKey}&proto=2&codec=opus&frame_ms=20&spatial=1
```
The `proto=2` query parameters announce v2 support; a server that predates v2 simply ignores them and the client falls back to legacy v1 framing (the magic byte separates the two layouts).

### v2 binary frame — identical on UDP datagrams and WS binary frames
```
┌────────┬─────────┬─────────┬─────────┬─────────┬─────────┬─────────┬─────────────┐
│ Magic  │ Version │  Type   │ RoomLen │ RoomID  │ PeerLen │ PeerID  │   Payload   │
│ 0xCF   │ 0x02    │ (1 byte)│ (1 byte)│ (N ≤255)│ (1 byte)│ (N ≤255)│  (variable) │
└────────┴─────────┴─────────┴─────────┴─────────┴─────────┴─────────┴─────────────┘
```

| Type | Value | Payload |
|------|-------|---------|
| handshake | 0x01 | JSON: `{token,room,peer,proto,codec,frame_ms,spatial,bitrate_bps,client_ts_ns}` |
| audio | 0x02 | `[4B BE seq][Opus packet | int16 LE mono PCM]` |
| spatial | 0x03 | JSON: `{"x":1.5,"y":0,"z":-2.25,"gain":1}` (trimmed, wire order) |
| ping | 0x04 | 16B BE: clientTsNs + serverTsNs (8B send also accepted) |
| pong | 0x05 | same as ping — echoed clientTsNs + fresh serverTsNs |
| bye | 0x06 | empty |
| ack | 0x07 | JSON: `{proto,codec,frame_ms,spatial,peers,server_ts_ns,token_expires_at}` |
| error | 0x08 | JSON `{error:"..."}` |

Room and peer ids are **UTF-8 with no ASCII folding** (Persian room names are real). An id longer than 255 bytes is clamped on a code-point boundary, backing off continuation bytes (`(b & 0xC0) == 0x80`) — never a raw length cast, which would split the frame.

### Audio payload
- **Opus** (default): mono, 48 kHz, 20 ms frames, 24 kbps, **in-band FEC** and optional DTX applied through `opus_encoder_ctl` and read back, so stats report what really rides the wire. Measured 2026-12-04: 49–86 B per 20 ms speech frame with FEC (~34 kbps on the wire) against 768 kbps for the same audio as PCM.
- **pcm16 fallback**: int16 LE mono inside v2 framing whenever the native Opus library is missing — announced as a `degraded` event, never silent.
- Valid Opus frame sizes: 2/3/5/10/20/40/60 ms; a single Opus packet never exceeds 1275 B (measured 2026-12-04).

### Loss recovery policy (per peer)
Sequence gaps are filled FEC-first: the first missing frame is recovered by decoding the *arriving* packet with `decode_fec`, the rest by PLC concealment — exactly one frame per conceal call, capped at 3 consecutive frames, counted in one unified `framesConcealed` stat. Measured 2026-12-04.

### UDP session
The relay issues `{type:"udp_token", token, host, port, room_codec, expires_in}` over the control channel. The client handshakes on UDP (token inside the JSON payload), keeps the session alive with a ping every 10 s (relay idle timeout 30 s), requests `{"type":"udp_token_refresh"}` before expiry, and closes with `bye`. If UDP never latches, **audio keeps flowing as v2-framed binary on the WebSocket** and the app receives one honest `degraded` event.

### Transport selection (UDP ⇄ WebSocket)

`CallumTransportMode` is the canonical, cross-SDK switch for the audio data
plane (same name and semantics in the Swift, .NET/Unity, Java/Unreal and web
SDKs). Three equivalent ways to flip it:

```dart
// 1. One variable on the config.
final config = VoiceConfig(server: 'callem.cloudfort.ir', apiKey: key, peerId: id)
  ..transportMode = CallumTransportMode.udp;

// 2. Different object construction.
final auto = CallumClient(key);                              // auto — today's behaviour
final overUdp = CallumClient.overUdp(key,
    udpHostOverride: '194.62.43.188', udpPortOverride: 1111); // UDP required
final overWs = CallumClient.overWebSocket(key);              // never opens a UDP socket

// 3. A checkbox at runtime (applies on the next join; a live session survives).
client.setTransportMode(CallumTransportMode.webSocket);
client.setUdpEndpointOverride(host: '194.62.43.188', port: 1111);
```

| Mode | On a relay `udp_token` | Audio carrier if UDP cannot come up |
| --- | --- | --- |
| `auto` (default) | bind UDP; silently keep WebSocket on failure | WebSocket, byte-identical v2 framing |
| `webSocket` | never opens a UDP socket | WebSocket, byte-identical v2 framing |
| `udp` | bind UDP, **required** | no audio over WebSocket; a `degraded` event names the failure loudly |

`enableUdp` remains the coarse legacy off-switch: `false` disables UDP in
every mode; when `true`, `transportMode` is the authority.

**Why the endpoint overrides exist (measured):** the hosted control plane is
served behind a domain/reverse proxy (`callem.cloudfort.ir`) while UDP only
answers on the raw public IP (`194.62.43.188:1111`) — an HTTP reverse proxy
cannot carry UDP — so `udpHostOverride` (`''` = advertised host) and
`udpPortOverride` (`0` = advertised port) pin the UDP endpoint independently
of the advertised one.

**Web:** browsers cannot open raw UDP, so the conditional-export seam keeps
`dart:io` out of the JS build. With `auto` the package keeps degrading exactly
as documented (a `degraded` event, audio on the WS carrier); with `udp` the
required plane cannot come up and the same switch reports that **loudly**
instead of pretending — no new `dart:io` surface is introduced anywhere in the
transport selection code.

---

## Installation

### 1. Add to `pubspec.yaml`

```yaml
dependencies:
  cloudfort_callum: ^0.1.0          # or a local path / git ref while unpublished:
  # cloudfort_callum:
  #   path: ../callum_voice
  #   git: https://github.com/Cloudfort-Tech/dart-callum-voice
```

or via CLI:

```bash
flutter pub add cloudfort_callum
```

This package depends on `web_socket_channel`, `ffi` and `flutter_opus`. `flutter_opus` is used **only as a native carrier**: its podspec/gradle force-link libopus into the app binary, and this SDK calls libopus through its own `dart:ffi` bindings (`lib/src/codec/opus_backend_ffi.dart`) — none of `flutter_opus`'s Dart API is used, because it hardcodes `decodeFec` and exposes no FEC/loss controls. If libopus is not loadable at runtime, the SDK degrades to PCM-in-v2 with a `degraded` event instead of failing.

### 2. Get Packages

```bash
flutter pub get
```

### 3. Platform Setup

#### Android

Add permissions to `android/app/src/main/AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.INTERNET" />
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />
<uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
```

#### iOS

Add to `ios/Runner/Info.plist`:

```xml
<key>NSMicrophoneUsageDescription</key>
<string>This app needs microphone access for voice chat</string>
```

---

## Quick Start

The shape published on the API-reference page works verbatim:

```dart
import 'package:cloudfort_callum/cloudfort_callum.dart';

final client = CallumClient('vc_live_YOUR_API_KEY');
await client.joinRoom('game-lobby');
client.enableMic();     // Android/iOS: real AudioRecord / AVAudioEngine capture
client.enableSpeaker(); // Android/iOS: real AudioTrack / AVAudioPlayerNode out
```

`CallumClient(apiKey)` fills the hosted defaults — relay `callem.cloudfort.ir`,
WSS, protocol v2, generated peer id — and `joinRoom` connects if needed, then
resolves when the relay has pinned the room codec (or after a timeout on a
server that negotiates nothing, so the await never hangs). Pass `server:`,
`peerId:`, `useTls:` or a full `base: VoiceConfig(...)` to override; the data
plane is selectable at construction with `transportMode:` or directly via
`CallumClient.overUdp(...)` / `CallumClient.overWebSocket(...)`
(see [Transport selection](#transport-selection-udp--websocket)).

The equivalent with the explicit configuration API (identical wire behaviour):

```dart
import 'package:cloudfort_callum/cloudfort_callum.dart';

// 1. Create config
final config = VoiceConfig(
  server: 'callem.cloudfort.ir',
  apiKey: 'vc_live_0123456789abcdef0123456789abcdef',
  peerId: 'user_123',
);

// 2. Create client
final client = VoiceClient(config);

// 3. Set listener
client.setListener(MyVoiceListener());

// 4. Connect
client.connect();

// 5. Join a room
client.joinRoom('game_room_1');

// 6. Enable microphone
client.enableMic();
```

---

## Complete Example

```dart
import 'package:flutter/material.dart';
import 'package:cloudfort_callum/cloudfort_callum.dart';

void main() {
  runApp(const VoiceChatApp());
}

class VoiceChatApp extends StatefulWidget {
  const VoiceChatApp({Key? key}) : super(key: key);

  @override
  State<VoiceChatApp> createState() => _VoiceChatAppState();
}

class _VoiceChatAppState extends State<VoiceChatApp> {
  late final VoiceClient _client;
  final List<String> _peers = [];
  final List<String> _speakingPeers = [];
  VoiceClientState _state = VoiceClientState.disconnected;
  bool _micEnabled = false;
  bool _speakerEnabled = false;

  @override
  void initState() {
    super.initState();

    _client = VoiceClient(VoiceConfig(
      server: 'callem.cloudfort.ir',
      apiKey: 'vc_live_0123456789abcdef0123456789abcdef',
      peerId: 'user_${DateTime.now().millisecondsSinceEpoch}',
      sampleRate: 48000,
      autoReconnect: true,
      maxReconnectAttempts: 5,
      reconnectDelayMs: 2000,
    ));

    _client.setListener(_VoiceListener(
      onConnected: () => setState(() {}),
      onDisconnected: () => setState(() {
        _peers.clear();
        _speakingPeers.clear();
      }),
      onReconnecting: (attempt) => setState(() {}),
      onRoomJoined: (roomId) => setState(() {}),
      onRoomLeft: (roomId) => setState(() {
        _peers.clear();
        _speakingPeers.clear();
      }),
      onPeerJoined: (peerId) => setState(() {
        _peers.add(peerId);
      }),
      onPeerLeft: (peerId) => setState(() {
        _peers.remove(peerId);
        _speakingPeers.remove(peerId);
      }),
      onPeerSpeaking: (peerId) => setState(() {
        if (!_speakingPeers.contains(peerId)) {
          _speakingPeers.add(peerId);
        }
      }),
      onPeerStopped: (peerId) => setState(() {
        _speakingPeers.remove(peerId);
      }),
      onMicEnabled: () => setState(() => _micEnabled = true),
      onMicDisabled: () => setState(() => _micEnabled = false),
      onSpeakerEnabled: () => setState(() => _speakerEnabled = true),
      onSpeakerDisabled: () => setState(() => _speakerEnabled = false),
      onError: (error) => _showError(error.toString()),
      onStateChanged: (newState) => setState(() => _state = newState),
    ));

    _client.connect();
    _client.joinRoom('game_room_1');
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Voice Error: $message')),
    );
  }

  @override
  void dispose() {
    _client.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(
          title: Text('Voice Chat — ${_state.name}'),
        ),
        body: Column(
          children: [
            // Connection status
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'State: ${_state.name}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),

            // Controls
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ElevatedButton.icon(
                  onPressed: _micEnabled
                      ? () => _client.disableMic()
                      : () => _client.enableMic(),
                  icon: Icon(_micEnabled ? Icons.mic : Icons.mic_off),
                  label: Text(_micEnabled ? 'Mute' : 'Unmute'),
                ),
                const SizedBox(width: 16),
                ElevatedButton.icon(
                  onPressed: _speakerEnabled
                      ? () => _client.disableSpeaker()
                      : () => _client.enableSpeaker(),
                  icon: Icon(_speakerEnabled
                      ? Icons.volume_up
                      : Icons.volume_off),
                  label: Text(_speakerEnabled ? 'Speaker Off' : 'Speaker On'),
                ),
              ],
            ),

            const Divider(),

            // Peers list
            Expanded(
              child: ListView.builder(
                itemCount: _peers.length,
                itemBuilder: (context, index) {
                  final peerId = _peers[index];
                  final isSpeaking = _speakingPeers.contains(peerId);
                  return ListTile(
                    leading: Icon(
                      isSpeaking ? Icons.record_voice_over : Icons.person,
                      color: isSpeaking ? Colors.green : Colors.grey,
                    ),
                    title: Text(peerId),
                    subtitle: Text(isSpeaking ? 'Speaking...' : 'Silent'),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Helper class to bridge VoiceEventListener callbacks
class _VoiceListener extends VoiceEventListener {
  _VoiceListener({
    this.onConnected,
    this.onDisconnected,
    this.onReconnecting,
    this.onAuthFailed,
    this.onRoomJoined,
    this.onRoomLeft,
    this.onPeerJoined,
    this.onPeerLeft,
    this.onPeerSpeaking,
    this.onPeerStopped,
    this.onMicEnabled,
    this.onMicDisabled,
    this.onSpeakerEnabled,
    this.onSpeakerDisabled,
    this.onError,
    this.onStateChanged,
  });

  final VoidCallback? onConnected;
  final VoidCallback? onDisconnected;
  final void Function(int)? onReconnecting;
  final void Function(String)? onAuthFailed;
  final void Function(String)? onRoomJoined;
  final void Function(String)? onRoomLeft;
  final void Function(String)? onPeerJoined;
  final void Function(String)? onPeerLeft;
  final void Function(String)? onPeerSpeaking;
  final void Function(String)? onPeerStopped;
  final VoidCallback? onMicEnabled;
  final VoidCallback? onMicDisabled;
  final VoidCallback? onSpeakerEnabled;
  final VoidCallback? onSpeakerDisabled;
  final void Function(dynamic)? onError;
  final void Function(VoiceClientState)? onStateChanged;

  @override
  void onConnected() => this.onConnected?.call();
  @override
  void onDisconnected() => this.onDisconnected?.call();
  @override
  void onReconnecting(int attempt) => this.onReconnecting?.call(attempt);
  @override
  void onAuthFailed(String reason) => this.onAuthFailed?.call(reason);
  @override
  void onRoomJoined(String roomId) => this.onRoomJoined?.call(roomId);
  @override
  void onRoomLeft(String roomId) => this.onRoomLeft?.call(roomId);
  @override
  void onPeerJoined(String peerId) => this.onPeerJoined?.call(peerId);
  @override
  void onPeerLeft(String peerId) => this.onPeerLeft?.call(peerId);
  @override
  void onPeerSpeaking(String peerId) => this.onPeerSpeaking?.call(peerId);
  @override
  void onPeerStopped(String peerId) => this.onPeerStopped?.call(peerId);
  @override
  void onMicEnabled() => this.onMicEnabled?.call();
  @override
  void onMicDisabled() => this.onMicDisabled?.call();
  @override
  void onSpeakerEnabled() => this.onSpeakerEnabled?.call();
  @override
  void onSpeakerDisabled() => this.onSpeakerDisabled?.call();
  @override
  void onError(dynamic error) => this.onError?.call(error);
  @override
  void onStateChanged(VoiceClientState newState) =>
      this.onStateChanged?.call(newState);
}
```

---

## API Reference

### VoiceClient

The main class for managing voice connections.

#### Constructor

```dart
VoiceClient(VoiceConfig config)
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `config` | `VoiceConfig` | Connection and audio configuration |

#### Properties

| Property | Type | Description |
|----------|------|-------------|
| `state` | `VoiceClientState` | Current connection state (read-only) |
| `isConnected` | `bool` | Whether connected to server |
| `isInRoom` | `bool` | Whether joined a room |
| `isMicEnabled` | `bool` | Whether microphone is active |
| `isSpeakerEnabled` | `bool` | Whether speaker output is active |
| `currentRoom` | `String?` | Current room ID (null if not in room) |
| `peers` | `List<String>` | List of peer IDs in the current room |
| `transport` | `String` | `"udp"` or `"websocket"` — the carrier actually in use |
| `isUsingUdp` | `bool` | Whether the authenticated UDP data plane is up |
| `audioCodec` | `String` | `"opus"` or `"pcm16"` — what the negotiation pinned |
| `latencyMicros` / `latencyMs` | `int` / `double` | Last **measured** round trip (0 before the first probe) |
| `degradedReason` | `String?` | Why the session runs below its requested configuration |
| `microphoneLevel` | `double` | Mic RMS (0–1) as the noise gate measured it |

#### Methods

| Method | Returns | Description |
|--------|---------|-------------|
| `setListener(listener)` | `void` | Set the event listener |
| `connect()` | `void` | Connect to the voice server |
| `disconnect()` | `void` | Disconnect from the server |
| `joinRoom(roomId)` | `void` | Join a voice room |
| `leaveRoom()` | `void` | Leave the current room |
| `enableMic()` | `void` | Enable microphone (must be in room; reports platform effects honestly) |
| `disableMic()` | `void` | Disable microphone |
| `toggleMic()` | `bool` | Toggle mic, returns new state |
| `enableSpeaker()` | `void` | Enable speaker output |
| `disableSpeaker()` | `void` | Disable speaker output |
| `toggleSpeaker()` | `bool` | Toggle speaker, returns new state |
| `isPeerSpeaking(peerId)` | `bool` | Check if a specific peer is speaking |
| `setPosition(x, y, z, [gain])` | `bool` | Publish the local listener position to the room (v2 spatial) |
| `setListenerYaw(radians)` | `void` | Rotate the local listening direction |
| `setPeerPosition(peerId, x, y, z, [gain])` | `bool` | Place a peer in the local mix (returns false when v2 is not live) |
| `measureLatency()` | `void` | Take an extra RTT sample on the primary transport |
| `setNoiseGateEnabled(enabled)` | `void` | Force the microphone gate open/closed |
| `setSpeakerphone(on)` / `setVolume(v)` | `void` | Audio routing / output volume |
| `getStats()` | `VoiceStats` | Snapshot: transport, codec, measured latency, loss, concealed frames, FEC truth |
| `dispose()` | `void` | Cleanup and release resources |

---

## VoiceConfig

Configuration for connecting to the voice chat service.

```dart
VoiceConfig({
  String server = '',
  String apiKey = '',
  String peerId = '',
  bool? useTls,
  int sampleRate = 48000,
  bool autoReconnect = true,
  int maxReconnectAttempts = 5,
  int reconnectDelayMs = 2000,
  bool echoCancellation = true,
  bool noiseSuppression = true,
  bool autoGainControl = true,
  // ── protocol v2 ──
  bool useProtocolV2 = true,
  bool enableUdp = true,
  CallumTransportMode transportMode = CallumTransportMode.auto,
  String udpHostOverride = '',
  int udpPortOverride = 0,
  bool useOpus = true,
  int opusFrameMilliseconds = 20,
  int opusBitrate = 24000,
  int opusComplexity = 10,
  bool enableOpusFec = true,
  int expectedPacketLossPercent = 10,
  bool enableOpusDtx = false,
  int udpHandshakeTimeoutSeconds = 5,
  bool enableNoiseGate = true,
  double noiseGateThreshold = 0.012,
  int noiseGateHangoverMs = 220,
  bool enableSpatialAudio = true,
  double spatialMinDistance = 1.0,
  double spatialMaxDistance = 60.0,
})
```

| Property | Type | Default | Description |
|----------|------|---------|-------------|
| `server` | `String` | `''` | Server address (e.g. `"callem.cloudfort.ir"`). Do NOT include scheme or port. |
| `apiKey` | `String` | `''` | API key from account registration (format: `vc_live_...`) |
| `peerId` | `String` | `''` | Unique identifier for this peer/user |
| `useTls` | `bool?` | `null` | `null` = WSS, except for `localhost`, `*.local` and bare IP addresses. Set `false` for a plain relay behind a domain name. |
| `sampleRate` | `int` | `48000` | Audio sample rate in Hz |
| `autoReconnect` | `bool` | `true` | Automatically reconnect on disconnect |
| `maxReconnectAttempts` | `int` | `5` | Maximum reconnection attempts |
| `reconnectDelayMs` | `int` | `2000` | Delay between reconnection attempts (ms) |
| `echoCancellation` | `bool` | `true` | Request platform echo cancellation (reported honestly per device) |
| `noiseSuppression` | `bool` | `true` | Request platform noise suppression |
| `autoGainControl` | `bool` | `true` | Request platform automatic gain control |
| `useProtocolV2` | `bool` | `true` | Speak v2: binary framing, spatial, UDP preference. False = legacy v1 PCM only. |
| `enableUdp` | `bool` | `true` | Legacy coarse switch: false disables UDP in every `transportMode`; when true, `transportMode` decides. |
| `transportMode` | `CallumTransportMode` | `auto` | The UDP ⇄ WebSocket data-plane switch: `auto` binds on a relay `udp_token` (today's behaviour), `webSocket` never opens a UDP socket, `udp` requires the plane — audio is not carried over WebSocket and a failed establishment raises a loud `degraded` event. Applies on the next join. |
| `udpHostOverride` | `String` | `''` | Pin the UDP endpoint host (`''` = relay-advertised). Needed because the control plane is reverse-proxied while UDP answers on a raw IP (`194.62.43.188:1111`). |
| `udpPortOverride` | `int` | `0` | Pin the UDP endpoint port (`0` = relay-advertised). |
| `useOpus` | `bool` | `true` | Transmit Opus when the room pins it; false keeps PCM inside v2 framing. |
| `opusFrameMilliseconds` | `int` | `20` | One of 2/3/5/10/20/40/60 — any other value is rejected by libopus. |
| `opusBitrate` | `int` | `24000` | Target bits/s. Measured 2026-12-04: 20 ms @ 24 kbps + FEC ≈ 49–86 B per speech frame. |
| `opusComplexity` | `int` | `10` | 0–10 encoder complexity; -1 leaves the libopus default. |
| `enableOpusFec` | `bool` | `true` | In-band FEC per packet. Read back from the encoder; a request that does not reach libopus raises a `degraded` event. |
| `expectedPacketLossPercent` | `int` | `10` | 0–100 (the libopus range); sizes how much redundancy FEC carries. |
| `enableOpusDtx` | `bool` | `false` | Discontinuous transmission — skip silence instead of encoding it. |
| `udpHandshakeTimeoutSeconds` | `int` | `5` | Wait for the UDP ack before degrading to WS-carried v2. |
| `enableNoiseGate` | `bool` | `true` | Gate the microphone before the encoder (silence costs no bandwidth). |
| `noiseGateThreshold` | `double` | `0.012` | RMS (0–1) floor at which the gate opens; 0 keeps the adaptive noise floor alone. |
| `noiseGateHangoverMs` | `int` | `220` | How long the gate stays open after speech stops. |
| `enableSpatialAudio` | `bool` | `true` | Exchange positions and pan remote peers. |
| `spatialMinDistance` | `double` | `1.0` | Full level within this distance. |
| `spatialMaxDistance` | `double` | `60.0` | Fully attenuated beyond this distance. |

---

## VoiceEventListener

Abstract class for receiving voice client events. All methods have empty default implementations so you only override what you need.

```dart
class MyListener extends VoiceEventListener {
  @override
  void onConnected() {
    print('Connected to server');
  }

  @override
  void onPeerSpeaking(String peerId) {
    print('$peerId is speaking');
  }
}
```

### Events

| Method | Parameters | Description |
|--------|-----------|-------------|
| `onConnected()` | — | Connection established |
| `onDisconnected()` | — | Connection lost |
| `onReconnecting(int attempt)` | `attempt` — current attempt number | Reconnection in progress |
| `onAuthFailed(String reason)` | `reason` — failure description | Authentication failed |
| `onRoomJoined(String roomId)` | `roomId` — joined room ID | Successfully joined a room |
| `onRoomLeft(String roomId)` | `roomId` — left room ID | Left a room |
| `onPeerJoined(String peerId)` | `peerId` — new peer's ID | A peer joined the room |
| `onPeerLeft(String peerId)` | `peerId` — departing peer's ID | A peer left the room |
| `onPeerSpeaking(String peerId)` | `peerId` — speaking peer's ID | Peer started speaking |
| `onPeerStopped(String peerId)` | `peerId` — silent peer's ID | Peer stopped speaking |
| `onMicEnabled()` | — | Microphone enabled |
| `onMicDisabled()` | — | Microphone disabled |
| `onSpeakerEnabled()` | — | Speaker output enabled |
| `onSpeakerDisabled()` | — | Speaker output disabled |
| `onError(dynamic error)` | `error` — error object | An error occurred |
| `onStateChanged(VoiceClientState)` | new state enum value | Connection state changed |
| `onTransportDegraded(String reason)` | `reason` — what fell short | UDP never latched, Opus library missing, a requested platform effect is absent, etc. |
| `onLatencyMeasured(int latencyMicros)` | measured round trip, µs | Each successful ping/pong — the number is measured, not printed |
| `onCodecChanged(String roomCodec)` | `"opus"` / `"pcm16"` | The room codec was pinned or re-negotiated |
| `onPeerMoved(String peerId, double x, double y, double z)` | new position | A peer published a new spatial position |

---

## Platform Channels

Native audio crosses into Dart through a **MethodChannel** plus an **EventChannel**.

### Channels
```
callum_voice            # MethodChannel
callum_voice/capture    # EventChannel — Uint8List little-endian int16 mono frames
```

### Available Methods

| Method | Parameters | Returns | Description |
|--------|-----------|---------|-------------|
| `startCapture` | `sampleRate, frameMs, echoCancellation, noiseSuppression, autoGainControl, speakerphone` | status map `{started, echoCancellation, noiseSuppression, autoGainControl, message}` | Start microphone capture at the requested rate; the map reports **which effects the device actually attached**, not which were requested. |
| `stopCapture` | — | — | Stop capture, release `AudioRecord`/tap |
| `startPlayback` | `sampleRate` | — | Start the playback sink (`AudioTrack` / `AVAudioPlayerNode`) |
| `writePlayback` | `pcm: interleaved stereo int16 LE bytes` | — | One mixer tick (10 ms); a dropped tick is a hitch, not a failure |
| `stopPlayback` | — | — | Stop and release the sink |
| `setSpeakerphone` | `on: bool` | — | Speaker/earpiece routing |
| `setVolume` | `volume: 0–2` | — | Output gain |

When a platform has no implementation (web), every call degrades quietly and `VoiceClient.enableMic()` surfaces a `degraded` event instead of pretending the microphone runs.

### Android Implementation (Kotlin)

The Android plugin at `android/src/main/kotlin/.../CallumVoicePlugin.kt` uses:
- `AudioRecord` with `VOICE_COMMUNICATION` source, 48 kHz mono int16, frame-sized reads on its own thread
- `NoiseSuppressor` / `AcousticEchoCanceler` / `AutomaticGainControl` attached when `isAvailable()` — each reported back honestly
- `AudioTrack` (stereo, `USAGE_VOICE_COMMUNICATION`) with a bounded drain queue (oldest tick dropped past 100)
- `MODE_IN_COMMUNICATION` + `setPreferredDevice` for speaker routing

### iOS Implementation (Swift)

The iOS plugin at `ios/Classes/SwiftCallumVoicePlugin.swift` uses:
- `AVAudioEngine` input tap at the frame size, converted to int16 mono via `AVAudioConverter`
- Voice-processing I/O (`setVoiceProcessingEnabled`) for echo cancellation + AGC — VPIO makes no separate noise-suppression promise, so `noiseSuppression` is reported **false** and the Dart noise gate owns that job
- `AVAudioPlayerNode` scheduled from `writePlayback` buffers; `AVAudioSession` + `overrideOutputAudioPort` for routing

---

## Permissions

### Android

| Permission | Required | Description |
|-----------|----------|-------------|
| `INTERNET` | Yes | WebSocket connection to server |
| `RECORD_AUDIO` | Yes | Microphone capture |
| `MODIFY_AUDIO_SETTINGS` | Yes | Audio routing control |
| `ACCESS_NETWORK_STATE` | Recommended | Network change detection |

Request at runtime:
```dart
import 'package:permission_handler/permission_handler.dart';

await Permission.microphone.request();
```

### iOS

| Key | Required | Description |
|-----|----------|-------------|
| `NSMicrophoneUsageDescription` | Yes | Microphone access reason |

---

## Important Notes

### Connection Flow
1. Create `VoiceConfig` with server, API key, and peer ID
2. Create `VoiceClient` with config
3. Set a `VoiceEventListener`
4. Call `connect()` — establishes WebSocket connection
5. Call `joinRoom(roomId)` — joins a voice room
6. Call `enableMic()` — starts sending audio
7. Call `enableSpeaker()` — starts receiving audio

### Audio Format
- Default: **Opus**, mono 48 kHz, 20 ms frames, 24 kbps, in-band FEC — ~34 kbps on the wire (measured 2026-12-04)
- Fallback: **PCM 16-bit** mono 48000 Hz, 960 samples/20 ms frame (~768 kbps), carried inside v2 framing when libopus is not loadable

### Latency
- `latencyMicros` is **measured**: a v2 ping/pong round trip on the primary transport (UDP when up, WS otherwise), probed 1500 ms after join and every 5000 ms thereafter, plus on demand via `measureLatency()`.
- Every measured round trip is also reported to the relay as `{"type":"stats","rtt_us":N}` (throttled to ~1 per 2 s, like the .NET/Java/web SDKs) — the relay records a WebSocket peer's latency *only* from that message, so the live dashboard shows this client's real number.
- The marketing figure "5 ms" is honest only for LAN-scale UDP paths: sub-10 ms round trips are achievable there; over the public internet the number reports the real path, which is usually tens of ms. See [Measured vs platform limits](#measured-vs-platform-limits).

### Noise Gate
- Adaptive floor learned **only while closed** (speech never raises its own threshold), opens at `max(threshold, floor×2)`, hangover 220 ms. Runs **before** the encoder, so gated silence costs no bandwidth and no Opus bits.
- `microphoneLevel` exposes the gate's last RMS reading for UI indicators.

### Spatial Audio
- Each peer position packet updates a listener-relative equal-power pan (yaw-aware, distance-faded between `spatialMinDistance` and `spatialMaxDistance`); the mixer **slews** gains (25% of the error per 10 ms tick) so crossing the field never clicks.
- `setPosition(x, y, z)` publishes the listener's own position; `setPeerPosition(peerId, x, y, z)` places a peer locally.

### Speaking Detection
- RMS threshold: **0.012** (normalized)
- Check interval: **80ms**
- Window: last **480 samples** (10ms at 48kHz)

### Ring Buffer
- Capacity: **96,000 samples** (~2 seconds at 48kHz)
- Oldest data is overwritten when full

### Auto-Reconnect
- Saves current room and mic state before disconnect
- Attempts reconnection up to `maxReconnectAttempts` times
- Restores room and mic state on successful reconnection
- Delay between attempts: `reconnectDelayMs` (default 2000ms)

### Authentication
- API key format: `vc_live_` followed by 32 hex characters
- Sent as query parameter in WebSocket URL
- Auth failures return close code `1008` or `4001`

### Multi-Peer Audio Mixing
- One ring buffer per peer (96,000 samples ≈ 2 s at 48 kHz); oldest audio is dropped when a peer outruns the mixer.
- The mixer accumulates peers into one interleaved stereo frame with **clamp-accumulate** (int16 saturation prevents wraparound), applying each peer's slewed spatial gains as it adds.
- A ~320 ms warm-up gate holds silence until buffers fill, so the first audible frames do not stutter.

### Thread Safety
- WebSocket events are handled on the Dart event loop
- Peer state uses standard Dart maps (single-threaded isolate)
- Timer-based speaking detection runs on the main isolate

### Cleanup
- Always call `dispose()` when done to release resources
- `disconnect()` disables auto-reconnect before cleaning up
- Platform audio resources are released through platform channels

---

## Measured vs platform limits

Numbers below are **measurements** from the 2026-12-04 probe of the shared Callum pipeline (Go relay + web SDK, re-verified against this SDK's pinned hex vectors) unless marked «تخمین» (estimate). Where a platform caps what any SDK can do, that is stated instead of worked around by marketing.

**Measured (2026-12-04):**
- Opus 20 ms frames at 24 kbps with in-band FEC: **49–86 bytes per speech frame** (~34 kbps on the wire) vs **768 kbps** for the same audio as PCM — the UDP plane's headline claim is a byte count, not an adjective.
- Max Opus packet: 1275 B. Valid frame sizes: 2/3/5/10/20/40/60 ms. `packet_loss_perc` range: 0–100.
- Gap recovery: the first missing frame is recoverable from the *arriving* packet via `decode_fec`; each conceal call yields exactly one frame; consecutive concealment caps at 3 frames.
- Sub-10 ms **measured** RTT is achievable on LAN UDP paths; the SDK reports the number it actually measured on every ping/pong (`latencyMicros`), including the larger values WAN paths produce.

**Platform limits (honest degradation, each announced via `onTransportDegraded`):**
- **Web**: browsers cannot open raw UDP sockets and this build has no WASM Opus loader. The SDK connects, speaks **v2 over the WebSocket binary carrier with PCM inside v2 framing** (interoperable byte-for-byte with v2 peers on other transports), and reports `degraded` once per shortfall — UDP + Opus are Android/iOS capabilities.
- **Desktop (Windows/macOS/Linux)**: the network stack is pure Dart (`dart:io` sockets, WS, v2 framing, mixing, spatial) and runs as-is. Native microphone capture/playback is implemented for Android and iOS only; `enableMic()` on desktop reports `platform microphone unavailable in this build` instead of faking audio. If a system libopus is loadable, Opus encode/decode works there too (the FFI loader tries the usual shared-library names).
- **Android**: `NoiseSuppressor`/`AEC`/`AGC` exist only on some devices; each is attached when `isAvailable()` and the startCapture status map says exactly which attached.
- **iOS**: VPIO provides echo cancellation and AGC but makes **no noise-suppression guarantee**; `noiseSuppression` is reported false and the Dart noise gate covers that duty.
- **Missing libopus** (e.g. a stripped build): audio carries PCM inside v2 framing with a `degraded` event — never a dead `useOpus` flag.
- Capture buffer latency is bounded by the platform audio stack (minimum `AudioRecord` buffer / IOBufferDuration); end-to-end voice latency is path-dominated, which is exactly what the measured RTT probe is for.

---

## License

Copyright © Cloudfort. All Rights Reserved.
