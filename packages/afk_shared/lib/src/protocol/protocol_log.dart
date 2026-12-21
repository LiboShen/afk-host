/// Logging seam for the pure-Dart protocol layer.
///
/// Apps inject their own logger (`hlog` on host, `vlog` on client). The
/// shared package never depends on Flutter, file I/O, or an app log service.
library;

/// Receives a human-readable protocol diagnostic.
typedef ProtocolLogSink = void Function(String message);
