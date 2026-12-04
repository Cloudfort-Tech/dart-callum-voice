// Copyright Cloudfort. All Rights Reserved.

import 'udp_socket.dart';

/// Web build of the UDP transport: browsers cannot open raw UDP sockets, so
/// the channel keeps audio on the WebSocket carrier with v2 framing and
/// reports a `degraded` event naming the platform limit. This is the honest
/// counterpart of the documented browser constraint, not a silent fallback.

bool isUdpAvailable() => false;

Future<String?> resolveHost(String host) async => null;

Future<CallumUdpSocket?> openUdpSocket() async => null;
