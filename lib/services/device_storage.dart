/// Manages host identity metadata, private-key migration, preferences, and
/// paired mobile clients.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../models/paired_client.dart';
import 'crypto_service.dart';
import 'log_service.dart';
import 'private_key_store.dart';

export '../models/paired_client.dart';

/// Why the host identity could not be loaded. Decides which recovery the user
/// is offered: only problems that retrying cannot fix offer a reset.
enum IdentityProblem {
  /// Identity storage could not be read or written; retrying may succeed.
  unavailable,

  /// Identity metadata exists, but no private key does.
  missing,

  /// A private key exists, but it belongs to a different identity.
  mismatch,

  /// Stored identity data cannot be decoded.
  corrupt,
}

/// A fatal failure to load, validate, migrate, or persist the host identity.
class IdentityKeyException implements Exception {
  const IdentityKeyException(
    this.message, {
    this.cause,
    this.problem = IdentityProblem.unavailable,
  });

  final String message;
  final Object? cause;
  final IdentityProblem problem;

  @override
  String toString() => cause == null ? message : '$message ($cause)';
}

class DeviceStorage {
  static final DeviceStorage shared = DeviceStorage._();
  DeviceStorage._() : _environment = Platform.environment;

  /// Creates an isolated instance for storage and migration tests.
  DeviceStorage.forTesting({Map<String, String> environment = const {}})
    : _environment = environment;

  final Map<String, String> _environment;

  SharedPreferences? _prefs;
  PrivateKeyStore? _privateKeyStore;
  String? _deviceId;
  Uint8List? _privateKey;
  final _preventAutoLockEnabled = ValueNotifier<bool>(false);
  final _audioStreamingEnabled = ValueNotifier<bool>(false);
  bool _savedAudioStreamingEnabled = false;
  Future<void>? _audioPreferenceSave;

  /// Effective system-audio preference, including headless environment policy.
  ValueListenable<bool> get audioStreamingEnabled => _audioStreamingEnabled;

  /// Whether connected clients may prevent automatic locking. Defaults to off.
  ValueListenable<bool> get preventAutoLockEnabled => _preventAutoLockEnabled;

  // Public preferences. `_legacyPrivateKeyKey` is migration-only and is
  // removed after the private-key store has been verified byte-for-byte.
  static const _deviceIdKey = 'device_id';
  static const _legacyPrivateKeyKey = 'private_key';
  static const _publicKeyKey = 'public_key';
  static const _serverUrlKey = 'server_url';
  static const _pairedClientsKey = 'paired_clients';
  static const _streamQualityKey =
      'stream_quality'; // 1.0 = sharp, 2.0 = responsive
  static const _audioStreamingKey =
      'audio_streaming'; // stream system audio (macOS 13+/Linux)
  static const _preventAutoLockKey = 'prevent_auto_lock';
  static const _apnsTokensKey = 'apns_tokens'; // deviceId -> APNs token
  static const _terminalCloseNoticeSuppressedKey =
      'terminal_close_notice_suppressed'; // user ticked "Don't show this again"
  static const _lastConnectedClientKey = 'last_connected_client';
  static const _lastConnectedAtKey = 'last_connected_at'; // ISO-8601 timestamp

  // Default server URL
  static const _defaultServerUrl = 'https://connect.afkdev.app';

  /// Loads the host identity and migrates a legacy private-key preference.
  ///
  /// Any private-key store or migration failure is fatal. Returning no key is
  /// reserved for a genuinely fresh installation, so callers never silently
  /// replace an existing pairing trust anchor.
  Future<void> initialize({
    PrivateKeyStore? privateKeyStore,
    SharedPreferences? preferences,
  }) async {
    try {
      _prefs = preferences ?? await SharedPreferences.getInstance();
      _privateKeyStore =
          privateKeyStore ?? _privateKeyStore ?? createDefaultPrivateKeyStore();
      _deviceId = null;
      _privateKey = null;
      _privateKey = await _loadAndMigratePrivateKey();
      _preventAutoLockEnabled.value =
          _requirePreferences().getBool(_preventAutoLockKey) ?? false;
      _savedAudioStreamingEnabled =
          _requirePreferences().getBool(_audioStreamingKey) ?? false;
      _audioStreamingEnabled.value = getAudioStreamingEnabled();
    } on IdentityKeyException catch (error) {
      hlog('Host identity initialization failed: $error', source: 'Storage');
      rethrow;
    } catch (error, stackTrace) {
      final wrapped = IdentityKeyException(
        'Could not initialize host identity storage.',
        cause: error,
      );
      hlog('Host identity initialization failed: $wrapped', source: 'Storage');
      Error.throwWithStackTrace(wrapped, stackTrace);
    }
  }

  /// Get or create a unique device ID
  String getOrCreateDeviceId() {
    if (_deviceId != null) return _deviceId!;

    _deviceId = _prefs?.getString(_deviceIdKey);
    if (_deviceId == null) {
      // Generate a proper UUID
      _deviceId = const Uuid().v4();
      _prefs?.setString(_deviceIdKey, _deviceId!);
      hlog('Generated new device ID: $_deviceId', source: 'Storage');
    }
    return _deviceId!;
  }

  /// Returns the validated private key loaded during [initialize].
  Uint8List? getPrivateKey() {
    final key = _privateKey;
    return key == null ? null : Uint8List.fromList(key);
  }

  /// Persists a newly generated keypair without putting private bytes in
  /// preferences.
  Future<void> storeKeyPair(
    Uint8List privateKey,
    String publicKeyBase64,
  ) async {
    _validatePrivateKey(privateKey, source: 'generated private key');
    await _verifyKeyMatchesPublicKey(
      privateKey,
      publicKeyBase64,
      source: 'generated keypair',
    );
    final persisted = await _writePrivateKeyAndVerify(privateKey);

    final storedPublicKey = await _requirePreferences().setString(
      _publicKeyKey,
      publicKeyBase64,
    );
    if (!storedPublicKey) {
      throw IdentityKeyException(
        'The private key was persisted, but its public-key preference could not be written.',
      );
    }

    _privateKey = persisted;
    hlog('Stored new host identity keypair', source: 'Storage');
  }

  Future<Uint8List?> _loadAndMigratePrivateKey() async {
    final storedKey = await _readPrivateKeyStore();
    if (storedKey != null) {
      try {
        _validatePrivateKey(storedKey, source: 'private-key store');
        await _verifyAgainstStoredPublicKey(storedKey);
      } on IdentityKeyException {
        final recovered = await _recoverFromLegacyPreference(storedKey);
        if (recovered == null) rethrow;
        return recovered;
      }
      await _removeLegacyPrivatePreference();
      hlog('Loaded host identity from private-key store', source: 'Storage');
      return Uint8List.fromList(storedKey);
    }

    final preferences = _requirePreferences();
    String? legacyEncoded;
    try {
      legacyEncoded = preferences.getString(_legacyPrivateKeyKey);
    } catch (error) {
      throw IdentityKeyException(
        'The legacy private-key preference has an invalid value type.',
        cause: error,
        problem: IdentityProblem.corrupt,
      );
    }
    if (legacyEncoded == null) {
      final hasExistingIdentity =
          preferences.containsKey(_publicKeyKey) ||
          preferences.containsKey(_pairedClientsKey);
      if (hasExistingIdentity) {
        throw const IdentityKeyException(
          'No host private key was found for existing identity metadata; refusing to generate a replacement.',
          problem: IdentityProblem.missing,
        );
      }
      return null;
    }

    final legacyKey = _decodeLegacyPrivateKey(legacyEncoded);
    _validatePrivateKey(legacyKey, source: 'legacy private-key preference');
    await _verifyAgainstStoredPublicKey(legacyKey);

    final persisted = await _writePrivateKeyAndVerify(legacyKey);
    await _removeLegacyPrivatePreference();
    hlog('Migrated host identity out of preferences', source: 'Storage');
    return persisted;
  }

  /// A store entry that cannot be this host's identity, typically left by a
  /// different build, must not hide a legacy preference that still holds the
  /// trusted key. Recovery requires that key to match the stored public key,
  /// so it can never adopt an unverified identity. Returns null when no such
  /// key exists, leaving the original failure to surface.
  Future<Uint8List?> _recoverFromLegacyPreference(Uint8List rejectedKey) async {
    final preferences = _requirePreferences();
    if (!preferences.containsKey(_publicKeyKey)) return null;

    final Uint8List legacyKey;
    try {
      final encoded = preferences.getString(_legacyPrivateKeyKey);
      if (encoded == null) return null;
      legacyKey = _decodeLegacyPrivateKey(encoded);
      _validatePrivateKey(legacyKey, source: 'legacy private-key preference');
      await _verifyAgainstStoredPublicKey(legacyKey);
    } catch (_) {
      return null;
    }

    await _backupReplacedPrivateKey(rejectedKey);
    final persisted = await _writePrivateKeyAndVerify(legacyKey);
    await _removeLegacyPrivatePreference();
    hlog(
      'Recovered host identity from preferences; backed up and replaced an unmatched private-key store entry',
      source: 'Storage',
    );
    return persisted;
  }

  /// Replaces an unrecoverable identity after the user agrees to re-pair.
  ///
  /// Keeps the current private key recoverable as the store's backup, then
  /// clears everything tied to the old identity so the next [initialize]
  /// behaves like a fresh install. Paired phones must pair again.
  Future<void> resetIdentity() async {
    final preferences = _requirePreferences();
    final store = _requirePrivateKeyStore();

    Uint8List? current;
    try {
      current = await store.read();
    } catch (_) {
      // An unreadable entry has nothing recoverable to back up.
    }
    current ??= _readableLegacyKey(preferences);
    if (current != null) await _backupReplacedPrivateKey(current);

    try {
      await store.delete();
    } catch (error) {
      throw IdentityKeyException(
        'Could not remove the old host private key.',
        cause: error,
      );
    }
    for (final key in const [
      _legacyPrivateKeyKey,
      _publicKeyKey,
      _pairedClientsKey,
      _apnsTokensKey,
      _lastConnectedClientKey,
      _lastConnectedAtKey,
    ]) {
      if (!await preferences.remove(key) && preferences.containsKey(key)) {
        throw IdentityKeyException(
          'Could not clear the old host identity data ($key).',
        );
      }
    }
    _privateKey = null;
    hlog(
      'Reset host identity at the user\'s request; paired phones must pair again',
      source: 'Storage',
    );
  }

  Uint8List? _readableLegacyKey(SharedPreferences preferences) {
    try {
      final encoded = preferences.getString(_legacyPrivateKeyKey);
      return encoded == null ? null : base64Decode(encoded);
    } catch (_) {
      return null;
    }
  }

  Future<void> _backupReplacedPrivateKey(Uint8List key) async {
    try {
      await _requirePrivateKeyStore().writeBackup(Uint8List.fromList(key));
    } catch (error) {
      throw IdentityKeyException(
        'Could not back up the old host private key before replacing it.',
        cause: error,
      );
    }
  }

  Future<Uint8List?> _readPrivateKeyStore() async {
    try {
      return await _requirePrivateKeyStore().read();
    } catch (error) {
      throw IdentityKeyException(
        'Could not read the host private-key store.',
        cause: error,
      );
    }
  }

  Uint8List _decodeLegacyPrivateKey(String encoded) {
    try {
      return Uint8List.fromList(base64Decode(encoded));
    } on FormatException {
      // Never attach the encoded private value to an error that is logged.
      throw const IdentityKeyException(
        'The legacy private-key preference is not valid base64.',
        problem: IdentityProblem.corrupt,
      );
    }
  }

  void _validatePrivateKey(Uint8List key, {required String source}) {
    if (key.length < 32) {
      throw IdentityKeyException(
        'The $source is corrupt: expected at least 32 bytes, found ${key.length}.',
        problem: IdentityProblem.corrupt,
      );
    }
  }

  Future<void> _verifyAgainstStoredPublicKey(Uint8List privateKey) async {
    String? encodedPublicKey;
    try {
      encodedPublicKey = _requirePreferences().getString(_publicKeyKey);
    } catch (error) {
      throw IdentityKeyException(
        'The stored public-key preference has an invalid value type.',
        cause: error,
        problem: IdentityProblem.corrupt,
      );
    }
    if (encodedPublicKey == null) return;

    await _verifyKeyMatchesPublicKey(
      privateKey,
      encodedPublicKey,
      source: 'persisted host identity',
    );
  }

  Future<void> _verifyKeyMatchesPublicKey(
    Uint8List privateKey,
    String encodedPublicKey, {
    required String source,
  }) async {
    late Uint8List expectedPublicKey;
    try {
      expectedPublicKey = Uint8List.fromList(base64Decode(encodedPublicKey));
    } catch (error) {
      throw IdentityKeyException(
        'The $source public key is not valid base64.',
        cause: error,
        problem: IdentityProblem.corrupt,
      );
    }
    if (expectedPublicKey.length != 32) {
      throw IdentityKeyException(
        'The $source public key is corrupt: expected 32 bytes, found ${expectedPublicKey.length}.',
        problem: IdentityProblem.corrupt,
      );
    }

    final derivedEncoded = await CryptoService.publicKeyBase64ForSeed(
      privateKey,
    );
    final derivedPublicKey = Uint8List.fromList(base64Decode(derivedEncoded));
    if (!_bytesEqual(expectedPublicKey, derivedPublicKey)) {
      throw IdentityKeyException(
        'The $source private key does not match its stored public key.',
        problem: IdentityProblem.mismatch,
      );
    }
  }

  Future<Uint8List> _writePrivateKeyAndVerify(Uint8List privateKey) async {
    final store = _requirePrivateKeyStore();
    try {
      await store.write(Uint8List.fromList(privateKey));
    } catch (error) {
      throw IdentityKeyException(
        'Could not write the host private-key store.',
        cause: error,
      );
    }

    Uint8List? readBack;
    try {
      readBack = await store.read();
    } catch (error) {
      throw IdentityKeyException(
        'Could not verify the host private-key store after writing it.',
        cause: error,
      );
    }

    if (readBack == null || !_bytesEqual(privateKey, readBack)) {
      await _discardUnverifiedPrivateKey();
      throw IdentityKeyException(
        'The host private-key store failed byte-for-byte read-back verification.',
      );
    }
    _validatePrivateKey(readBack, source: 'private-key store read-back');
    return Uint8List.fromList(readBack);
  }

  Future<void> _discardUnverifiedPrivateKey() async {
    try {
      await _requirePrivateKeyStore().delete();
    } catch (error) {
      hlog(
        'Could not remove an unverified private-key store value: $error',
        source: 'Storage',
      );
    }
  }

  Future<void> _removeLegacyPrivatePreference() async {
    final preferences = _requirePreferences();
    if (!preferences.containsKey(_legacyPrivateKeyKey)) return;

    try {
      final removed = await preferences.remove(_legacyPrivateKeyKey);
      if (!removed && preferences.containsKey(_legacyPrivateKeyKey)) {
        hlog(
          'Private key is safe in the new store, but the legacy preference could not be removed; cleanup will retry next launch.',
          source: 'Storage',
        );
      }
    } catch (error) {
      hlog(
        'Private key is safe in the new store, but legacy cleanup failed: $error',
        source: 'Storage',
      );
    }
  }

  SharedPreferences _requirePreferences() {
    final preferences = _prefs;
    if (preferences == null) {
      throw StateError('DeviceStorage has not been initialized.');
    }
    return preferences;
  }

  PrivateKeyStore _requirePrivateKeyStore() {
    final store = _privateKeyStore;
    if (store == null) {
      throw StateError('DeviceStorage has not been initialized.');
    }
    return store;
  }

  bool _bytesEqual(Uint8List first, Uint8List second) {
    if (first.length != second.length) return false;
    var difference = 0;
    for (var index = 0; index < first.length; index++) {
      difference |= first[index] ^ second[index];
    }
    return difference == 0;
  }

  /// Get server URL.
  /// The AFK_SERVER_URL env var takes precedence over the stored preference so
  /// headless deployments (e.g. the standalone container) are configured
  /// entirely through environment variables.
  String getServerUrl() {
    final envUrl = Platform.environment['AFK_SERVER_URL']?.trim();
    if (envUrl != null && envUrl.isNotEmpty) return envUrl;
    return _prefs?.getString(_serverUrlKey) ?? _defaultServerUrl;
  }

  /// Set server URL
  Future<void> setServerUrl(String url) async {
    await _prefs?.setString(_serverUrlKey, url);
  }

  /// Check if there are any paired clients
  bool get hasPairedClients {
    final clients = _prefs?.getStringList(_pairedClientsKey);
    return clients != null && clients.isNotEmpty;
  }

  /// Get list of paired clients
  List<PairedClient> getPairedClients() {
    final clientsJson = _prefs?.getStringList(_pairedClientsKey) ?? [];
    return clientsJson
        .map((json) => PairedClient.fromJson(jsonDecode(json)))
        .toList();
  }

  /// Add a paired client
  Future<void> addPairedClient(PairedClient client) async {
    final clients = getPairedClients();
    clients.removeWhere(
      (c) => c.deviceId == client.deviceId || c.publicKey == client.publicKey,
    );
    clients.add(client);

    final clientsJson = clients.map((c) => jsonEncode(c.toJson())).toList();
    await _prefs?.setStringList(_pairedClientsKey, clientsJson);
  }

  /// Get paired client by public key
  PairedClient? getPairedClient({String? byPublicKey, String? byDeviceId}) {
    final clients = getPairedClients();
    if (byPublicKey != null) {
      return clients.where((c) => c.publicKey == byPublicKey).firstOrNull;
    }
    if (byDeviceId != null) {
      return clients.where((c) => c.deviceId == byDeviceId).firstOrNull;
    }
    return null;
  }

  /// Remove all paired clients
  Future<void> clearPairedClients() async {
    await _prefs?.remove(_pairedClientsKey);
  }

  /// Get stream quality scale factor (1.0 = sharp/full res, 2.0 = responsive/half res)
  double getStreamQuality() {
    return _prefs?.getDouble(_streamQualityKey) ?? 1.0; // Default to sharp
  }

  /// Set stream quality scale factor
  Future<void> setStreamQuality(double scaleFactor) async {
    await _prefs?.setDouble(_streamQualityKey, scaleFactor);
    hlog('Stream quality set to: $scaleFactor', source: 'Storage');
  }

  /// Check if using responsive (lower resolution) streaming
  bool get isResponsiveStreaming => getStreamQuality() >= 2.0;

  /// Whether system audio is streamed to clients (macOS 13+, or Linux with
  /// a PulseAudio/PipeWire monitor source).
  /// The AFK_AUDIO_STREAMING env var ('1'/'true' or '0'/'false') takes
  /// precedence over the stored preference so headless deployments are
  /// configured entirely through environment variables.
  /// Defaults to off: screen audio can leak private context (music, calls).
  bool getAudioStreamingEnabled() {
    // SharedPreferences updates its cache before a platform write succeeds.
    // Live capture and UI must use only our last confirmed preference.
    return _audioStreamingEnvironmentOverride ?? _savedAudioStreamingEnabled;
  }

  bool? get _audioStreamingEnvironmentOverride {
    final env = _environment['AFK_AUDIO_STREAMING']?.trim().toLowerCase();
    if (env == '1' || env == 'true') return true;
    if (env == '0' || env == 'false') return false;
    return null;
  }

  /// Managed hosts must not show a switch that contradicts environment policy.
  bool get isAudioStreamingManaged =>
      _audioStreamingEnvironmentOverride != null;

  /// Persists audio demand and notifies active capture only after a successful save.
  Future<void> setAudioStreamingEnabled(bool enabled) {
    // Serialize saves so a successful completion cannot publish another
    // in-flight write's speculative cached value.
    final pending = _audioPreferenceSave;
    final save = pending == null
        ? _saveAudioStreamingPreference(enabled)
        : pending.then((_) => _saveAudioStreamingPreference(enabled));
    late final Future<void> tail;
    void clearPending() {
      if (identical(_audioPreferenceSave, tail)) _audioPreferenceSave = null;
    }

    tail = save.then<void>(
      (_) => clearPending(),
      onError: (Object _, StackTrace _) => clearPending(),
    );
    _audioPreferenceSave = tail;
    return save;
  }

  Future<void> _saveAudioStreamingPreference(bool enabled) async {
    if (!await _requirePreferences().setBool(_audioStreamingKey, enabled)) {
      throw StateError('Could not save the system audio preference.');
    }
    _savedAudioStreamingEnabled = enabled;
    _audioStreamingEnabled.value = getAudioStreamingEnabled();
    hlog(
      'Audio streaming set to: ${_audioStreamingEnabled.value}',
      source: 'Storage',
    );
  }

  /// Persists the opt-in before notifying connected-session listeners.
  /// Failed writes leave the observable preference unchanged.
  Future<void> setPreventAutoLockEnabled(bool enabled) async {
    final saved = await _requirePreferences().setBool(
      _preventAutoLockKey,
      enabled,
    );
    if (!saved) {
      throw StateError('Could not save the automatic locking preference.');
    }
    _preventAutoLockEnabled.value = enabled;
  }

  /// Whether the user has asked not to be told again that closing the window
  /// keeps terminal sessions running. Defaults to showing the notice once.
  bool get isTerminalCloseNoticeSuppressed =>
      _prefs?.getBool(_terminalCloseNoticeSuppressedKey) ?? false;

  Future<void> setTerminalCloseNoticeSuppressed(bool suppressed) async {
    await _prefs?.setBool(_terminalCloseNoticeSuppressedKey, suppressed);
  }

  // ── APNs Token Management ──

  /// Store APNs token for a paired client device.
  Future<void> storeApnsToken(String deviceId, String token) async {
    final tokens = _getApnsTokens();
    tokens[deviceId] = token;
    await _prefs?.setString(_apnsTokensKey, jsonEncode(tokens));
    hlog('Stored APNs token for device: $deviceId', source: 'Storage');
  }

  /// Get APNs token for a specific device.
  String? getApnsToken(String deviceId) {
    return _getApnsTokens()[deviceId];
  }

  /// Record which client connected most recently.
  Future<void> setLastConnectedClient(String deviceId) async {
    await _prefs?.setString(_lastConnectedClientKey, deviceId);
  }

  /// Get the last connected client's device ID.
  String? get lastConnectedClientId {
    return _prefs?.getString(_lastConnectedClientKey);
  }

  /// Record when a client was last connected.
  Future<void> setLastConnectedAt(DateTime at) async {
    await _prefs?.setString(_lastConnectedAtKey, at.toUtc().toIso8601String());
  }

  /// Timestamp of the last successful client connect.
  DateTime? get lastConnectedAt {
    final raw = _prefs?.getString(_lastConnectedAtKey);
    if (raw == null) return null;
    try {
      return DateTime.parse(raw).toUtc();
    } catch (_) {
      return null;
    }
  }

  /// Get APNs token for the last connected client.
  String? get lastConnectedApnsToken {
    final deviceId = lastConnectedClientId;
    if (deviceId == null) return null;
    return getApnsToken(deviceId);
  }

  Map<String, String> _getApnsTokens() {
    final raw = _prefs?.getString(_apnsTokensKey);
    if (raw == null) return {};
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return decoded.map((k, v) => MapEntry(k, v as String));
    } catch (_) {
      return {};
    }
  }
}
