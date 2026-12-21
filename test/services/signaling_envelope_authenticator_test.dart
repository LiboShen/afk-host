/// Verifies that signaling envelopes are accepted only for paired identities.
library;

import 'dart:convert';

import 'package:afk_host/models/paired_client.dart';
import 'package:afk_host/services/crypto_service.dart';
import 'package:afk_host/services/signaling_envelope_authenticator.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const localDeviceId = 'host-device';
  const pairedDeviceId = 'paired-client';

  late String pairedPublicKey;
  late PairedClient pairedClient;

  setUpAll(() async {
    await CryptoService.shared.initialize();
    pairedPublicKey = await CryptoService.shared.getPublicKeyBase64();
    pairedClient = PairedClient(
      deviceId: pairedDeviceId,
      publicKey: pairedPublicKey,
    );
  });

  Future<Map<String, dynamic>> signedEnvelope({
    String from = pairedDeviceId,
    String to = localDeviceId,
    String? publicKey,
  }) async {
    final message = <String, dynamic>{
      'type': 'connect',
      'from': from,
      'to': to,
      'userId': 'legacy-user-id',
      'data': <String, dynamic>{},
    };
    final signed = await CryptoService.shared.signPayload(message);
    return {
      'payload': signed!.payload,
      'sig': signed.signature,
      'publicKey': publicKey ?? pairedPublicKey,
    };
  }

  PairedClient? findPairedClient(String deviceId) {
    return deviceId == pairedDeviceId ? pairedClient : null;
  }

  test('accepts a valid envelope from the paired sender', () async {
    final envelope = await signedEnvelope();

    final payload = await authenticateSignalingEnvelope(
      envelope: envelope,
      localDeviceId: localDeviceId,
      findPairedClient: findPairedClient,
      verifySignature: CryptoService.shared.verifyPayload,
    );

    expect(payload, isNotNull);
    expect(payload!['from'], pairedDeviceId);
  });

  test('rejects an envelope claiming an unpaired sender', () async {
    final envelope = await signedEnvelope(from: 'unpaired-client');

    final payload = await authenticateSignalingEnvelope(
      envelope: envelope,
      localDeviceId: localDeviceId,
      findPairedClient: findPairedClient,
      verifySignature: CryptoService.shared.verifyPayload,
    );

    expect(payload, isNull);
  });

  test('rejects a public key that does not match the paired sender', () async {
    final envelope = await signedEnvelope(
      publicKey: base64Encode(List.filled(32, 1)),
    );

    final payload = await authenticateSignalingEnvelope(
      envelope: envelope,
      localDeviceId: localDeviceId,
      findPairedClient: findPairedClient,
      verifySignature: CryptoService.shared.verifyPayload,
    );

    expect(payload, isNull);
  });

  test('rejects an invalid signature', () async {
    final envelope = await signedEnvelope();
    envelope['sig'] = base64Encode(List.filled(64, 0));

    final payload = await authenticateSignalingEnvelope(
      envelope: envelope,
      localDeviceId: localDeviceId,
      findPairedClient: findPairedClient,
      verifySignature: CryptoService.shared.verifyPayload,
    );

    expect(payload, isNull);
  });

  test('rejects an envelope addressed to another host', () async {
    final envelope = await signedEnvelope(to: 'different-host');

    final payload = await authenticateSignalingEnvelope(
      envelope: envelope,
      localDeviceId: localDeviceId,
      findPairedClient: findPairedClient,
      verifySignature: CryptoService.shared.verifyPayload,
    );

    expect(payload, isNull);
  });
}
