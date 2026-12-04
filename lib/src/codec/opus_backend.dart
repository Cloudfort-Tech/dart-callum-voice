// Copyright Cloudfort. All Rights Reserved.

/// Opus backend selection.
///
/// The native (dart:ffi + libopus) implementation is exported only when
/// `dart.library.io` is present, so the web compilation graph never sees
/// `dart:ffi` and the package still builds for flutter build web. On web the
/// stub answers "no codec", and the channel negotiates PCM inside v2 framing
/// plus an explicit degraded event — the same rule every other platform
/// follows when libopus is missing.
export 'opus_backend_stub.dart'
    if (dart.library.io) 'opus_backend_ffi.dart';
