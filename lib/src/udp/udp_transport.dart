// Copyright Cloudfort. All Rights Reserved.

/// UDP transport selection: native sockets where `dart:io` exists, a stub
/// that declines on web so the package keeps compiling for `flutter build
/// web` (the WebSocket carrier with v2 framing stays fully functional there).
export 'udp_transport_stub.dart'
    if (dart.library.io) 'udp_transport_io.dart';
