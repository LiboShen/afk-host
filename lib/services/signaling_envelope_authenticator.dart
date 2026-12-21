/// Authenticates signed signaling envelopes against locally paired devices.
///
/// Thin host adapter for the shared [authenticateSignalingEnvelope] from
/// `afk_shared`. The host uses [PairedClient] models for its lookup;
/// this adapter extracts the public key and delegates to the shared function.
library;

import 'package:afk_shared/afk_shared.dart' as afk_shared;

import '../models/paired_client.dart';

/// Lookup a [PairedClient] by device ID.
typedef PairedClientLookup = PairedClient? Function(String deviceId);

/// Authenticate a signaling envelope against the host's paired client store.
Future<Map<String, dynamic>?> authenticateSignalingEnvelope({
  required Map<String, dynamic> envelope,
  required String localDeviceId,
  required PairedClientLookup findPairedClient,
  required afk_shared.EnvelopeSignatureVerifier verifySignature,
  void Function(String reason)? onRejected,
}) async {
  return afk_shared.authenticateSignalingEnvelope(
    envelope: envelope,
    localDeviceId: localDeviceId,
    findPairedKey: (deviceId) {
      final client = findPairedClient(deviceId);
      return client?.publicKey;
    },
    verifySignature: verifySignature,
    onRejected: onRejected,
  );
}
