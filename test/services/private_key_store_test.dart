/// Tests backend selection and the headless owner-only identity file.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:afk_host/services/private_key_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'file store writes atomically with owner-only permissions',
    () async {
      final temporaryDirectory = await Directory.systemTemp.createTemp(
        'afk-identity-store-',
      );
      addTearDown(() => temporaryDirectory.delete(recursive: true));
      final file = File('${temporaryDirectory.path}/nested/identity.key');
      final store = FilePrivateKeyStore(file);
      final firstKey = Uint8List.fromList(List<int>.generate(32, (i) => i));
      final secondKey = Uint8List.fromList(
        List<int>.generate(32, (i) => 255 - i),
      );

      expect(await store.read(), isNull);
      await store.write(firstKey);
      expect(await store.read(), orderedEquals(firstKey));
      await store.write(secondKey);
      expect(await store.read(), orderedEquals(secondKey));

      final fileMode = (await file.stat()).mode & 0x1ff;
      final directoryMode = (await file.parent.stat()).mode & 0x1ff;
      expect(fileMode, 0x180); // 0600
      expect(directoryMode, 0x1c0); // 0700

      await store.delete();
      expect(await store.read(), isNull);
    },
    skip: Platform.isWindows,
  );

  test('headless Linux defaults to a persistent home-volume path', () {
    final store = createDefaultPrivateKeyStore(
      environment: const {'AFK_HEADLESS': '1', 'HOME': '/home/afk'},
      isLinux: true,
    );

    expect(store, isA<FilePrivateKeyStore>());
    expect(
      (store as FilePrivateKeyStore).file.path,
      '/home/afk/.local/share/afk_host/identity.key',
    );
  });

  test('explicit Linux file path selects the file backend', () {
    final store = createDefaultPrivateKeyStore(
      environment: const {
        'AFK_IDENTITY_KEY_FILE': '/persistent/host-identity.key',
      },
      isLinux: true,
    );

    expect(store, isA<FilePrivateKeyStore>());
    expect(
      (store as FilePrivateKeyStore).file.path,
      '/persistent/host-identity.key',
    );
  });

  test('interactive desktop defaults to OS-backed storage', () {
    final store = createDefaultPrivateKeyStore(
      environment: const {},
      isLinux: true,
    );

    expect(store, isA<FlutterSecurePrivateKeyStore>());
  });

  test('file backend configuration is rejected off Linux', () {
    expect(
      () => createDefaultPrivateKeyStore(
        environment: const {'AFK_IDENTITY_KEY_FILE': '/tmp/identity.key'},
        isLinux: false,
      ),
      throwsUnsupportedError,
    );
  });

  test('configured file path must be absolute', () {
    expect(
      () => createDefaultPrivateKeyStore(
        environment: const {'AFK_IDENTITY_KEY_FILE': 'identity.key'},
        isLinux: true,
      ),
      throwsArgumentError,
    );
  });
}
