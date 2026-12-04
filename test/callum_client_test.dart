// Copyright Cloudfort. All Rights Reserved.

import 'package:cloudfort_callum/cloudfort_callum.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pins the exact shape the Cloudfort Flutter docs publish:
///
/// ```dart
/// final client = CallumClient('vc_live_YOUR_API_KEY');
/// await client.joinRoom('game-lobby');
/// ```
void main() {
  test('documented one-argument constructor fills hosted defaults', () {
    final CallumClient client = CallumClient('vc_live_test_key');
    addTearDown(client.dispose);

    expect(client.config.apiKey, 'vc_live_test_key');
    expect(client.config.server, 'callem.cloudfort.ir');
    expect(client.config.useProtocolV2, isTrue); // v2 is the documented path
    expect(client.config.useTls, isTrue); // the hosted endpoint is WSS
    expect(client.config.peerId, isNotEmpty); // generated when not supplied
    expect(client.config.peerId.length, lessThanOrEqualTo(255));
    expect(client, isA<VoiceClient>());
  });

  test('joinRoom is awaitable exactly as documented', () {
    final CallumClient client = CallumClient('vc_live_test_key');
    addTearDown(client.dispose);

    // Compiles only if the documented call site's type holds.
    final Future<void> Function(String) join = client.joinRoom;
    expect(join, isNotNull);
  });

  test('generated peer ids are unique and UTF-8 wire-safe', () {
    final Set<String> ids = <String>{
      for (var i = 0; i < 50; i++) CallumClient.generatePeerId(),
    };
    expect(ids.length, 50);
    for (final String id in ids) {
      expect(id, startsWith('flutter-'));
      expect(CallumProtocol.clampId(id).length, id.length); // no clamp needed
    }
  });

  test('caller-supplied peerId and server win over the defaults', () {
    final CallumClient client =
        CallumClient('k', server: 'relay.internal', peerId: 'player-1');
    addTearDown(client.dispose);
    expect(client.config.server, 'relay.internal');
    expect(client.config.peerId, 'player-1');
  });
}
