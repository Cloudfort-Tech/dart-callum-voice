// Copyright Cloudfort. All Rights Reserved.

import 'dart:typed_data';

/// The UDP surface the data channel needs, kept free of `dart:io` so the
/// handshake/keepalive logic is unit-testable with a loopback fake and the
/// web build never touches the socket APIs.
abstract class CallumUdpSocket {
  /// Deliver every received datagram to [handler] until [close].
  void listen(void Function(Uint8List datagram, String remoteHost, int remotePort) handler,
      {void Function(Object error)? onError});

  /// Send one datagram to a numeric host literal (resolve with [resolveHost]).
  void send(Uint8List datagram, String host, int port);

  /// The ephemeral local port this socket is bound to (diagnostics only).
  int get localPort;

  void close();
}
