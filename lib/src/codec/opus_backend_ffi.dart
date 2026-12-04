// Copyright Cloudfort. All Rights Reserved.

import 'dart:ffi' as ffi;
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as pkgffi;

import 'opus_handles.dart';

/// Native Opus backend: thin dart:ffi bindings over libopus.
///
/// The settings below are applied through the real libopus control calls, so
/// `inbandFec` / `dtx` / `expectedPacketLossPercent` from VoiceConfig reach
/// the encoder for real and the read-back getters report what the codec will
/// actually put on the wire (the same rule the Java SDK documents for
/// Concentus and the .NET SDK for OpusEncoderWrapper).
///
/// Constant values are taken from libopus `opus_defines.h` (checked against
/// the header bundled with the native carrier package, 2026-12-04):
///   OPUS_APPLICATION_VOIP         2048   (enables FEC/DTX-relevant speech mode)
///   OPUS_SIGNAL_VOICE             3001   (with VOIP application: full speech path)
///   OPUS_SET_BITRATE              4002
///   OPUS_SET_VBR                  4006   (DTX only takes effect on a varying bitrate)
///   OPUS_SET_COMPLEXITY           4010
///   OPUS_SET_INBAND_FEC           4012   OPUS_GET_INBAND_FEC 4013
///   OPUS_SET_PACKET_LOSS_PERC     4014   OPUS_GET_PACKET_LOSS_PERC 4015
///   OPUS_SET_DTX                  4016   OPUS_GET_DTX 4017
///   OPUS_SET_SIGNAL               4024
/// libopus takes the expected packet loss as a percentage 0–100, so the value
/// is clamped to that range rather than passed through unchecked.

// ---------------------------------------------------------------------------
// C signatures.

typedef _CreateNative = ffi.Pointer<ffi.Void> Function(
    ffi.Int32, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Int32>);
typedef _CreateDart = ffi.Pointer<ffi.Void> Function(
    int, int, int, ffi.Pointer<ffi.Int32>);

// `opus_decoder_create(Fs, channels, error)` — three arguments, not the
// encoder's four.
typedef _CreateDecoderNative = ffi.Pointer<ffi.Void> Function(
    ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Int32>);
typedef _CreateDecoderDart = ffi.Pointer<ffi.Void> Function(
    int, int, ffi.Pointer<ffi.Int32>);

// `opus_encoder_ctl(void*, int request, ...)` is variadic in C. Dart FFI
// cannot express varargs, so the two call shapes this SDK actually uses are
// bound as concrete signatures: (Pointer, int, int) for the SET requests and
// (Pointer, int, Pointer<int>) for the GET requests. That is the same
// approach the bundling package itself uses and it is ABI-correct for int
// arguments on Android (arm64-v8a / armeabi-v7a / x86 / x86_64) and iOS.
typedef _CtlSetNative = ffi.Int32 Function(
    ffi.Pointer<ffi.Void>, ffi.Int32, ffi.Int32);
typedef _CtlSetDart = int Function(ffi.Pointer<ffi.Void>, int, int);

typedef _CtlGetNative = ffi.Int32 Function(
    ffi.Pointer<ffi.Void>, ffi.Int32, ffi.Pointer<ffi.Int32>);
typedef _CtlGetDart = int Function(
    ffi.Pointer<ffi.Void>, int, ffi.Pointer<ffi.Int32>);

typedef _EncodeNative = ffi.Int32 Function(ffi.Pointer<ffi.Void>,
    ffi.Pointer<ffi.Int16>, ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.Int32);
typedef _EncodeDart = int Function(ffi.Pointer<ffi.Void>,
    ffi.Pointer<ffi.Int16>, int, ffi.Pointer<ffi.Uint8>, int);

// `opus_decode(st, data, len, pcm, frame_size, decode_fec)`: `data` is a
// plain (nullable in C) pointer, but dart:ffi imported signatures take
// non-optional pointers — the conceal path passes `nullptr` via
// [ffi.nullPointer], never a Dart `null`.
typedef _DecodeNative = ffi.Int32 Function(ffi.Pointer<ffi.Void>,
    ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Pointer<ffi.Int16>, ffi.Int32,
    ffi.Int32);
typedef _DecodeDart = int Function(ffi.Pointer<ffi.Void>,
    ffi.Pointer<ffi.Uint8>, int, ffi.Pointer<ffi.Int16>, int, int);

typedef _DestroyNative = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _DestroyDart = void Function(ffi.Pointer<ffi.Void>);

typedef _VersionNative = ffi.Pointer<pkgffi.Utf8> Function();
typedef _VersionDart = ffi.Pointer<pkgffi.Utf8> Function();

typedef _StrErrorNative = ffi.Pointer<pkgffi.Utf8> Function(ffi.Int32);
typedef _StrErrorDart = ffi.Pointer<pkgffi.Utf8> Function(int);

/// Loaded libopus, or null when no copy of the library is present.
class _LibOpus {
  _LibOpus(this.library)
      : encoderCreate =
            library.lookupFunction<_CreateNative, _CreateDart>('opus_encoder_create'),
        decoderCreate = library
            .lookupFunction<_CreateDecoderNative, _CreateDecoderDart>('opus_decoder_create'),
        encoderCtlSet =
            library.lookupFunction<_CtlSetNative, _CtlSetDart>('opus_encoder_ctl'),
        encoderCtlGet =
            library.lookupFunction<_CtlGetNative, _CtlGetDart>('opus_encoder_ctl'),
        encode = library.lookupFunction<_EncodeNative, _EncodeDart>('opus_encode'),
        decode = library.lookupFunction<_DecodeNative, _DecodeDart>('opus_decode'),
        encoderDestroy =
            library.lookupFunction<_DestroyNative, _DestroyDart>('opus_encoder_destroy'),
        decoderDestroy =
            library.lookupFunction<_DestroyNative, _DestroyDart>('opus_decoder_destroy'),
        versionString =
            library.lookupFunction<_VersionNative, _VersionDart>('opus_get_version_string'),
        strerror = library.lookupFunction<_StrErrorNative, _StrErrorDart>('opus_strerror');

  final ffi.DynamicLibrary library;

  final _CreateDart encoderCreate;
  final _CreateDecoderDart decoderCreate;
  final _CtlSetDart encoderCtlSet;
  final _CtlGetDart encoderCtlGet;
  final _EncodeDart encode;
  final _DecodeDart decode;
  final _DestroyDart encoderDestroy;
  final _DestroyDart decoderDestroy;
  final _VersionDart versionString;
  final _StrErrorDart strerror;

  /// Where libopus came from, e.g. "libopus 1.5.2" as reported by the library
  /// itself — never a guessed version string.
  late final String name = () {
    try {
      return versionString().toDartString();
    } catch (_) {
      return 'libopus (version unknown)';
    }
  }();

  static _LibOpus? _cached;
  static bool _probed = false;

  /// Resolve libopus once.
  ///
  /// * Android: `libopus.so` is packaged for every ABI by the `flutter_opus`
  ///   native carrier (android/src/main/jniLibs/<abi>/libopus.so); the linker
  ///   resolves that soname from the app's native-library path.
  /// * iOS / macOS: `flutter_opus`'s pod force-loads a static `libopus.a` into
  ///   the app binary, so the symbols live in the process image and
  ///   `DynamicLibrary.process()` finds them. (This is the exact mechanism the
  ///   bundling package's own loader uses; no plugin channel is involved.)
  /// * Desktop fallbacks try the usual shared-library spellings.
  ///
  /// Nothing here throws on a machine without libopus — the caller degrades
  /// to PCM inside v2 framing and emits a `degraded` event.
  static _LibOpus? load() {
    if (_probed) return _cached;
    _probed = true;
    for (final String candidate in _candidateNames()) {
      try {
        final ffi.DynamicLibrary lib = candidate == _process
            ? ffi.DynamicLibrary.process()
            : ffi.DynamicLibrary.open(candidate);
        _cached = _LibOpus(lib);
        break;
      } catch (_) {
        // Try the next spelling.
      }
    }
    return _cached;
  }

  static const String _process = '<process>';

  static List<String> _candidateNames() {
    if (Platform.isAndroid) return const ['libopus.so'];
    if (Platform.isIOS || Platform.isMacOS) {
      return const [_process, 'libopus.dylib'];
    }
    if (Platform.isWindows) {
      return const [_process, 'opus.dll', 'libopus.dll'];
    }
    return const [
      _process,
      'libopus.so.0',
      'libopus.so',
      'libopus.dylib',
    ];
  }
}

bool isOpusAvailable() => _LibOpus.load() != null;

/// What the negotiated codec will actually be, for stats and for the app.
String opusLibraryName() {
  final _LibOpus? lib = _LibOpus.load();
  return lib == null ? 'none' : lib.name;
}

// ---------------------------------------------------------------------------
// Encoder.

class _FfiOpusEncoder implements OpusEncoderHandle {
  _FfiOpusEncoder(this._lib, this._enc, this.frameSamples, this._packet,
      this._usesInbandFec, this._packetLossPercent, this._usesDtx);

  final _LibOpus _lib;
  final ffi.Pointer<ffi.Void> _enc;
  final ffi.Pointer<ffi.Uint8> _packet;

  @override
  final int frameSamples;

  bool _closed = false;

  bool _usesInbandFec;
  int _packetLossPercent;
  bool _usesDtx;

  @override
  bool get usesInbandFec => _usesInbandFec;

  @override
  int get packetLossPercent => _packetLossPercent;

  @override
  bool get usesDtx => _usesDtx;

  @override
  Uint8List? encodeFrame(Int16List frame) {
    if (_closed) return null;
    final ffi.Pointer<ffi.Int16> pcm = pkgffi.malloc<ffi.Int16>(frame.length);
    try {
      pcm.asTypedList(frame.length).setAll(0, frame);
      final int size =
          _lib.encode(_enc, pcm, frame.length, _packet, kOpusMaxPacketBytes);
      // OPUS_OK is 0; a positive return is the packet size; BAD_ARG (-1) and
      // INTERNAL_ERROR (-3) mean the frame was not encoded.
      if (size <= 0) return null;
      return Uint8List.fromList(_packet.asTypedList(size));
    } finally {
      pkgffi.malloc.free(pcm);
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _lib.encoderDestroy(_enc);
    pkgffi.malloc.free(_packet);
  }
}

OpusEncoderHandle? createOpusEncoder({
  required int sampleRate,
  required int frameMilliseconds,
  required int bitrateBitsPerSecond,
  required int complexity,
  required bool inbandFec,
  required int expectedPacketLossPercent,
  required bool dtx,
}) {
  final _LibOpus? lib = _LibOpus.load();
  if (lib == null) return null;
  if (!isValidOpusFrameMilliseconds(frameMilliseconds)) {
    throw ArgumentError.value(frameMilliseconds, 'frameMilliseconds',
        'opus frame size must be one of 2/3/5/10/20/40/60 ms');
  }

  final ffi.Pointer<ffi.Int32> error = pkgffi.malloc<ffi.Int32>(1);
  ffi.Pointer<ffi.Void> enc = ffi.nullPointer;
  try {
    // VOIP application plus the voice signal type is what enables the
    // speech-optimised mode and makes in-band FEC meaningful.
    enc = lib.encoderCreate(sampleRate, 1, 2048 /* OPUS_APPLICATION_VOIP */, error);
    if (error.value != 0 || enc == ffi.nullPointer) return null;

    void set(int request, int value) {
      // A failing ctl call is not fatal; the read-backs below report the
      // state the encoder actually ended in.
      lib.encoderCtlSet(enc, request, value);
    }

    set(4002 /* OPUS_SET_BITRATE */, bitrateBitsPerSecond < 6000 ? 6000 : bitrateBitsPerSecond);
    set(4024 /* OPUS_SET_SIGNAL */, 3001 /* OPUS_SIGNAL_VOICE */);
    if (complexity >= 0) {
      set(4010 /* OPUS_SET_COMPLEXITY */, complexity > 10 ? 10 : complexity);
    }
    set(4012 /* OPUS_SET_INBAND_FEC */, inbandFec ? 1 : 0);
    // The loss figure sizes how much redundancy FEC carries.
    final int loss = expectedPacketLossPercent < 0
        ? 0
        : (expectedPacketLossPercent > 100 ? 100 : expectedPacketLossPercent);
    set(4014 /* OPUS_SET_PACKET_LOSS_PERC */, loss);
    set(4006 /* OPUS_SET_VBR */, 1); // DTX only takes effect on a varying bitrate.
    set(4016 /* OPUS_SET_DTX */, dtx ? 1 : 0);

    // Read the applied values back from libopus instead of trusting the
    // requests, so stats and the `degraded` event stay honest.
    final ffi.Pointer<ffi.Int32> out = pkgffi.malloc<ffi.Int32>(1);
    bool fec = inbandFec;
    int appliedLoss = loss;
    bool appliedDtx = dtx;
    try {
      if (lib.encoderCtlGet(enc, 4013 /* OPUS_GET_INBAND_FEC */, out) == 0) {
        fec = out.value != 0;
      }
      if (lib.encoderCtlGet(enc, 4015 /* OPUS_GET_PACKET_LOSS_PERC */, out) == 0) {
        appliedLoss = out.value;
      }
      if (lib.encoderCtlGet(enc, 4017 /* OPUS_GET_DTX */, out) == 0) {
        appliedDtx = out.value != 0;
      }
    } finally {
      pkgffi.malloc.free(out);
    }

    final ffi.Pointer<ffi.Uint8> packet =
        pkgffi.malloc<ffi.Uint8>(kOpusMaxPacketBytes);
    return _FfiOpusEncoder(lib, enc, sampleRate * frameMilliseconds ~/ 1000,
        packet, fec, appliedLoss, appliedDtx);
  } catch (_) {
    if (enc != ffi.nullPointer) {
      lib.encoderDestroy(enc);
    }
    return null;
  } finally {
    pkgffi.malloc.free(error);
  }
}

// ---------------------------------------------------------------------------
// Decoder.

class _FfiOpusDecoder implements OpusDecoderHandle {
  _FfiOpusDecoder(this._lib, this._dec, this.frameSamples, this._out);

  final _LibOpus _lib;
  final ffi.Pointer<ffi.Void> _dec;
  final ffi.Pointer<ffi.Int16> _out;

  @override
  final int frameSamples;

  bool _closed = false;

  Int16List _decode(ffi.Pointer<ffi.Uint8> data, int len, int want, int fec) {
    if (_closed) return Int16List(0);
    final int count = _lib.decode(_dec, data, len, _out, want, fec);
    if (count <= 0) return Int16List(0); // INVALID_PACKET (-4) etc.: caller handles.
    return Int16List.fromList(_out.asTypedList(count));
  }

  @override
  Int16List decodeFec(Uint8List packet) {
    final ffi.Pointer<ffi.Uint8> buf = pkgffi.malloc<ffi.Uint8>(packet.length);
    try {
      buf.asTypedList(packet.length).setAll(0, packet);
      // Rebuild the frame *before* this packet from its in-band redundancy.
      return _decode(buf, packet.length, frameSamples, 1);
    } finally {
      pkgffi.malloc.free(buf);
    }
  }

  @override
  Int16List conceal() {
    // NULL packet + one-frame ask: measured 2026-12-04, libopus returns
    // exactly `frameSamples` of PLC audio. Asking for the 5760-sample output
    // capacity instead would inject 120 ms of synthetic audio per lost frame.
    return _decode(ffi.nullPointer, 0, frameSamples, 1);
  }

  @override
  Int16List decode(Uint8List packet) {
    final ffi.Pointer<ffi.Uint8> buf = pkgffi.malloc<ffi.Uint8>(packet.length);
    try {
      buf.asTypedList(packet.length).setAll(0, packet);
      return _decode(buf, packet.length, kOpusMaxFrameSamples, 0);
    } finally {
      pkgffi.malloc.free(buf);
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _lib.decoderDestroy(_dec);
    pkgffi.malloc.free(_out);
  }
}

OpusDecoderHandle? createOpusDecoder({
  required int sampleRate,
  required int frameMilliseconds,
}) {
  final _LibOpus? lib = _LibOpus.load();
  if (lib == null) return null;
  if (!isValidOpusFrameMilliseconds(frameMilliseconds)) return null;

  final ffi.Pointer<ffi.Int32> error = pkgffi.malloc<ffi.Int32>(1);
  ffi.Pointer<ffi.Void> dec = ffi.nullPointer;
  try {
    dec = lib.decoderCreate(sampleRate, 1, error);
    if (error.value != 0 || dec == ffi.nullPointer) return null;
    final ffi.Pointer<ffi.Int16> out =
        pkgffi.malloc<ffi.Int16>(kOpusMaxFrameSamples);
    return _FfiOpusDecoder(lib, dec, sampleRate * frameMilliseconds ~/ 1000, out);
  } catch (_) {
    if (dec != ffi.nullPointer) {
      lib.decoderDestroy(dec);
    }
    return null;
  } finally {
    pkgffi.malloc.free(error);
  }
}
