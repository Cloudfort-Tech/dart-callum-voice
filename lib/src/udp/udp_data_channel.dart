// Copyright Cloudfort. All Rights Reserved.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../callum_protocol.dart';
import 'udp_socket.dart';
import 'udp_transport.dart' as transport;

/// Outcome of a successful UDP handshake: the authoritative room codec and
/// session facts the relay returned in the v2 ACK packet.
class UdpHandshakeResult {
  UdpHandshakeResult({
    required this.codec,
    required this.frameMs,
    required this.spatial,
    required this.peers,
    required this.serverTsNs,
    required this.tokenExpiresAt,
  });

  /// `opus` or `pcm16`, pinned by the first joiner of the room. The relay's
  /// answer is authoritative; a client never assumes its own request won.
  final String codec;
  final int frameMs;
  final bool spatial;
  final List<String> peers;
  final int serverTsNs;
  final int tokenExpiresAt;

  @override
  String toString() =>
      'UdpHandshakeResult(codec=$codec, frameMs=$frameMs, spatial=$spatial, peers=${peers.length})';
}

typedef UdpSocketFactory = Future<CallumUdpSocket?> Function();
typedef UdpHostResolver = Future<String?> Function(String host);

/// The token-authenticated v2 UDP data plane.
///
/// Port of `ir.cloudfort.callum.voice.transport.UdpDataChannel` (Java). The
/// control channel (WebSocket or HTTP) issues a `udp_token`; this channel
/// opens an ephemeral socket, sends a v2 HANDSHAKE packet whose JSON payload
/// carries that token, waits for the relay's ACK, then shuttles framed
/// datagrams. Every datagram on this socket uses the same v2 framing as the
/// WebSocket binary carrier, so a UDP peer and a WS peer exchange
/// byte-identical audio.
///
/// A keepalive PING every [keepaliveInterval] (default 10 s) keeps the
/// relay's 30 s idle timer and the NAT binding alive. PONG payloads arrive
/// through [onPacket] like any other frame and are turned into measured RTT
/// by the owner (VoiceChannelV2), never by marketing copy.
class CallumUdpChannel {
  CallumUdpChannel({
    required this.roomId,
    required this.peerId,
    UdpSocketFactory? socketFactory,
    UdpHostResolver? hostResolver,
    this.keepaliveInterval = const Duration(seconds: 10),
    this.handshakeTimeout = const Duration(seconds: 3),
    this.handshakeResend = const Duration(milliseconds: 700),
  })  : _socketFactory = socketFactory ?? transport.openUdpSocket,
        _hostResolver = hostResolver ?? transport.resolveHost;

  final String roomId;
  final String peerId;

  final UdpSocketFactory _socketFactory;
  final UdpHostResolver _hostResolver;
  final Duration keepaliveInterval;
  final Duration handshakeTimeout;

  /// The handshake is a single datagram, so it is repeated until answered.
  final Duration handshakeResend;

  /// Every fully-framed v2 packet received after the handshake completes.
  void Function(CallumPacket packet)? onPacket;

  /// Fired when the plane drops mid-session (socket error, relay error after
  /// the latch). An intentional [close] is not a drop and does not fire it.
  void Function(String reason)? onClosed;

  CallumUdpSocket? _socket;
  String? _hostAddress;
  int _port = 0;
  bool _latched = false;
  bool _closed = false;
  Timer? _keepalive;
  final Stopwatch _monotonic = Stopwatch();

  /// Outstanding RTT probes: client timestamp -> monotonic microseconds at
  /// send, so a PONG is matched to the PING that produced it.
  final Map<int, int> _pendingPings = <int, int>{};

  int _bytesIn = 0;
  int _bytesOut = 0;
  int _datagramsIn = 0;
  int _lastReceivedMicros = 0;
  int _datagramsOut = 0;
  int _errors = 0;

  int get bytesIn => _bytesIn;

  int get bytesOut => _bytesOut;

  int get datagramsIn => _datagramsIn;

  int get datagramsOut => _datagramsOut;

  int get errors => _errors;

  bool get isOpen => _socket != null && !_closed;

  /// Open the socket, authenticate with [token], and return what the relay
  /// pinned the room to. Null (with a reason through [onClosed] when possible)
  /// when UDP is unavailable, the host does not resolve, or the ACK never
  /// arrives — the caller then decides whether WebSocket-with-v2-framing is
  /// acceptable and emits the `degraded` event itself.
  Future<UdpHandshakeResult?> start({
    required String host,
    required int port,
    required String token,
    required String codec,
    required int frameMs,
    required bool spatial,
  }) async {
    if (!transport.isUdpAvailable()) return null;
    _monotonic.start();

    _socket = await _socketFactory();
    if (_socket == null) return null;

    _hostAddress = await _hostResolver(host);
    if (_hostAddress == null) {
      await close();
      return null;
    }
    _port = port;

    final Completer<UdpHandshakeResult?> ack =
        Completer<UdpHandshakeResult?>();
    final CallumUdpSocket socket = _socket!;
    socket.listen(
      (Uint8List datagram, String remoteHost, int remotePort) {
        _onDatagram(datagram, ack);
      },
      onError: (Object error) {
        _errors++;
        if (!ack.isCompleted) {
          ack.complete(null);
        } else {
          // The live plane died mid-session (socket error after the latch):
          // that is a real drop, and the owner turns it into a degraded event.
          _fail('socket error: $error');
        }
      },
    );

    final Uint8List handshake = CallumProtocol.encodeHandshake(
        roomId, peerId, jsonEncode(<String, Object>{
      'proto': 2,
      'token': token,
      'room': roomId,
      'peer': peerId,
      'codec': codec,
      'frame_ms': frameMs,
      'spatial': spatial,
      'client_ts_ns': CallumProtocol.nowNs(),
    }));
    _write(handshake);
    final Timer resend = Timer.periodic(handshakeResend, (_) => _write(handshake));

    return ack.future.timeout(handshakeTimeout, onTimeout: () {
      // Silent relay: UDP is filtered, or the token died with the control
      // channel. Leave the decision (and the honest `degraded` event) to the
      // caller rather than pretending audio flows.
      if (!ack.isCompleted) ack.complete(null);
      return null;
    }).catchError((Object _) {
      _errors++;
      return null;
    }).whenComplete(resend.cancel);
  }

  void _onDatagram(Uint8List datagram, Completer<UdpHandshakeResult?> ack) {
    _bytesIn += datagram.length;
    _datagramsIn++;
    _lastReceivedMicros = _monotonic.elapsedMicroseconds;

    final CallumPacket? packet =
        CallumProtocol.tryDecode(datagram, 0, datagram.length);
    if (packet == null) {
      // Legacy v1 datagrams or garbage: not ours to interpret on a v2
      // session; the Java channel drops them the same way.
      return;
    }

    if (!_latched) {
      if (packet.type == CallumProtocol.typeAck) {
        final Map<String, Object?>? json = _decodeJson(packet.payload);
        if (json == null || (json['proto'] as int? ?? 0) != 2) {
          if (!ack.isCompleted) ack.completeError(const FormatException('bad ack'));
          return;
        }
        _latched = true;
        _keepalive = Timer.periodic(keepaliveInterval, (_) => _keepaliveTick());
        if (!ack.isCompleted) {
          ack.complete(UdpHandshakeResult(
            codec: json['codec'] as String? ?? CallumProtocol.codecPcm16,
            frameMs: json['frame_ms'] as int? ?? 20,
            spatial: json['spatial'] as bool? ?? false,
            peers: (json['peers'] as List<Object?>?)
                    ?.map((Object? e) => '$e')
                    .toList(growable: false) ??
                const <String>[],
            serverTsNs: (json['server_ts_ns'] as num?)?.toInt() ?? 0,
            tokenExpiresAt: (json['token_expires_at'] as num?)?.toInt() ?? 0,
          ));
        }
        return;
      }
      if (packet.type == CallumProtocol.typeError) {
        final Map<String, Object?>? json = _decodeJson(packet.payload);
        final String message = json?['error'] as String? ?? 'udp error';
        if (!ack.isCompleted) {
          ack.completeError(UdpHandshakeException(message));
        } else {
          _fail(message);
        }
        return;
      }
      // Anything else before the latch is meaningless; drop it.
      return;
    }

    if (packet.type == CallumProtocol.typeError) {
      // The relay no longer knows this session (it expired, or the address
      // changed): nothing sent here is heard any more.
      _fail(_decodeJson(packet.payload)?['error'] as String? ??
          utf8.decode(packet.payload, allowMalformed: true));
      return;
    }

    if (packet.type == CallumProtocol.typePong) {
      _accountPong(packet.payload);
    }
    if (onPacket != null) onPacket!(packet);
  }

  /// Send an RTT probe now; the PONG it produces updates [lastPongSendMicros]
  /// as it arrives, and the keepalive timer uses the same path.
  void sendPing() => _sendPing();

  void _keepaliveTick() {
    // Every ping is answered; two and a half intervals without any datagram
    // means the path is gone (network change, expired NAT binding).
    if (_monotonic.elapsedMicroseconds - _lastReceivedMicros >
        keepaliveInterval.inMicroseconds * 5 ~/ 2) {
      _fail('no answer from the relay');
      return;
    }
    _sendPing();
  }

  void _sendPing() {
    final int ts = CallumProtocol.nowNs();
    _pendingPings[ts] = _monotonic.elapsedMicroseconds;
    // Prune probes that will never be answered (15 s is 3 probe intervals).
    final int cutoff = _monotonic.elapsedMicroseconds - 15000000;
    _pendingPings.removeWhere((_, int sentAt) => sentAt < cutoff);
    _write(CallumProtocol.encodePingShort(roomId, peerId, ts));
  }

  void _accountPong(Uint8List payload) {
    final int clientTs = CallumProtocol.readTsNs(payload, 0);
    _lastPongClientTsNs = clientTs;
    _lastPongSendMicros = _pendingPings.remove(clientTs);
  }

  /// The client timestamp of the most recent PONG and the monotonic send time
  /// of its PING (null for an unsolicited one), read by the owner as it
  /// handles the PONG packet to compute measured RTT.
  int get lastPongClientTsNs => _lastPongClientTsNs;

  int? get lastPongSendMicros => _lastPongSendMicros;

  int _lastPongClientTsNs = 0;
  int? _lastPongSendMicros;

  /// One outstanding-probe hook so the owner can correlate its own PINGs.
  /// Returns the monotonic microseconds at send for [clientTsNs], if any.
  int? takePendingPing(int clientTsNs) => _pendingPings.remove(clientTsNs);

  /// Register a probe the owner sent directly through [send].
  void trackPing(int clientTsNs) =>
      _pendingPings[clientTsNs] = _monotonic.elapsedMicroseconds;

  /// Monotonic microseconds clock shared with the owner for RTT maths.
  int get monotonicMicros => _monotonic.elapsedMicroseconds;

  /// Send one framed v2 packet (audio, spatial, ping, bye...).
  void send(Uint8List framed) {
    if (!isOpen) return;
    _write(framed);
  }

  void _write(Uint8List datagram) {
    final CallumUdpSocket? socket = _socket;
    final String? host = _hostAddress;
    if (socket == null || host == null) return;
    try {
      socket.send(datagram, host, _port);
      _bytesOut += datagram.length;
      _datagramsOut++;
    } catch (_) {
      // A single send failure must not kill the voice path; the keepalive
      // loop and the relay's idle timer surface a real outage.
      _errors++;
    }
  }

  Map<String, Object?>? _decodeJson(Uint8List payload) {
    try {
      final Object? decoded = jsonDecode(utf8.decode(payload));
      return decoded is Map<String, Object?> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  void _fail(String reason) {
    if (_closed) return;
    _closed = true;
    _keepalive?.cancel();
    _socket?.close();
    if (onClosed != null) onClosed!(reason);
  }

  /// Say BYE so the relay frees the room slot and closes its billing session
  /// immediately instead of waiting for the 30 s idle timer, then shut down.
  /// An intentional close is not a failure: [onClosed] stays silent here and
  /// fires only from [_fail] when the plane genuinely drops mid-session.
  Future<void> close() async {
    if (_closed) return;
    if (_socket != null && _latched) {
      _write(CallumProtocol.encodeBye(roomId, peerId));
    }
    _closed = true;
    _keepalive?.cancel();
    _socket?.close();
    _socket = null;
  }
}

/// A handshake the relay explicitly rejected (bad token, version, ids...).
class UdpHandshakeException implements Exception {
  UdpHandshakeException(this.message);

  final String message;

  @override
  String toString() => 'UdpHandshakeException: $message';
}
