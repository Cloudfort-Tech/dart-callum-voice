// Copyright Cloudfort. All Rights Reserved.

import 'dart:convert';
import 'dart:typed_data';

/// Callum wire protocol v2 — the byte layout the Go relay speaks.
///
/// ```
/// [1B magic=0xCF][1B version=2][1B type][1B roomLen][room][1B peerLen][peer][payload]
/// ```
///
/// The same framing is used on the UDP data plane and, once negotiated, as the
/// payload of WebSocket binary frames, so a UDP peer and a WebSocket peer
/// exchange byte-identical audio. Mirrors
/// `ir.cloudfort.callum.voice.wire.CallumProtocol` (Java),
/// `Callum.Voice.Wire.CallumPacket` (.NET/Unity) and `web/callum-v2.js`.
class CallumProtocol {
  static const int magic = 0xCF;
  static const int version = 0x02;

  static const int typeHandshake = 0x01;
  static const int typeAudio = 0x02;
  static const int typeSpatial = 0x03;
  static const int typePing = 0x04;
  static const int typePong = 0x05;
  static const int typeBye = 0x06;
  static const int typeAck = 0x07;
  static const int typeError = 0x08;

  static const String codecOpus = 'opus';
  static const String codecPcm16 = 'pcm16';

  /// Audio payloads carry a sequence number so receivers can detect loss and
  /// run FEC/PLC concealment.
  static const int seqHeaderBytes = 4;

  static const int maxIdBytes = 255;

  /// 2 framing + 1 type + (1 + 255) room + (1 + 255) peer.
  static const int maxHeaderBytes = 2 + 1 + 1 + maxIdBytes + 1 + maxIdBytes;

  /// Largest payload a v2 frame may carry. Sized for the codec a room falls back
  /// to, not the preferred one: a 60 ms frame at 48 kHz PCM is 5760 bytes plus the
  /// 4-byte sequence header, where an Opus packet never exceeds 1275. A cap sized
  /// for Opus alone silently drops every frame of a room that pinned PCM.
  static const int maxPayloadBytes = 8192;

  /// The whole frame, which is also the size a UDP receive buffer must hold.
  static const int maxPacketBytes = maxHeaderBytes + maxPayloadBytes;

  CallumProtocol._();

  /// Serialise a packet. Room and peer ids are UTF-8, clamped to the one byte
  /// length header, so an over-long identifier never fragments a datagram.
  static Uint8List encode(int type, String roomId, String peerId,
      [Uint8List? payload]) {
    final room = clampId(roomId);
    final peer = clampId(peerId);
    final body = payload ?? Uint8List(0);
    final out = Uint8List(3 + 1 + room.length + 1 + peer.length + body.length);

    out[0] = magic;
    out[1] = version;
    out[2] = type;
    out[3] = room.length;
    out.setRange(4, 4 + room.length, room);

    var at = 4 + room.length;
    out[at] = peer.length;
    out.setRange(at + 1, at + 1 + peer.length, peer);
    at += 1 + peer.length;
    out.setRange(at, at + body.length, body);
    return out;
  }

  /// Audio frame: big-endian sequence number plus the Opus (or PCM) payload.
  static Uint8List encodeAudio(
      String roomId, String peerId, int seq, Uint8List frame) {
    final payload = Uint8List(seqHeaderBytes + frame.length);
    writeBe32(payload, 0, seq.toUnsigned(32));
    payload.setRange(seqHeaderBytes, payload.length, frame);
    return encode(typeAudio, roomId, peerId, payload);
  }

  static Uint8List encodeSpatial(String roomId, String peerId, String json) {
    return encode(typeSpatial, roomId, peerId,
        Uint8List.fromList(utf8.encode(json)));
  }

  static Uint8List encodeHandshake(
      String roomId, String peerId, String json) {
    return encode(typeHandshake, roomId, peerId,
        Uint8List.fromList(utf8.encode(json)));
  }

  /// Ping/pong RTT payload: 16 bytes big-endian, int64 clientTsNs then int64
  /// serverTsNs. An 8-byte send (clientTsNs only) is also accepted by the
  /// relay; [encodePingShort] produces that form.
  static Uint8List encodePing(
      String roomId, String peerId, int clientTsNs, int serverTsNs) {
    final payload = Uint8List(16);
    writeBe64(payload, 0, clientTsNs);
    writeBe64(payload, 8, serverTsNs);
    return encode(typePing, roomId, peerId, payload);
  }

  static Uint8List encodePingShort(String roomId, String peerId, int clientTsNs) {
    final payload = Uint8List(8);
    writeBe64(payload, 0, clientTsNs);
    return encode(typePing, roomId, peerId, payload);
  }

  static Uint8List encodeBye(String roomId, String peerId) {
    return encode(typeBye, roomId, peerId, null);
  }

  static bool isV2(List<int> data, int length) {
    return length >= 2 && data[0] == magic && data[1] == version;
  }

  /// Parse a v2 packet. Returns null when the buffer is not a well-formed v2
  /// frame, which is how legacy v1 audio stays readable on the same socket.
  static CallumPacket? tryDecode(List<int> data, int offset, int length) {
    if (length < 5) return null;
    if (data[offset] != magic || data[offset + 1] != version) return null;

    final type = data[offset + 2];
    final roomLen = data[offset + 3] & 0xFF;
    if (length < 5 + roomLen) return null;

    final peerLenAt = offset + 4 + roomLen;
    final peerLen = data[peerLenAt] & 0xFF;
    final peerStart = peerLenAt + 1;
    if (length < 4 + roomLen + 1 + peerLen) return null;

    final payloadStart = peerStart + peerLen;
    final payloadLen = offset + length - payloadStart;
    if (payloadLen > maxPayloadBytes) return null;

    return CallumPacket(
      type,
      decodeId(data, offset + 4, roomLen),
      decodeId(data, peerStart, peerLen),
      Uint8List.sublistView(data is Uint8List ? data : Uint8List.fromList(data),
          payloadStart, payloadStart + payloadLen),
    );
  }

  /// Reads the sequence header out of an audio payload; -1 when too short.
  static int readAudioSeq(Uint8List payload) {
    if (payload.length < seqHeaderBytes) return -1;
    return readBe32(payload, 0).toUnsigned(32);
  }

  /// The codec frame behind the audio sequence header.
  static Uint8List audioFrame(Uint8List payload) {
    if (payload.length <= seqHeaderBytes) return Uint8List(0);
    return Uint8List.sublistView(payload, seqHeaderBytes);
  }

  /// Big-endian nanosecond stamp from a ping/pong payload, or 0 when absent.
  /// The relay accepts an 8-byte send, so index 1 may not exist.
  static int readTsNs(Uint8List payload, int index) {
    if (payload.length < (index + 1) * 8) return 0;
    return readBe64(payload, index * 8);
  }

  /// Ids travel as UTF-8 bytes, the way the Go relay encodes them (`[]byte`
  /// of the string), so a room named in any script — Persian room names are
  /// real — matches between clients. Nothing here ASCII-folds them.
  static String decodeId(List<int> bytes, int offset, int length) {
    if (length == 0) return '';
    final view =
        Uint8List.sublistView(bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
            offset, offset + length);
    // The relay accepts any bytes; a malformed tail must not throw the receive
    // path down, so undecodable sequences become U+FFFD rather than an error.
    return utf8.decode(view, allowMalformed: true);
  }

  /// The length header is one byte, so an over-long id is clamped to 255 bytes
  /// on a code-point boundary rather than cast down (a 300-byte id announced
  /// as 44 bytes would split the frame) or cut mid-character.
  static Uint8List clampId(String value) {
    final bytes = utf8.encode(value);
    if (bytes.length <= maxIdBytes) return Uint8List.fromList(bytes);

    var end = maxIdBytes;
    // A continuation byte here means the clamp landed inside a multi-byte
    // character; drop back to the start of that character.
    while (end > 0 && (bytes[end] & 0xC0) == 0x80) {
      end--;
    }
    return Uint8List.fromList(bytes.sublist(0, end));
  }

  static void writeBe32(Uint8List b, int at, int v) {
    b[at] = (v >> 24) & 0xFF;
    b[at + 1] = (v >> 16) & 0xFF;
    b[at + 2] = (v >> 8) & 0xFF;
    b[at + 3] = v & 0xFF;
  }

  static int readBe32(Uint8List b, int at) {
    return ((b[at] & 0xFF) << 24) |
        ((b[at + 1] & 0xFF) << 16) |
        ((b[at + 2] & 0xFF) << 8) |
        (b[at + 3] & 0xFF);
  }

  static void writeBe64(Uint8List b, int at, int v) {
    final bd = ByteData.sublistView(b, at, at + 8);
    bd.setInt64(0, v, Endian.big);
  }

  static int readBe64(Uint8List b, int at) {
    final bd = ByteData.sublistView(b, at, at + 8);
    return bd.getInt64(0, Endian.big);
  }

  /// Current wall clock in nanoseconds, the unit `client_ts_ns` carries on the
  /// wire. Derived from milliseconds like the other SDKs; it is a stamp for
  /// the relay, while the client measures RTT on a monotonic clock.
  static int nowNs() {
    return DateTime.now().millisecondsSinceEpoch * 1000000;
  }

  /// Spatial JSON in wire order, trimmed so a position stays well under the
  /// path MTU: `{"x":1.5,"y":0,"z":-2.25,"gain":1}`.
  static String spatialJson(double x, double y, double z, double gain) {
    return '{"x":${trimNumber(x, 4)},"y":${trimNumber(y, 4)},'
        '"z":${trimNumber(z, 4)},"gain":${trimNumber(gain, 3)}}';
  }

  /// Port of `UdpDataChannel.trim`: round to [decimals], drop trailing zeros,
  /// print whole numbers without a decimal point (the shared hex vectors pin
  /// `"y":0` and `"gain":1`, not `0.0`/`1.0`).
  static String trimNumber(double value, int decimals) {
    var scale = 1.0;
    for (var i = 0; i < decimals; i++) {
      scale *= 10.0;
    }
    var rounded = (value * scale).roundToDouble() / scale;
    if (rounded == rounded.roundToDouble() && rounded.isFinite) {
      return rounded.toInt().toString();
    }
    var text = rounded.toString();
    if (text.contains('.')) {
      text = text.replaceAll(RegExp(r'0+$'), '');
      text = text.replaceAll(RegExp(r'\.$'), '');
    }
    return text;
  }
}

/// A parsed v2 frame: type, room id, peer id and the payload behind them.
class CallumPacket {
  final int type;
  final String roomId;
  final String peerId;
  final Uint8List payload;

  const CallumPacket(this.type, this.roomId, this.peerId, this.payload);

  @override
  String toString() =>
      'CallumPacket(type=$type, room=$roomId, peer=$peerId, payload=${payload.length}B)';
}
