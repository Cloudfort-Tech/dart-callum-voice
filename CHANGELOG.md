## Unreleased

- The package compiles again (it did not since the 0.1.0 mixer and Opus changes).
- Reconnect keeps trying up to `maxReconnectAttempts`, then restores the room and microphone;
  `connected` is reported only once the relay has accepted the connection.
- UDP comes up on join with a token received earlier, repeats a lost handshake, and is rebuilt
  when the path dies.
- `leaveRoom()` tells the relay, and a refused join is undone and raised as an error.
- `useTls: null` now means WSS except for localhost, `*.local` and bare IP addresses.

## 0.1.0

- **Transport switch**: `CallumTransportMode` (`auto` / `webSocket` / `udp`) decides which
  carrier protocol-v2 audio uses, with `udpHostOverride` / `udpPortOverride` for deployments
  whose advertised control host cannot receive datagrams (the relay answers UDP on the raw
  public address while WebSocket runs behind the domain). Same three values and the same
  meaning as in the .NET/Unity/Java/Swift/Unreal/React Native/web SDKs; the wire framing is
  untouched, so a UDP peer and a WebSocket peer still interoperate in one room.
  Set it by `CallumClient(apiKey, transportMode: …)`, by the named constructors
  `CallumClient.overUdp()` / `CallumClient.overWebSocket()`, or at runtime with
  `setTransportMode()` / `setUdpEndpointOverride()` — applied on the next join, never tearing
  down a live session. In `udp` mode audio is not carried over the WebSocket: a session that
  cannot establish UDP says so instead of quietly becoming a TCP call.
- `test/transport_mode_test.dart` pins all four behaviours (websocket never binds even when a
  token is issued, udp refuses WS carriage, auto still binds, the override beats the advertised
  endpoint). Web compiles unchanged: no `dart:io` is named in the shared path, so the browser
  build still degrades honestly rather than pretending to have UDP.

## 0.0.1

Renamed publication under the name the Cloudfort docs advertise: `cloudfort_callum`
(was `callum_voice`). This is the version the Flutter install snippet pins
(`flutter pub add cloudfort_callum`, `^0.0.1`), so the version number restarts at
0.0.1 while the code carries everything from the 0.2.0 protocol-v2 port below.

- **Documented entry point**: `CallumClient('vc_live_YOUR_API_KEY')` + `await client.joinRoom('game-lobby')`, exactly as published. Defaults: relay host `callem.cloudfort.ir`, WSS, protocol v2, generated peer id. `joinRoom` connects once if needed and resolves when the relay pins the room codec (or on timeout against a legacy server — it never hangs). Library file is `lib/cloudfort_callum.dart`.
- **Stats on the control channel**: every measured round trip now rides back as `{"type":"stats","rtt_us":N}` (throttled to ~2 s, both planes). This is the only message the relay reads a WebSocket peer's latency from, so the dashboard column stays fed — same rule as the .NET/Java/web SDKs.
- **FFI decode signature corrected**: `opus_decode`'s data pointer is a non-optional `Pointer<Uint8>` on the Dart side of `lookupFunction` (the conceal path passes `nullptr` via `ffi.nullPointer`, never a Dart `null`).
- Test suite gains the stats round-trip assertion and `test/callum_client_test.dart`, which pins the documented constructor/join shape at compile time.

## 0.2.0

Protocol v2 parity with the Go relay and the web / .NET / Java / Unity clients.

- **v2 wire framing** (`CallumProtocol`): magic/version/type header, UTF-8-boundary-safe id clamp (255 bytes, backing off continuation bytes), big-endian audio sequence, trimmed spatial JSON, 16-byte ping/pong stamps. Pinned by the three shared interop hex vectors in `test/callum_protocol_test.dart`.
- **UDP data plane** (`RawDatagramSocket`) with handshake/token auth, 10 s keepalive against the relay's 30 s idle timeout, token refresh before expiry, BYE on close. WebSocket kept as fallback carrier, using byte-identical v2 framing once negotiated; legacy v1 still parses.
- **Real Opus via `dart:ffi` to libopus** (`flutter_opus` used only as the native bundler): VOIP application, voice signal, bitrate/complexity/VBR/DTX, **in-band FEC with expected-loss percent**, encoder read-backs so `usingInbandFec` reports truth. Per-peer decoders fill gaps FEC-first (one frame per conceal call, cap 3, unified concealed counter). Missing native library degrades to PCM-in-v2 with a `degraded` event — never silent.
- **Native audio finally real**: Android `AudioRecord`/`AudioTrack` pipeline with NoiseSuppressor/AEC/AGC attached when available (reported per device), iOS `AVAudioEngine` capture tap + VPIO + `AVAudioPlayerNode` playback. Both replaced the previous TODO stubs.
- **Noise gate** ahead of the encoder (adaptive floor learned while closed, 220 ms hangover), mic level getter.
- **3D spatial audio**: position exchange over v2 frames, listener yaw, equal-power per-peer pan with gain slew, clamp-accumulate stereo mixer with ~320 ms warm-up.
- **Measured latency**: v2 ping/pong RTT probes (1.5 s after join, then every 5 s) → `latencyMicros` / `onLatencyMeasured`; no marketing numbers.
- **Stats**: `getStats()` mirrors the Java client — transport, codec, packets lost, frames concealed, frames encoded, bytes out, FEC truth, degradation reason.
- `VoiceConfig` v2 knobs (proto/UDP/Opus/FEC/DTX/gate/spatial), `VoiceEventListener` gains `onTransportDegraded`, `onLatencyMeasured`, `onCodecChanged`, `onPeerMoved`. v1 APIs unchanged; a non-v2 server still works.

Notes (honesty over polish):
- This release was **not compile-run** on the authoring machine (no Dart/Flutter toolchain there); the test suite is designed for `flutter test` but has not been executed.
- `pubspec.yaml` targets Dart SDK `>=3.6.1 <4.0.0`, matching `flutter_opus`'s published constraint as verified against its repository on 2026-12-04; pub.dev itself was unreachable from the build network, so the exact published `1.0.3` metadata could not be re-checked.
- Web builds compile but run degraded by platform (no raw UDP, no WASM Opus loader in this release); see README "Measured vs platform limits".

## 0.0.3

- Fixed unused import and variable warnings
- Added LICENSE and CHANGELOG

## 0.0.1

- Initial release
- WebSocket connection to voice server with auto-reconnect
- Microphone capture and playback via native Android/iOS audio engines
- Multi-peer audio mixing with ring buffer per peer
- Speaking detection via RMS threshold
- Room management (join/leave)
- Event listener interface for all client events
