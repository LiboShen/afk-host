/// Pairing service for device pairing with mobile clients.
/// Handles the HTTP-based pairing protocol with the central server.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:afk_shared/afk_shared.dart';
import 'package:http/http.dart' as http;

import 'crypto_service.dart';
import 'device_storage.dart';
import 'log_service.dart';

/// Host-facing compatibility name for the shared pairing result DTO.
class PairingResult extends PairingHostResult {
  const PairingResult({
    required super.iosDeviceId,
    required super.userPublicKey,
    super.deviceName,
  });

  factory PairingResult.fromJson(Map<String, dynamic> json) {
    final result = PairingHostResult.fromJson(json);
    return PairingResult(
      iosDeviceId: result.iosDeviceId,
      userPublicKey: result.userPublicKey,
      deviceName: result.deviceName,
    );
  }
}

/// Pairing state
enum PairingState {
  idle,
  generating,
  waitingForClient,
  success,
  error,
  timeout,
}

class PairingService {
  PairingState _state = PairingState.idle;
  String? _currentCode;
  String? _errorMessage;
  PairingResult? _result;

  // For cancelling the long-poll
  http.Client? _httpClient;
  bool _cancelled = false;

  PairingState get state => _state;
  String? get currentCode => _currentCode;
  String? get errorMessage => _errorMessage;
  PairingResult? get result => _result;

  /// Generate a random 6-character pairing code (A-Z only)
  String _generateCode() {
    const chars =
        'ABCDEFGHJKLMNPQRSTUVWXYZ'; // Excludes I and O to avoid confusion
    final random = Random.secure();
    return List.generate(6, (_) => chars[random.nextInt(chars.length)]).join();
  }

  /// Format code for display (ABC-DEF)
  String formatCodeForDisplay(String code) {
    if (code.length != 6) return code;
    return '${code.substring(0, 3)}-${code.substring(3)}';
  }

  /// Start the pairing process
  /// Returns a stream of state updates
  Stream<PairingState> startPairing() async* {
    _cancelled = false;
    _state = PairingState.generating;
    _errorMessage = null;
    _result = null;
    yield _state;

    // Generate code
    _currentCode = _generateCode();
    // NOTE: Keep the "Generated code:" format stable - tooling that watches
    // container logs (docker logs) parses it.
    hlog('Generated code: $_currentCode', source: 'Pairing');
    _printPairingBanner(_currentCode!);

    _state = PairingState.waitingForClient;
    yield _state;

    // Start long-poll to server
    try {
      final result = await _waitForPairing();

      if (_cancelled) {
        _state = PairingState.idle;
        yield _state;
        return;
      }

      if (result != null) {
        _result = result;
        _state = PairingState.success;

        // Store the paired client
        await DeviceStorage.shared.addPairedClient(
          PairedClient(
            deviceId: result.iosDeviceId,
            publicKey: result.userPublicKey,
            deviceName: result.deviceName,
          ),
        );

        // NOTE: Keep the "Pairing successful" format stable - tooling that
        // watches container logs parses it.
        hlog(
          'Pairing successful with ${result.deviceName ?? result.iosDeviceId}',
          source: 'Pairing',
        );
        yield _state;
      } else {
        _state = PairingState.timeout;
        _errorMessage = 'No device paired within timeout';
        // NOTE: Keep the "Pairing timed out" format stable - tooling that
        // watches container logs parses it.
        hlog(
          'Pairing timed out for code: ${formatCodeForDisplay(_currentCode!)}',
          source: 'Pairing',
        );
        yield _state;
      }
    } catch (e) {
      if (_cancelled) {
        _state = PairingState.idle;
        yield _state;
        return;
      }

      _state = PairingState.error;
      _errorMessage = e.toString();
      hlog('Pairing error: $e', source: 'Pairing');
      yield _state;
    }
  }

  /// Prints the pairing code as a prominent stdout banner so headless users
  /// (reading `docker logs`) can't miss it among the boot output.
  void _printPairingBanner(String code) {
    final display = formatCodeForDisplay(code);
    stdout.writeln('');
    stdout.writeln('==========================================');
    stdout.writeln('  PAIRING CODE:  $display');
    stdout.writeln('  Enter this code in the AFK mobile app');
    stdout.writeln('==========================================');
    stdout.writeln('');
  }

  /// Cancel the current pairing process
  void cancelPairing() {
    hlog('Cancelling pairing', source: 'Pairing');
    _cancelled = true;
    _httpClient?.close();
    _httpClient = null;
    _state = PairingState.idle;
    _currentCode = null;
  }

  /// Long-poll the server waiting for iOS to pair
  Future<PairingResult?> _waitForPairing() async {
    final code = _currentCode;
    if (code == null) return null;

    final serverUrl = DeviceStorage.shared.getServerUrl();
    final deviceId = DeviceStorage.shared.getOrCreateDeviceId();
    final publicKey = await CryptoService.shared.getPublicKeyBase64();
    final hostname =
        Platform.environment['AFK_HOST_NAME'] ?? Platform.localHostname;

    final url = PairingInvitation(
      code: code,
      publicKey: publicKey,
      deviceId: deviceId,
      hostname: hostname,
    ).buildUri(serverUrl);

    _httpClient = http.Client();

    try {
      // Long-poll with 6 minute timeout (server has 5 min timeout)
      final response = await _httpClient!
          .get(url)
          .timeout(
            const Duration(minutes: 6),
            onTimeout: () {
              throw TimeoutException('Pairing timeout');
            },
          );

      if (_cancelled) return null;

      if (response.statusCode == 200) {
        final json = jsonDecode(response.body) as Map<String, dynamic>;
        return PairingResult.fromJson(json);
      } else if (response.statusCode == 408) {
        // Timeout from server
        return null;
      } else {
        final json = jsonDecode(response.body) as Map<String, dynamic>;
        final error = PairingErrorResponse.fromJson(json);
        throw Exception(error.message);
      }
    } on TimeoutException {
      return null;
    } finally {
      _httpClient?.close();
      _httpClient = null;
    }
  }

  /// Reset the service state
  void reset() {
    cancelPairing();
    _state = PairingState.idle;
    _currentCode = null;
    _errorMessage = null;
    _result = null;
  }
}
