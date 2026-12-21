/// Validates correlation IDs for chunk-wrapped WebRTC data-channel probes.
library;

import 'message_types.dart';

/// Returns the opaque ping/pong ID unchanged, or `null` for malformed data.
/// IDs contain 1–64 Unicode characters; unknown payload fields are ignored.
/// Channel provenance and message direction are enforced by the caller.
String? parseDataChannelProbeId(Map<String, dynamic> data) {
  final probeId = data[kFieldProbeId];
  if (probeId is! String || probeId.isEmpty || probeId.runes.length > 64) {
    return null;
  }
  return probeId;
}
