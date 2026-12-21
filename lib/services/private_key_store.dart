/// Persists the host's opaque Ed25519 private-key bytes.
///
/// Desktop hosts use OS-backed storage. The headless Linux container uses an
/// explicitly configured owner-only file because it has no unlocked Secret
/// Service; the common boundary deliberately makes no "secure" claim.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Minimal persistence boundary for the host identity's private bytes.
abstract interface class PrivateKeyStore {
  Future<Uint8List?> read();
  Future<void> write(Uint8List key);
  Future<void> delete();

  /// Keeps a key that is about to be replaced recoverable. One slot: a later
  /// backup overwrites an earlier one.
  Future<void> writeBackup(Uint8List key);
}

/// Uses Keychain on macOS, OS-protected storage on Windows, and libsecret on
/// Linux desktops.
class FlutterSecurePrivateKeyStore implements PrivateKeyStore {
  FlutterSecurePrivateKeyStore({FlutterSecureStorage? storage})
    : _storage =
          storage ??
          const FlutterSecureStorage(
            mOptions: MacOsOptions(
              accountName: kDebugMode
                  ? 'app.afkdev.macos.dev.identity'
                  : 'app.afkdev.macos.identity',
              accessibility: KeychainAccessibility.first_unlock_this_device,
              // The login Keychain remains OS-backed and works for both
              // ad-hoc development builds and Developer ID releases without
              // requiring a provisioning-only Keychain Sharing entitlement.
              usesDataProtectionKeychain: false,
            ),
          );

  static const _storageKey = 'host_ed25519_private_key_v1';
  static const _backupStorageKey = 'host_ed25519_private_key_v1_replaced';

  final FlutterSecureStorage _storage;

  @override
  Future<Uint8List?> read() async {
    final encoded = await _storage.read(key: _storageKey);
    if (encoded == null) return null;
    try {
      return Uint8List.fromList(base64Decode(encoded));
    } on FormatException {
      // Do not attach the encoded private value to an error that may be logged.
      throw const FormatException(
        'The private-key store contains invalid encoded data.',
      );
    }
  }

  @override
  Future<void> write(Uint8List key) async {
    await _storage.write(key: _storageKey, value: base64Encode(key));
  }

  @override
  Future<void> delete() async {
    await _storage.delete(key: _storageKey);
  }

  @override
  Future<void> writeBackup(Uint8List key) async {
    await _storage.write(key: _backupStorageKey, value: base64Encode(key));
  }
}

/// Stores raw identity bytes atomically in an owner-only file.
///
/// This backend is intended for headless Linux deployments whose home
/// directory is on a persistent volume. It is not a replacement for an OS
/// keychain: anyone able to read the owning account's files can read the key.
class FilePrivateKeyStore implements PrivateKeyStore {
  FilePrivateKeyStore(File file) : file = File(file.absolute.path);

  final File file;

  @override
  Future<Uint8List?> read() async {
    if (!await file.exists()) return null;
    await _setMode(file.path, '600');
    return Uint8List.fromList(await file.readAsBytes());
  }

  @override
  Future<void> write(Uint8List key) => _writeAtomically(file, key);

  @override
  Future<void> writeBackup(Uint8List key) =>
      _writeAtomically(File('${file.path}.replaced'), key);

  Future<void> _writeAtomically(File target, Uint8List key) async {
    final directory = target.parent;
    await directory.create(recursive: true);
    await _setMode(directory.path, '700');

    final temporary = File(
      '${target.path}.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      // Create and restrict an empty file before writing any key bytes so the
      // process umask cannot create a briefly world-readable secret.
      await temporary.create(exclusive: true);
      await _setMode(temporary.path, '600');
      await temporary.writeAsBytes(key, flush: true);
      await temporary.rename(target.path);
      await _setMode(target.path, '600');
    } finally {
      if (await temporary.exists()) {
        await temporary.delete();
      }
    }
  }

  @override
  Future<void> delete() async {
    if (await file.exists()) {
      await file.delete();
    }
  }

  Future<void> _setMode(String path, String mode) async {
    final result = await Process.run('/bin/chmod', [mode, path]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Could not set identity storage permissions to $mode: ${result.stderr}',
        path,
      );
    }
  }
}

/// Selects the production backend for the current host deployment.
///
/// `AFK_IDENTITY_KEY_FILE` opts a Linux deployment into the file backend.
/// `AFK_HEADLESS=1` also selects it, defaulting to a persisted path below the
/// current home directory. Interactive desktop hosts use OS-backed storage.
PrivateKeyStore createDefaultPrivateKeyStore({
  Map<String, String>? environment,
  bool? isLinux,
}) {
  final env = environment ?? Platform.environment;
  final runningOnLinux = isLinux ?? Platform.isLinux;
  final configuredPath = env['AFK_IDENTITY_KEY_FILE']?.trim();
  final isHeadless = _isEnabled(env['AFK_HEADLESS']);

  if ((configuredPath != null && configuredPath.isNotEmpty) || isHeadless) {
    if (!runningOnLinux) {
      throw UnsupportedError(
        'The identity file backend is supported only on Linux hosts.',
      );
    }

    final path = configuredPath != null && configuredPath.isNotEmpty
        ? configuredPath
        : _defaultHeadlessPath(env);
    if (!path.startsWith('/')) {
      throw ArgumentError.value(
        path,
        'AFK_IDENTITY_KEY_FILE',
        'The identity file path must be absolute',
      );
    }
    return FilePrivateKeyStore(File(path));
  }

  return FlutterSecurePrivateKeyStore();
}

String _defaultHeadlessPath(Map<String, String> environment) {
  final home = environment['HOME']?.trim();
  if (home == null || home.isEmpty) {
    throw StateError(
      'HOME or AFK_IDENTITY_KEY_FILE is required for headless identity storage.',
    );
  }
  return '$home/.local/share/afk_host/identity.key';
}

bool _isEnabled(String? value) {
  final normalized = value?.trim().toLowerCase();
  return normalized == '1' || normalized == 'true';
}
