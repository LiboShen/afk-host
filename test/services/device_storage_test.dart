/// Tests host identity migration, persistence failures, and host preferences.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:afk_host/services/crypto_service.dart';
import 'package:afk_host/services/device_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_private_key_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('host identity persistence', () {
    test('fresh install generates once and reloads the same key', () async {
      final preferences = await _preferences({});
      final keyStore = FakePrivateKeyStore();
      final firstStorage = DeviceStorage.forTesting();

      await firstStorage.initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );
      expect(firstStorage.getPrivateKey(), isNull);

      await CryptoService.shared.initialize();
      final generatedPrivateKey = await CryptoService.shared
          .getPrivateKeyBytes();
      final generatedPublicKey = await CryptoService.shared
          .getPublicKeyBase64();
      await firstStorage.storeKeyPair(generatedPrivateKey, generatedPublicKey);

      final restartedStorage = DeviceStorage.forTesting();
      await restartedStorage.initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );

      expect(
        restartedStorage.getPrivateKey(),
        orderedEquals(generatedPrivateKey),
      );
      expect(keyStore.value, orderedEquals(generatedPrivateKey));
      expect(keyStore.writeCount, 1);
      expect(preferences.containsKey('private_key'), isFalse);
    });

    test(
      'legacy seed migrates byte-for-byte with unchanged public key',
      () async {
        final legacySeed = _seed(7, length: 64);
        final legacyPublicKey = await CryptoService.publicKeyBase64ForSeed(
          legacySeed,
        );
        final preferences = await _preferences({
          'private_key': base64Encode(legacySeed),
          'public_key': legacyPublicKey,
          'paired_clients': <String>[
            jsonEncode(
              PairedClient(
                deviceId: 'existing-phone',
                publicKey: 'existing-phone-key',
              ).toJson(),
            ),
          ],
        });
        final keyStore = FakePrivateKeyStore();
        final storage = DeviceStorage.forTesting();

        await storage.initialize(
          preferences: preferences,
          privateKeyStore: keyStore,
        );

        final loadedSeed = storage.getPrivateKey()!;
        expect(loadedSeed, orderedEquals(legacySeed));
        expect(keyStore.value, orderedEquals(legacySeed));
        expect(
          await CryptoService.publicKeyBase64ForSeed(loadedSeed),
          legacyPublicKey,
        );
        expect(preferences.containsKey('private_key'), isFalse);
        expect(
          storage.getPairedClient(byDeviceId: 'existing-phone'),
          isNotNull,
        );
      },
    );

    test('migration is idempotent after restart', () async {
      final legacySeed = _seed(17);
      final preferences = await _preferences({
        'private_key': base64Encode(legacySeed),
        'public_key': await CryptoService.publicKeyBase64ForSeed(legacySeed),
      });
      final keyStore = FakePrivateKeyStore();

      await DeviceStorage.forTesting().initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );
      await DeviceStorage.forTesting().initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );

      expect(keyStore.writeCount, 1);
      expect(keyStore.value, orderedEquals(legacySeed));
      expect(preferences.containsKey('private_key'), isFalse);
    });

    test('partial migration resumes from the verified new store', () async {
      final legacySeed = _seed(22);
      final preferences = await _preferences({
        'private_key': base64Encode(legacySeed),
        'public_key': await CryptoService.publicKeyBase64ForSeed(legacySeed),
      });
      final keyStore = FakePrivateKeyStore(value: legacySeed);
      final storage = DeviceStorage.forTesting();

      await storage.initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );

      expect(storage.getPrivateKey(), orderedEquals(legacySeed));
      expect(keyStore.writeCount, 0);
      expect(preferences.containsKey('private_key'), isFalse);
    });

    test(
      'new private-key store takes precedence over legacy preference',
      () async {
        final storedSeed = _seed(27);
        final preferences = await _preferences({
          'private_key': 'corrupt legacy value that must not be decoded',
          'public_key': await CryptoService.publicKeyBase64ForSeed(storedSeed),
        });
        final keyStore = FakePrivateKeyStore(value: storedSeed);
        final storage = DeviceStorage.forTesting();

        await storage.initialize(
          preferences: preferences,
          privateKeyStore: keyStore,
        );

        expect(storage.getPrivateKey(), orderedEquals(storedSeed));
        expect(keyStore.writeCount, 0);
        expect(preferences.containsKey('private_key'), isFalse);
      },
    );

    test('missing key for existing identity refuses silent rotation', () async {
      final existingSeed = _seed(32);
      final preferences = await _preferences({
        'public_key': await CryptoService.publicKeyBase64ForSeed(existingSeed),
        'paired_clients': <String>['existing pairing marker'],
      });
      final keyStore = FakePrivateKeyStore();
      final storage = DeviceStorage.forTesting();

      await expectLater(
        storage.initialize(preferences: preferences, privateKeyStore: keyStore),
        throwsA(
          isA<IdentityKeyException>().having(
            (error) => error.message,
            'message',
            contains('refusing to generate'),
          ),
        ),
      );

      expect(keyStore.writeCount, 0);
      expect(storage.getPrivateKey(), isNull);
    });

    test(
      'private-key store read failure never falls back or rotates',
      () async {
        final legacySeed = _seed(37);
        final preferences = await _preferences({
          'private_key': base64Encode(legacySeed),
          'public_key': await CryptoService.publicKeyBase64ForSeed(legacySeed),
        });
        final keyStore = FakePrivateKeyStore()
          ..readError = StateError('backend unavailable');
        final storage = DeviceStorage.forTesting();

        await expectLater(
          storage.initialize(
            preferences: preferences,
            privateKeyStore: keyStore,
          ),
          throwsA(
            isA<IdentityKeyException>().having(
              (error) => error.message,
              'message',
              contains('Could not read'),
            ),
          ),
        );

        expect(keyStore.writeCount, 0);
        expect(preferences.getString('private_key'), base64Encode(legacySeed));
        expect(storage.getPrivateKey(), isNull);
      },
    );

    test('legacy migration write failure preserves the preference', () async {
      final legacySeed = _seed(47);
      final preferences = await _preferences({
        'private_key': base64Encode(legacySeed),
        'public_key': await CryptoService.publicKeyBase64ForSeed(legacySeed),
      });
      final keyStore = FakePrivateKeyStore()
        ..writeError = StateError('write denied');
      final storage = DeviceStorage.forTesting();

      await expectLater(
        storage.initialize(preferences: preferences, privateKeyStore: keyStore),
        throwsA(
          isA<IdentityKeyException>().having(
            (error) => error.message,
            'message',
            contains('Could not write'),
          ),
        ),
      );

      expect(preferences.getString('private_key'), base64Encode(legacySeed));
      expect(keyStore.value, isNull);
      expect(storage.getPrivateKey(), isNull);
    });

    test('failed migration read-back preserves the legacy identity', () async {
      final legacySeed = _seed(57);
      final preferences = await _preferences({
        'private_key': base64Encode(legacySeed),
        'public_key': await CryptoService.publicKeyBase64ForSeed(legacySeed),
      });
      final keyStore = FakePrivateKeyStore()..returnNullAfterWrite = true;
      final storage = DeviceStorage.forTesting();

      await expectLater(
        storage.initialize(preferences: preferences, privateKeyStore: keyStore),
        throwsA(
          isA<IdentityKeyException>().having(
            (error) => error.message,
            'message',
            contains('read-back verification'),
          ),
        ),
      );

      expect(preferences.getString('private_key'), base64Encode(legacySeed));
      expect(keyStore.deleteCount, 1);
      expect(keyStore.value, isNull);
      expect(storage.getPrivateKey(), isNull);
    });

    for (final entry in <(String, String)>[
      ('invalid base64', 'not valid base64!'),
      ('short seed', base64Encode(Uint8List(31))),
    ]) {
      test(
        'corrupt legacy ${entry.$1} fails without generating a key',
        () async {
          final corruptValue = entry.$2;
          final preferences = await _preferences({'private_key': corruptValue});
          final keyStore = FakePrivateKeyStore();
          final storage = DeviceStorage.forTesting();

          await expectLater(
            storage.initialize(
              preferences: preferences,
              privateKeyStore: keyStore,
            ),
            throwsA(
              isA<IdentityKeyException>().having(
                (error) => error.toString(),
                'logged form',
                isNot(contains(corruptValue)),
              ),
            ),
          );

          expect(keyStore.writeCount, 0);
          expect(preferences.getString('private_key'), corruptValue);
          expect(storage.getPrivateKey(), isNull);
        },
      );
    }

    test('public-key mismatch blocks legacy migration', () async {
      final legacySeed = _seed(67);
      final differentSeed = _seed(68);
      final preferences = await _preferences({
        'private_key': base64Encode(legacySeed),
        'public_key': await CryptoService.publicKeyBase64ForSeed(differentSeed),
      });
      final keyStore = FakePrivateKeyStore();

      await expectLater(
        DeviceStorage.forTesting().initialize(
          preferences: preferences,
          privateKeyStore: keyStore,
        ),
        throwsA(
          isA<IdentityKeyException>().having(
            (error) => error.message,
            'message',
            contains('does not match'),
          ),
        ),
      );

      expect(keyStore.writeCount, 0);
      expect(preferences.containsKey('private_key'), isTrue);
    });

    test(
      'unmatched store entry recovers the trusted key from preferences',
      () async {
        final trustedSeed = _seed(71);
        final strayStoreSeed = _seed(72);
        final preferences = await _preferences({
          'private_key': base64Encode(trustedSeed),
          'public_key': await CryptoService.publicKeyBase64ForSeed(trustedSeed),
          'paired_clients': <String>['existing pairing marker'],
        });
        final keyStore = FakePrivateKeyStore(value: strayStoreSeed);
        final storage = DeviceStorage.forTesting();

        await storage.initialize(
          preferences: preferences,
          privateKeyStore: keyStore,
        );

        expect(storage.getPrivateKey(), orderedEquals(trustedSeed));
        expect(keyStore.value, orderedEquals(trustedSeed));
        expect(keyStore.backup, orderedEquals(strayStoreSeed));
        expect(preferences.containsKey('private_key'), isFalse);
        expect(preferences.getStringList('paired_clients'), isNotEmpty);

        // The next launch loads the recovered key without recovering again.
        await DeviceStorage.forTesting().initialize(
          preferences: preferences,
          privateKeyStore: keyStore,
        );
        expect(keyStore.backupCount, 1);
      },
    );

    test(
      'unmatched store entry without a matching legacy key fails closed',
      () async {
        final trustedSeed = _seed(73);
        final strayStoreSeed = _seed(74);
        final unrelatedLegacySeed = _seed(75);
        final preferences = await _preferences({
          'private_key': base64Encode(unrelatedLegacySeed),
          'public_key': await CryptoService.publicKeyBase64ForSeed(trustedSeed),
        });
        final keyStore = FakePrivateKeyStore(value: strayStoreSeed);

        await expectLater(
          DeviceStorage.forTesting().initialize(
            preferences: preferences,
            privateKeyStore: keyStore,
          ),
          throwsA(
            isA<IdentityKeyException>().having(
              (error) => error.problem,
              'problem',
              IdentityProblem.mismatch,
            ),
          ),
        );

        expect(keyStore.value, orderedEquals(strayStoreSeed));
        expect(keyStore.writeCount, 0);
        expect(keyStore.backupCount, 0);
        expect(
          preferences.getString('private_key'),
          base64Encode(unrelatedLegacySeed),
        );
      },
    );

    test('recovery never replaces the store if its backup fails', () async {
      final trustedSeed = _seed(76);
      final strayStoreSeed = _seed(77);
      final preferences = await _preferences({
        'private_key': base64Encode(trustedSeed),
        'public_key': await CryptoService.publicKeyBase64ForSeed(trustedSeed),
      });
      final keyStore = FakePrivateKeyStore(value: strayStoreSeed)
        ..backupError = StateError('backup denied');

      await expectLater(
        DeviceStorage.forTesting().initialize(
          preferences: preferences,
          privateKeyStore: keyStore,
        ),
        throwsA(
          isA<IdentityKeyException>().having(
            (error) => error.problem,
            'problem',
            IdentityProblem.unavailable,
          ),
        ),
      );

      expect(keyStore.value, orderedEquals(strayStoreSeed));
      expect(keyStore.writeCount, 0);
      expect(preferences.getString('private_key'), base64Encode(trustedSeed));
    });

    test('failures report the problem that decides recovery', () async {
      final seed = _seed(78);
      final publicKey = await CryptoService.publicKeyBase64ForSeed(seed);

      Future<IdentityProblem> problemFor(
        Map<String, Object> values,
        FakePrivateKeyStore store,
      ) async {
        try {
          await DeviceStorage.forTesting().initialize(
            preferences: await _preferences(values),
            privateKeyStore: store,
          );
        } on IdentityKeyException catch (error) {
          return error.problem;
        }
        fail('initialize unexpectedly succeeded');
      }

      expect(
        await problemFor({
          'public_key': publicKey,
        }, FakePrivateKeyStore()..readError = StateError('locked')),
        IdentityProblem.unavailable,
      );
      expect(
        await problemFor({'public_key': publicKey}, FakePrivateKeyStore()),
        IdentityProblem.missing,
      );
      expect(
        await problemFor({
          'public_key': publicKey,
        }, FakePrivateKeyStore(value: Uint8List(8))),
        IdentityProblem.corrupt,
      );
    });
  });

  group('identity reset', () {
    test('backs up the old key and clears every pairing trace', () async {
      final oldSeed = _seed(81);
      final preferences = await _preferences({
        'public_key': await CryptoService.publicKeyBase64ForSeed(_seed(82)),
        'paired_clients': <String>['existing pairing marker'],
        'apns_tokens': '{"phone":"token"}',
        'last_connected_client': 'phone',
        'last_connected_at': '2026-11-01T00:00:00.000Z',
        'device_id': 'host-device-id',
      });
      final keyStore = FakePrivateKeyStore(value: oldSeed);
      final storage = DeviceStorage.forTesting();
      await expectLater(
        storage.initialize(preferences: preferences, privateKeyStore: keyStore),
        throwsA(isA<IdentityKeyException>()),
      );

      await storage.resetIdentity();

      expect(keyStore.value, isNull);
      expect(keyStore.backup, orderedEquals(oldSeed));
      for (final key in [
        'public_key',
        'paired_clients',
        'apns_tokens',
        'last_connected_client',
        'last_connected_at',
      ]) {
        expect(preferences.containsKey(key), isFalse, reason: key);
      }
      // The host keeps its signaling address; only its identity changes.
      expect(preferences.getString('device_id'), 'host-device-id');

      await storage.initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );
      expect(storage.getPrivateKey(), isNull, reason: 'fresh install state');
    });

    test('refuses to delete the old key when its backup fails', () async {
      final oldSeed = _seed(83);
      final preferences = await _preferences({
        'public_key': await CryptoService.publicKeyBase64ForSeed(_seed(84)),
        'paired_clients': <String>['existing pairing marker'],
      });
      final keyStore = FakePrivateKeyStore(value: oldSeed);
      final storage = DeviceStorage.forTesting();
      await expectLater(
        storage.initialize(preferences: preferences, privateKeyStore: keyStore),
        throwsA(isA<IdentityKeyException>()),
      );
      keyStore.backupError = StateError('backup denied');

      await expectLater(
        storage.resetIdentity(),
        throwsA(isA<IdentityKeyException>()),
      );

      expect(keyStore.value, orderedEquals(oldSeed));
      expect(preferences.getStringList('paired_clients'), isNotEmpty);
    });
  });

  group('automatic locking preference', () {
    test('defaults off before and after initialization', () async {
      final storage = DeviceStorage.forTesting();
      expect(storage.preventAutoLockEnabled.value, isFalse);

      await storage.initialize(
        preferences: await _preferences({}),
        privateKeyStore: FakePrivateKeyStore(),
      );

      expect(storage.preventAutoLockEnabled.value, isFalse);
    });

    test('persists enabled and disabled values across reloads', () async {
      final preferences = await _preferences({});
      final storage = DeviceStorage.forTesting();
      await storage.initialize(
        preferences: preferences,
        privateKeyStore: FakePrivateKeyStore(),
      );

      for (final enabled in [true, false]) {
        await storage.setPreventAutoLockEnabled(enabled);
        expect(preferences.getBool('prevent_auto_lock'), enabled);
        await preferences.reload();

        final reopened = DeviceStorage.forTesting();
        await reopened.initialize(
          preferences: preferences,
          privateKeyStore: FakePrivateKeyStore(),
        );
        expect(reopened.preventAutoLockEnabled.value, enabled);
      }
    });

    test('loads and notifies only after successful initialization', () async {
      final preferences = await _preferences({'prevent_auto_lock': true});
      final storage = DeviceStorage.forTesting();
      final changes = <bool>[];
      storage.preventAutoLockEnabled.addListener(
        () => changes.add(storage.preventAutoLockEnabled.value),
      );
      final keyStore = FakePrivateKeyStore()
        ..readError = StateError('read failed');

      await expectLater(
        storage.initialize(preferences: preferences, privateKeyStore: keyStore),
        throwsA(isA<IdentityKeyException>()),
      );
      expect(storage.preventAutoLockEnabled.value, isFalse);
      expect(changes, isEmpty);

      keyStore.readError = null;
      await storage.initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );
      expect(changes, [true]);
    });

    test('notifies changes only after persistence succeeds', () async {
      final completion = Completer<bool>();
      final preferences = _ControlledPreferences(
        await _preferences({}),
        completion.future,
      );
      final storage = DeviceStorage.forTesting();
      await storage.initialize(
        preferences: preferences,
        privateKeyStore: FakePrivateKeyStore(),
      );
      final changes = <bool>[];
      storage.preventAutoLockEnabled.addListener(
        () => changes.add(storage.preventAutoLockEnabled.value),
      );

      final saving = storage.setPreventAutoLockEnabled(true);
      expect(changes, isEmpty);
      expect(storage.preventAutoLockEnabled.value, isFalse);
      completion.complete(true);
      await saving;
      expect(changes, [true]);
      expect(preferences.getBool('prevent_auto_lock'), isTrue);

      await storage.setPreventAutoLockEnabled(true);
      expect(changes, [true]);
      await storage.setPreventAutoLockEnabled(false);
      expect(changes, [true, false]);
    });

    for (final throwsError in [false, true]) {
      test('failed write ${throwsError ? 'throws' : 'returns false'} '
          'without notifying', () async {
        final completion = Completer<bool>();
        final storage = DeviceStorage.forTesting();
        await storage.initialize(
          preferences: _ControlledPreferences(
            await _preferences({'prevent_auto_lock': true}),
            completion.future,
          ),
          privateKeyStore: FakePrivateKeyStore(),
        );
        var notifications = 0;
        storage.preventAutoLockEnabled.addListener(() => notifications++);

        final saving = storage.setPreventAutoLockEnabled(false);
        final assertion = expectLater(saving, throwsA(isA<StateError>()));
        if (throwsError) {
          completion.completeError(StateError('write failed'));
        } else {
          completion.complete(false);
        }
        await assertion;
        expect(storage.preventAutoLockEnabled.value, isTrue);
        expect(notifications, 0);
      });
    }

    test('setting before initialization throws instead of notifying', () async {
      final storage = DeviceStorage.forTesting();
      await expectLater(
        storage.setPreventAutoLockEnabled(true),
        throwsA(isA<StateError>()),
      );
      expect(storage.preventAutoLockEnabled.value, isFalse);
    });
  });

  group('system audio streaming preference', () {
    test('defaults off before and after initialization', () async {
      final storage = DeviceStorage.forTesting();
      expect(storage.audioStreamingEnabled.value, isFalse);
      expect(storage.getAudioStreamingEnabled(), isFalse);
      expect(storage.isAudioStreamingManaged, isFalse);

      await storage.initialize(
        preferences: await _preferences({}),
        privateKeyStore: FakePrivateKeyStore(),
      );

      expect(storage.audioStreamingEnabled.value, isFalse);
      expect(storage.getAudioStreamingEnabled(), isFalse);
    });

    test('persists enabled and disabled values across reloads', () async {
      final preferences = await _preferences({});
      final storage = DeviceStorage.forTesting();
      await storage.initialize(
        preferences: preferences,
        privateKeyStore: FakePrivateKeyStore(),
      );

      for (final enabled in [true, false]) {
        await storage.setAudioStreamingEnabled(enabled);
        expect(preferences.getBool('audio_streaming'), enabled);
        expect(storage.audioStreamingEnabled.value, enabled);
        expect(storage.getAudioStreamingEnabled(), enabled);
        await preferences.reload();

        final reopened = DeviceStorage.forTesting();
        await reopened.initialize(
          preferences: preferences,
          privateKeyStore: FakePrivateKeyStore(),
        );
        expect(reopened.audioStreamingEnabled.value, enabled);
        expect(reopened.getAudioStreamingEnabled(), enabled);
      }
    });

    test('loads and notifies only after successful identity load', () async {
      final preferences = await _preferences({'audio_streaming': true});
      final storage = DeviceStorage.forTesting();
      final changes = <bool>[];
      storage.audioStreamingEnabled.addListener(
        () => changes.add(storage.audioStreamingEnabled.value),
      );
      final keyStore = FakePrivateKeyStore()
        ..readError = StateError('read failed');

      await expectLater(
        storage.initialize(preferences: preferences, privateKeyStore: keyStore),
        throwsA(isA<IdentityKeyException>()),
      );
      expect(storage.audioStreamingEnabled.value, isFalse);
      expect(changes, isEmpty);

      keyStore.readError = null;
      await storage.initialize(
        preferences: preferences,
        privateKeyStore: keyStore,
      );
      expect(storage.audioStreamingEnabled.value, isTrue);
      expect(changes, [true]);
    });

    test('notifies changes only after persistence succeeds', () async {
      final completion = Completer<bool>();
      final preferences = _ControlledPreferences(
        await _preferences({}),
        completion.future,
      );
      final storage = DeviceStorage.forTesting();
      await storage.initialize(
        preferences: preferences,
        privateKeyStore: FakePrivateKeyStore(),
      );
      final changes = <bool>[];
      storage.audioStreamingEnabled.addListener(
        () => changes.add(storage.audioStreamingEnabled.value),
      );

      final saving = storage.setAudioStreamingEnabled(true);
      expect(changes, isEmpty);
      expect(storage.audioStreamingEnabled.value, isFalse);
      expect(storage.getAudioStreamingEnabled(), isFalse);
      expect(preferences.getBool('audio_streaming'), isNull);
      completion.complete(true);
      await saving;
      expect(changes, [true]);
      expect(preferences.getBool('audio_streaming'), isTrue);

      await storage.setAudioStreamingEnabled(true);
      expect(changes, [true]);
      await storage.setAudioStreamingEnabled(false);
      expect(changes, [true, false]);
      expect(preferences.getBool('audio_streaming'), isFalse);
      expect(storage.getAudioStreamingEnabled(), isFalse);
    });

    for (final initiallyEnabled in [true, false]) {
      for (final throwsError in [false, true]) {
        test('failed write ${throwsError ? 'throws' : 'returns false'} '
            'without changing $initiallyEnabled or notifying', () async {
          final completion = Completer<bool>();
          final preferences = _ControlledPreferences(
            await _preferences({'audio_streaming': initiallyEnabled}),
            completion.future,
          );
          final storage = DeviceStorage.forTesting();
          await storage.initialize(
            preferences: preferences,
            privateKeyStore: FakePrivateKeyStore(),
          );
          var notifications = 0;
          storage.audioStreamingEnabled.addListener(() => notifications++);

          final saving = storage.setAudioStreamingEnabled(!initiallyEnabled);
          final assertion = expectLater(saving, throwsA(isA<StateError>()));
          if (throwsError) {
            completion.completeError(StateError('write failed'));
          } else {
            completion.complete(false);
          }
          await assertion;
          expect(storage.audioStreamingEnabled.value, initiallyEnabled);
          expect(storage.getAudioStreamingEnabled(), initiallyEnabled);
          expect(preferences.getBool('audio_streaming'), initiallyEnabled);
          expect(notifications, 0);
        });
      }
    }

    for (final initiallyEnabled in [true, false]) {
      for (final throwsError in [false, true]) {
        test(
          'optimistic cache write ${throwsError ? 'throws' : 'returns false'} '
          'without publishing over $initiallyEnabled and a later save recovers',
          () async {
            final preferences = _OptimisticPreferences(
              await _preferences({'audio_streaming': initiallyEnabled}),
            );
            final storage = DeviceStorage.forTesting();
            await storage.initialize(
              preferences: preferences,
              privateKeyStore: FakePrivateKeyStore(),
            );
            final changes = <bool>[];
            storage.audioStreamingEnabled.addListener(
              () => changes.add(storage.audioStreamingEnabled.value),
            );

            final saving = storage.setAudioStreamingEnabled(!initiallyEnabled);
            final assertion = expectLater(saving, throwsA(isA<StateError>()));
            await Future<void>.delayed(Duration.zero);

            expect(preferences.writes, hasLength(1));
            expect(preferences.getBool('audio_streaming'), !initiallyEnabled);
            expect(storage.getAudioStreamingEnabled(), initiallyEnabled);
            expect(storage.audioStreamingEnabled.value, initiallyEnabled);
            expect(changes, isEmpty);

            if (throwsError) {
              preferences.writes.single.result.completeError(
                StateError('write failed'),
              );
            } else {
              preferences.writes.single.result.complete(false);
            }
            await assertion;
            expect(preferences.getBool('audio_streaming'), !initiallyEnabled);
            expect(storage.getAudioStreamingEnabled(), initiallyEnabled);
            expect(storage.audioStreamingEnabled.value, initiallyEnabled);
            expect(changes, isEmpty);

            // Retry the same value: it is cached, but has never been confirmed.
            final retry = storage.setAudioStreamingEnabled(!initiallyEnabled);
            await Future<void>.delayed(Duration.zero);
            expect(preferences.writes, hasLength(2));
            expect(storage.getAudioStreamingEnabled(), initiallyEnabled);
            expect(storage.audioStreamingEnabled.value, initiallyEnabled);
            expect(changes, isEmpty);

            preferences.writes.last.result.complete(true);
            await retry;
            expect(storage.getAudioStreamingEnabled(), !initiallyEnabled);
            expect(storage.audioStreamingEnabled.value, !initiallyEnabled);
            expect(changes, [!initiallyEnabled]);
          },
        );
      }
    }

    test(
      'overlapping optimistic writes persist and publish in call order',
      () async {
        final preferences = _OptimisticPreferences(
          await _preferences({'audio_streaming': false}),
        );
        final storage = DeviceStorage.forTesting();
        await storage.initialize(
          preferences: preferences,
          privateKeyStore: FakePrivateKeyStore(),
        );
        final changes = <bool>[];
        final effectiveChanges = <bool>[];
        storage.audioStreamingEnabled.addListener(() {
          changes.add(storage.audioStreamingEnabled.value);
          effectiveChanges.add(storage.getAudioStreamingEnabled());
        });

        final enable = storage.setAudioStreamingEnabled(true);
        final disable = storage.setAudioStreamingEnabled(false);
        await Future<void>.delayed(Duration.zero);

        expect(preferences.writes, hasLength(1));
        expect(preferences.writes.single.key, 'audio_streaming');
        expect(preferences.writes.single.value, isTrue);
        expect(preferences.getBool('audio_streaming'), isTrue);
        expect(storage.getAudioStreamingEnabled(), isFalse);
        expect(storage.audioStreamingEnabled.value, isFalse);
        expect(changes, isEmpty);

        preferences.writes.single.result.complete(true);
        await enable;
        await Future<void>.delayed(Duration.zero);

        expect(preferences.writes, hasLength(2));
        expect(preferences.writes.last.key, 'audio_streaming');
        expect(preferences.writes.last.value, isFalse);
        expect(preferences.getBool('audio_streaming'), isFalse);
        expect(storage.getAudioStreamingEnabled(), isTrue);
        expect(storage.audioStreamingEnabled.value, isTrue);
        expect(changes, [true]);
        expect(effectiveChanges, [true]);

        preferences.writes.last.result.complete(true);
        await disable;
        expect(storage.getAudioStreamingEnabled(), isFalse);
        expect(storage.audioStreamingEnabled.value, isFalse);
        expect(changes, [true, false]);
        expect(effectiveChanges, [true, false]);
      },
    );

    test('setting before initialization throws instead of notifying', () async {
      final storage = DeviceStorage.forTesting();
      var notifications = 0;
      storage.audioStreamingEnabled.addListener(() => notifications++);

      await expectLater(
        storage.setAudioStreamingEnabled(true),
        throwsA(isA<StateError>()),
      );
      expect(storage.audioStreamingEnabled.value, isFalse);
      expect(storage.getAudioStreamingEnabled(), isFalse);
      expect(notifications, 0);
    });

    for (final (override, enabled) in <(String, bool)>[
      ('1', true),
      ('true', true),
      (' TRUE ', true),
      ('0', false),
      ('false', false),
      (' FaLsE ', false),
    ]) {
      test(
        'managed override "$override" remains the effective state',
        () async {
          final preferences = await _preferences({'audio_streaming': !enabled});
          final storage = DeviceStorage.forTesting(
            environment: {'AFK_AUDIO_STREAMING': override},
          );
          final changes = <bool>[];
          storage.audioStreamingEnabled.addListener(
            () => changes.add(storage.audioStreamingEnabled.value),
          );
          expect(storage.isAudioStreamingManaged, isTrue);
          expect(storage.audioStreamingEnabled.value, isFalse);

          await storage.initialize(
            preferences: preferences,
            privateKeyStore: FakePrivateKeyStore(),
          );
          expect(storage.audioStreamingEnabled.value, enabled);
          expect(storage.getAudioStreamingEnabled(), enabled);
          expect(changes, enabled ? [true] : isEmpty);
          changes.clear();

          // A saved local preference must not make the settings switch disagree
          // with the environment policy that capture actually uses.
          for (final saved in [enabled, !enabled]) {
            await storage.setAudioStreamingEnabled(saved);
            expect(preferences.getBool('audio_streaming'), saved);
            expect(storage.audioStreamingEnabled.value, enabled);
            expect(storage.getAudioStreamingEnabled(), enabled);
            expect(storage.isAudioStreamingManaged, isTrue);
            expect(changes, isEmpty);
          }
        },
      );
    }

    for (final override in ['', '   ', 'yes', '2']) {
      for (final enabled in [true, false]) {
        test(
          'unrecognized override "$override" uses stored $enabled',
          () async {
            final storage = DeviceStorage.forTesting(
              environment: {'AFK_AUDIO_STREAMING': override},
            );
            await storage.initialize(
              preferences: await _preferences({'audio_streaming': enabled}),
              privateKeyStore: FakePrivateKeyStore(),
            );
            expect(storage.isAudioStreamingManaged, isFalse);
            expect(storage.audioStreamingEnabled.value, enabled);
            expect(storage.getAudioStreamingEnabled(), enabled);

            await storage.setAudioStreamingEnabled(!enabled);
            expect(storage.audioStreamingEnabled.value, !enabled);
            expect(storage.getAudioStreamingEnabled(), !enabled);
          },
        );
      }
    }
  });

  group('paired clients', () {
    test(
      're-pairing the same public key replaces its legacy device ID',
      () async {
        final storage = await _emptyStorage();
        await storage.addPairedClient(
          PairedClient(
            deviceId: 'legacy-device-id',
            publicKey: 'same-public-key',
            deviceName: 'Phone',
          ),
        );

        await storage.addPairedClient(
          PairedClient(
            deviceId: 'new-device-id',
            publicKey: 'same-public-key',
            deviceName: 'Phone',
          ),
        );

        final clients = storage.getPairedClients();
        expect(clients, hasLength(1));
        expect(clients.single.deviceId, 'new-device-id');
      },
    );

    test('retains clients with distinct device IDs and public keys', () async {
      final storage = await _emptyStorage();
      await storage.addPairedClient(
        PairedClient(deviceId: 'device-a', publicKey: 'public-key-a'),
      );
      await storage.addPairedClient(
        PairedClient(deviceId: 'device-b', publicKey: 'public-key-b'),
      );

      expect(storage.getPairedClients(), hasLength(2));
    });
  });
}

Future<DeviceStorage> _emptyStorage() async {
  final storage = DeviceStorage.forTesting();
  await storage.initialize(
    preferences: await _preferences({}),
    privateKeyStore: FakePrivateKeyStore(),
  );
  return storage;
}

Future<SharedPreferences> _preferences(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  return SharedPreferences.getInstance();
}

/// Delays or fails preference writes without modifying the persisted store.
class _ControlledPreferences implements SharedPreferences {
  _ControlledPreferences(this.delegate, this.writeResult);

  final SharedPreferences delegate;
  final Future<bool> writeResult;

  @override
  bool containsKey(String key) => delegate.containsKey(key);

  @override
  String? getString(String key) => delegate.getString(key);

  @override
  bool? getBool(String key) => delegate.getBool(key);

  @override
  Future<bool> setBool(String key, bool value) async {
    if (!await writeResult) return false;
    return delegate.setBool(key, value);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

/// Models SharedPreferences' optimistic cache independently of write results.
class _OptimisticPreferences implements SharedPreferences {
  _OptimisticPreferences(this.delegate);

  final SharedPreferences delegate;
  final writes = <({String key, bool value, Completer<bool> result})>[];

  @override
  bool containsKey(String key) => delegate.containsKey(key);

  @override
  String? getString(String key) => delegate.getString(key);

  @override
  bool? getBool(String key) => delegate.getBool(key);

  @override
  Future<bool> setBool(String key, bool value) async {
    final result = Completer<bool>();
    writes.add((key: key, value: value, result: result));
    // The delegate mutates its cache immediately, before any write resolves.
    await delegate.setBool(key, value);
    return await result.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

Uint8List _seed(int offset, {int length = 32}) {
  return Uint8List.fromList(
    List<int>.generate(length, (index) => (index + offset) & 0xff),
  );
}
