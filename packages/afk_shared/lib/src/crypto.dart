/// Core Ed25519 cryptographic operations.
///
/// Provides key generation, message signing, and signature verification
/// without any storage backend. Callers are responsible for persisting
/// key material themselves (preferably via an OS-backed private-key store).
///
/// All keys and signatures are exchanged as base64-encoded strings over the wire.
library;

import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'protocol/canonical_json.dart';

/// Ed25519 algorithm instance (lazily initialized).
Ed25519 get _ed25519 => Ed25519();

/// Generate a new Ed25519 key pair.
///
/// If [seed] is provided and at least 32 bytes, it is used as the
/// deterministic seed (useful for recovery from stored private key).
/// Otherwise a random key pair is generated.
Future<SimpleKeyPair> generateKeyPair({List<int>? seed}) async {
  if (seed != null && seed.length >= 32) {
    return await _ed25519.newKeyPairFromSeed(seed.sublist(0, 32));
  }
  return await _ed25519.newKeyPair();
}

/// Derive a user ID from a public key.
///
/// userId = base64(sha256(pubkey)).substring(0, 22)
Future<String> deriveUserId(List<int> publicKeyBytes) async {
  final hash = await Sha256().hash(publicKeyBytes);
  return base64Encode(hash.bytes).substring(0, 22);
}

/// Sign a message map and return the canonical payload and base64 signature.
///
/// The [message] is serialized to canonical JSON before signing so that the
/// recipient can verify without re-serialization ambiguity.
///
/// Returns a tuple of `(payload, signature)` where:
/// - [payload] is the canonical JSON string that was signed
/// - [signature] is the base64-encoded Ed25519 signature
Future<({String payload, String signature})> signPayload({
  required SimpleKeyPair keyPair,
  required Map<String, dynamic> message,
}) async {
  final payload = canonicalJsonEncode(message);
  final data = utf8.encode(payload);
  final signature = await _ed25519.sign(data, keyPair: keyPair);
  return (payload: payload, signature: base64Encode(signature.bytes));
}

/// Verify an Ed25519 signature.
///
/// - [payload] is the exact string that was signed (canonical JSON).
/// - [signatureBase64] is the base64-encoded signature.
/// - [publicKeyBase64] is the base64-encoded Ed25519 public key.
Future<bool> verifySignature({
  required String payload,
  required String signatureBase64,
  required String publicKeyBase64,
}) async {
  try {
    final data = utf8.encode(payload);
    final signatureBytes = base64Decode(signatureBase64);
    final publicKeyBytes = base64Decode(publicKeyBase64);

    final publicKey = SimplePublicKey(
      publicKeyBytes,
      type: KeyPairType.ed25519,
    );
    final signature = Signature(signatureBytes, publicKey: publicKey);

    return await _ed25519.verify(data, signature: signature);
  } catch (_) {
    return false;
  }
}

/// Extract public key bytes from a [SimpleKeyPair].
Future<List<int>> extractPublicKeyBytes(SimpleKeyPair keyPair) async {
  final publicKey = await keyPair.extractPublicKey();
  return publicKey.bytes;
}

/// Extract private key bytes from a [SimpleKeyPair].
Future<List<int>> extractPrivateKeyBytes(SimpleKeyPair keyPair) async {
  return await keyPair.extractPrivateKeyBytes();
}

/// Encode bytes as base64 string.
String toBase64(List<int> bytes) => base64Encode(bytes);

/// Decode a base64 string to bytes.
List<int> fromBase64(String encoded) => base64Decode(encoded);
