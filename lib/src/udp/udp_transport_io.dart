// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'udp_socket.dart';

/// Native UDP transport: `RawDatagramSocket`, the same data plane the Go
/// relay, web (WebRTC aside), .NET, Java and Unity SDKs interoperate with.
/// UDP is what removes the head-of-line blocking the vendor page describes —
/// a dropped datagram costs one frame, not the queue behind it.

bool isUdpAvailable() => true;

/// Resolve the relay host the way the Java client does: prefer an explicit
/// A record, since a relay reachable on IPv4 is the common deployment and a
/// dual-stack host would otherwise rotate between families per lookup.
Future<String?> resolveHost(String host) async {
  final InternetAddress? literal = InternetAddress.tryParse(host);
  if (literal != null) return literal.address;
  try {
    final List<InternetAddress> v4 =
        await InternetAddress.lookup(host, type: InternetAddressType.IPv4);
    if (v4.isNotEmpty) return v4.first.address;
    final List<InternetAddress> any = await InternetAddress.lookup(host);
    return any.isEmpty ? null : any.first.address;
  } catch (_) {
    return null;
  }
}

/// Bind an ephemeral IPv4 socket, or null when the platform refuses one.
Future<CallumUdpSocket?> openUdpSocket() async {
  try {
    final RawDatagramSocket raw =
        await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    return _RawUdpSocket(raw);
  } catch (_) {
    return null;
  }
}

class _RawUdpSocket implements CallumUdpSocket {
  _RawUdpSocket(this._raw);

  final RawDatagramSocket _raw;
  StreamSubscription<RawSocketEvent>? _sub;
  bool _closed = false;

  @override
  int get localPort => _raw.port;

  @override
  void listen(
      void Function(Uint8List datagram, String remoteHost, int remotePort) handler,
      {void Function(Object error)? onError}) {
    _sub = _raw.listen((RawSocketEvent event) {
      if (event != RawSocketEvent.read || _closed) return;
      Datagram? d = _raw.receive();
      // Drain everything queued in this event; a burst of voice frames must
      // not wait for the next poll.
      while (d != null) {
        try {
          handler(d.data, d.address.address, d.port);
        } catch (Object e) {
          if (onError != null) onError(e);
        }
        d = _raw.receive();
      }
    }, onError: onError);
  }

  @override
  void send(Uint8List datagram, String host, int port) {
    if (_closed) return;
    final InternetAddress? address = InternetAddress.tryParse(host);
    if (address == null) return; // resolveHost() owes us a literal.
    _raw.send(datagram, address, port);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _sub?.cancel();
    _raw.close();
  }
}
