// Copyright Cloudfort. All Rights Reserved.

/// Cloudfort Callum — real-time voice chat SDK for Flutter.
///
/// The documented entry point is [CallumClient]:
///
/// ```dart
/// import 'package:cloudfort_callum/cloudfort_callum.dart';
///
/// final client = CallumClient('vc_live_YOUR_API_KEY');
/// await client.joinRoom('game-lobby');
/// ```
///
/// [VoiceClient] with an explicit [VoiceConfig] exposes the same engine with
/// every knob (transport, codec, gate, spatial field, reconnect policy).
library cloudfort_callum;

export 'src/audio/noise_gate.dart';
export 'src/audio/spatial_field.dart';
export 'src/callum_client.dart';
export 'src/callum_protocol.dart';
export 'src/voice_channel_v2.dart';
export 'src/voice_client_state.dart';
export 'src/voice_config.dart';
export 'src/voice_event_listener.dart';
export 'src/voice_stats.dart';
export 'src/voice_client.dart';
