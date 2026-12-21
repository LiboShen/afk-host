/// Signaling envelope authenticator.
///
/// Authenticates signed signaling envelopes against locally paired devices.
/// The envelope format is:
/// ```json
/// {"payload": "<canonical-json>", "sig": "<base64-signature>", "publicKey": "<base64-public-key>"}
/// ```
///
/// The lookup function is left abstract so the caller can supply keys from
/// whatever storage they use (e.g., `PairedClient` model vs raw key map).
library;

import 'dart:convert';

/// Signature verification callback.
///
/// Returns `true` if [signature] is a valid Ed25519 signature of [payload]
/// made by the holder of [publicKey].
typedef EnvelopeSignatureVerifier =
    Future<bool> Function(String payload, String signature, String publicKey);

/// Lookup callback: given a device ID, return its base64-encoded Ed25519
/// public key, or `null` if the device is not paired.
typedef PairedKeyLookup = String? Function(String deviceId);

/// Authenticate a signaling envelope.
///
/// Returns the decoded payload if the envelope is valid, or `null` with an
/// optional rejection reason via [onRejected].
Future<Map<String, dynamic>?> authenticateSignalingEnvelope({
  required Map<String, dynamic> envelope,
  required String localDeviceId,
  required PairedKeyLookup findPairedKey,
  required EnvelopeSignatureVerifier verifySignature,
  void Function(String reason)? onRejected,
}) async {
  Map<String, dynamic>? reject(String reason) {
    onRejected?.call(reason);
    return null;
  }

  final payloadString = envelope['payload'];
  final signature = envelope['sig'];
  final publicKey = envelope['publicKey'];
  if (payloadString is! String ||
      signature is! String ||
      publicKey is! String) {
    return reject('Envelope missing required fields');
  }

  Map<String, dynamic> payload;
  try {
    payload = jsonDecode(payloadString) as Map<String, dynamic>;
  } catch (_) {
    return reject('Envelope payload is not a JSON object');
  }

  final type = payload['type'];
  final fromDeviceId = payload['from'];
  final toDeviceId = payload['to'];
  final data = payload['data'];
  if (type is! String ||
      fromDeviceId is! String ||
      toDeviceId is! String ||
      data is! Map<String, dynamic>) {
    return reject('Envelope payload has an invalid schema');
  }

  if (toDeviceId != localDeviceId) {
    return reject('Envelope addressed to another device');
  }

  final pairedKey = findPairedKey(fromDeviceId);
  if (pairedKey == null) {
    return reject('Envelope sender is not paired');
  }

  if (publicKey != pairedKey) {
    return reject('Envelope public key does not match paired sender');
  }

  final isValid = await verifySignature(payloadString, signature, pairedKey);
  if (!isValid) {
    return reject('Envelope signature is invalid');
  }

  return payload;
}
