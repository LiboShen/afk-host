/// Cryptographic service for Ed25519 message signing and verification.
/// Handles secure communication with the signaling server and paired devices.
///
/// Uses the shared [generateKeyPair], [signPayload], and [verifySignature]
/// from `afk_shared` for the actual crypto operations. This class manages
/// key material in memory only. Device storage delegates persistence to a
/// platform-appropriate private-key store.
library;

import 'dart:typed_data';

import 'package:afk_shared/afk_shared.dart' as afk_shared;
import 'package:cryptography/cryptography.dart';

import 'log_service.dart';

class CryptoService {
  static final CryptoService shared = CryptoService._();
  CryptoService._();

  SimpleKeyPair? _keyPair;

  /// Initialize with an existing seed or generate a new keypair.
  ///
  /// A supplied seed must contain the 32 bytes consumed by Ed25519. Rejecting
  /// short seeds here prevents corrupt persisted data from rotating identity.
  Future<void> initialize({Uint8List? seed}) async {
    if (seed != null) _validateSeed(seed);
    _keyPair = await afk_shared.generateKeyPair(seed: seed?.toList());
  }

  /// Deterministically derives the wire-format public key for [seed].
  static Future<String> publicKeyBase64ForSeed(Uint8List seed) async {
    _validateSeed(seed);
    final keyPair = await afk_shared.generateKeyPair(seed: seed.toList());
    final publicKey = await afk_shared.extractPublicKeyBytes(keyPair);
    return afk_shared.toBase64(publicKey);
  }

  static void _validateSeed(Uint8List seed) {
    if (seed.length < 32) {
      throw ArgumentError.value(
        seed.length,
        'seed.length',
        'An Ed25519 seed must contain at least 32 bytes',
      );
    }
  }

  /// Get public key as base64 string.
  Future<String> getPublicKeyBase64() async {
    if (_keyPair == null) {
      await initialize();
    }
    final bytes = await afk_shared.extractPublicKeyBytes(_keyPair!);
    return afk_shared.toBase64(bytes);
  }

  /// Get private key as bytes (for storage).
  Future<Uint8List> getPrivateKeyBytes() async {
    if (_keyPair == null) {
      await initialize();
    }
    final bytes = await afk_shared.extractPrivateKeyBytes(_keyPair!);
    return Uint8List.fromList(bytes);
  }

  /// Sign a message payload and return [SignedPayload].
  Future<SignedPayload?> signPayload(Map<String, dynamic> message) async {
    if (_keyPair == null) {
      await initialize();
    }

    try {
      final result = await afk_shared.signPayload(
        keyPair: _keyPair!,
        message: message,
      );
      return SignedPayload(
        payload: result.payload,
        signature: result.signature,
      );
    } catch (e) {
      hlog('Failed to sign payload: $e', source: 'Crypto');
      return null;
    }
  }

  /// Verify a signed payload from a remote device.
  Future<bool> verifyPayload(
    String payload,
    String signatureBase64,
    String publicKeyBase64,
  ) async {
    return await afk_shared.verifySignature(
      payload: payload,
      signatureBase64: signatureBase64,
      publicKeyBase64: publicKeyBase64,
    );
  }
}

/// Represents a signed payload for transmission.
class SignedPayload {
  final String payload;
  final String signature;

  SignedPayload({required this.payload, required this.signature});
}
