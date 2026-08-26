# Callum.Voice Flutter SDK — Real-Time Voice Chat Library

A **Flutter plugin** for cross-platform real-time voice communication over a Go server (`phonil-opus`).  
Works on **Android**, **iOS**, and **Web**.  
All **microphone capture**, **audio playback**, **WebSocket connection**, **multi-peer audio mixing**, **speaking detection**, and **room management** logic is implemented in this plugin.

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

---

## Architecture

```
┌──────────────────────────────────────────────────────────────┐
│                Callum.Voice Flutter SDK                      │
│                                                              │
│  ┌─────────────────┐     ┌────────────────────────────┐     │
│  │   VoiceClient    │────▶│   Platform Channels        │     │
│  │                  │◀────│                            │     │
│  │ • WebSocket      │     │  Android: AudioRecord/     │     │
│  │ • Room Mgmt      │     │         AudioTrack         │     │
│  │ • Peer Tracking   │     │  iOS:     AVAudioEngine   │     │
│  │ • Speaking Detect │     │  Web:     Web Audio API   │     │
│  │ • Auto Reconnect  │     └────────────────────────────┘     │
│  └────────┬──────────┘                       ▲                │
│           │ WebSocket (PCM 16-bit mono)      │                │
│           ▼                                  │                │
│  ┌─────────────────┐                         │                │
│  │   Go Server      │──── PCM Audio ──────────┘                │
│  │  (phonil-opus)   │                                          │
│  └─────────────────┘                                           │
└──────────────────────────────────────────────────────────────┘
```

---

## File Structure

```
callum_voice/
├── lib/
│   ├── callum_voice.dart              # Library exports
│   └── src/
│       ├── voice_client_state.dart    # Connection state enum
│       ├── voice_config.dart          # Configuration class
│       ├── voice_event_listener.dart  # Event callback interface
│       └── voice_client.dart          # Core client logic
├── android/
│   └── src/main/kotlin/ir/cloudfort/callum/voice/
│       └── CallumVoicePlugin.kt       # Android platform plugin
├── ios/
│   └── Classes/
│       ├── CallumVoicePlugin.h        # iOS plugin header
│       ├── CallumVoicePlugin.m        # iOS plugin ObjC bridge
│       └── SwiftCallumVoicePlugin.swift  # iOS plugin implementation
├── pubspec.yaml                       # Package configuration
└── README.md                          # This file
```

---

## Communication Protocol

### WebSocket Connection
```
ws(s)://{server}/ws?room=__lobby__&peer={peerId}&api_key={apiKey}
```

### Binary Packet Format
```
┌──────────┬──────────┬──────────┬──────────┬──────────────┐
│ RoomLen  │ RoomID   │ PeerLen  │ PeerID   │ PCM Audio    │
│ (1 byte) │ (N bytes)│ (1 byte) │ (N bytes)│ (variable)   │
└──────────┴──────────┴──────────┴──────────┴──────────────┘
```

### Audio Format
- **PCM 16-bit signed integer**, mono, 48000 Hz
- ~960 samples per 20ms frame (~768 kbps)

### JSON Control Messages
```json
// Join room
{"type": "join", "room": "room_id", "peer": "peer_id", "sampleRate": 48000}

// UDP token (server → client)
{"type": "udp_token", "token": "..."}
```

---

## Installation

### 1. Add to `pubspec.yaml`

```yaml
dependencies:
  callum_voice:
    path: https://github.com/Cloudfort-Tech/dart-callum-voice  # Local path or git URL
```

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

```dart
import 'package:callum_voice/callum_voice.dart';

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
import 'package:callum_voice/callum_voice.dart';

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

#### Methods

| Method | Returns | Description |
|--------|---------|-------------|
| `setListener(listener)` | `void` | Set the event listener |
| `connect()` | `void` | Connect to the voice server |
| `disconnect()` | `void` | Disconnect from the server |
| `joinRoom(roomId)` | `void` | Join a voice room |
| `leaveRoom()` | `void` | Leave the current room |
| `enableMic()` | `void` | Enable microphone (must be in room) |
| `disableMic()` | `void` | Disable microphone |
| `toggleMic()` | `bool` | Toggle mic, returns new state |
| `enableSpeaker()` | `void` | Enable speaker output |
| `disableSpeaker()` | `void` | Disable speaker output |
| `toggleSpeaker()` | `bool` | Toggle speaker, returns new state |
| `isPeerSpeaking(peerId)` | `bool` | Check if a specific peer is speaking |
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
})
```

| Property | Type | Default | Description |
|----------|------|---------|-------------|
| `server` | `String` | `''` | Server address (e.g. `"callem.cloudfort.ir"`). Do NOT include scheme or port. |
| `apiKey` | `String` | `''` | API key from account registration (format: `vc_live_...`) |
| `peerId` | `String` | `''` | Unique identifier for this peer/user |
| `useTls` | `bool?` | `null` | Use WSS instead of WS. Auto-detected when null. |
| `sampleRate` | `int` | `48000` | Audio sample rate in Hz |
| `autoReconnect` | `bool` | `true` | Automatically reconnect on disconnect |
| `maxReconnectAttempts` | `int` | `5` | Maximum reconnection attempts |
| `reconnectDelayMs` | `int` | `2000` | Delay between reconnection attempts (ms) |
| `echoCancellation` | `bool` | `true` | Enable platform echo cancellation |
| `noiseSuppression` | `bool` | `true` | Enable platform noise suppression |
| `autoGainControl` | `bool` | `true` | Enable platform automatic gain control |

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

---

## Platform Channels

The Flutter SDK communicates with native platform audio APIs through **MethodChannel**.

### Channel Name
```
callum_voice
```

### Available Methods

| Method | Direction | Parameters | Description |
|--------|-----------|-----------|-------------|
| `startAudioCapture` | Flutter → Native | — | Start microphone capture |
| `stopAudioCapture` | Flutter → Native | — | Stop microphone capture |
| `startAudioPlayback` | Flutter → Native | — | Start audio playback |
| `stopAudioPlayback` | Flutter → Native | — | Stop audio playback |
| `setSpeakerphoneOn` | Flutter → Native | `on: bool` | Route audio to speaker/earpiece |

### Android Implementation (Kotlin)

The Android plugin at `android/src/main/kotlin/.../CallumVoicePlugin.kt` uses:
- `AudioRecord` with `VOICE_COMMUNICATION` source for capture
- `AudioTrack` with `VOICE_COMMUNICATION` stream for playback
- `AudioManager` for speaker routing

### iOS Implementation (Swift)

The iOS plugin at `ios/Classes/SwiftCallumVoicePlugin.swift` uses:
- `AVAudioEngine` with input node for capture
- `AVAudioEngine` with output node for playback
- `AVAudioSession` for route management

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
- **PCM 16-bit signed integer**, mono, 48000 Hz
- 960 samples per 20ms frame
- ~768 kbps bandwidth per peer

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
- Volume scaling: `min(1.0, 0.8 / peerCount)`
- Prevents clipping when multiple peers speak simultaneously

### Thread Safety
- WebSocket events are handled on the Dart event loop
- Peer state uses standard Dart maps (single-threaded isolate)
- Timer-based speaking detection runs on the main isolate

### Cleanup
- Always call `dispose()` when done to release resources
- `disconnect()` disables auto-reconnect before cleaning up
- Platform audio resources are released through platform channels

---

## License

Copyright © Cloudfort. All Rights Reserved.
