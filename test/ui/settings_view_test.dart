/// Tests Settings navigation and persisted audio, connection and terminal preferences.
library;

import 'dart:async';

import 'package:afk_host/services/device_storage.dart';
import 'package:afk_host/services/host_lifecycle.dart';
import 'package:afk_host/services/pairing_service.dart';
import 'package:afk_host/theme/app_theme.dart';
import 'package:afk_host/ui/settings_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_private_key_store.dart';

void main() {
  const closeReminder = 'Remind Me When Closing';
  const preventAutoLock = 'Prevent Automatic Locking';

  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

  setUp(() async {
    // Settings reads the singleton rather than an injected store, so the
    // singleton is what has to be given test preferences.
    SharedPreferences.setMockInitialValues({});
    await DeviceStorage.shared.initialize(
      preferences: await SharedPreferences.getInstance(),
      privateKeyStore: FakePrivateKeyStore(),
    );
  });

  Future<void> pumpSettings(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: SettingsView(
            pairingService: PairingService(),
            onPairingSuccess: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder autoLockSwitch() => find.descendant(
    of: find
        .ancestor(of: find.text(preventAutoLock), matching: find.byType(Row))
        .first,
    matching: find.byType(Switch),
  );

  Finder audioSwitch() => find.descendant(
    of: find
        .ancestor(
          of: find.text('Stream System Audio'),
          matching: find.byType(Row),
        )
        .first,
    matching: find.byType(Switch),
  );

  testWidgets(
    'system audio toggle persists and updates effective live demand',
    (tester) async {
      await pumpSettings(tester);
      await tester.ensureVisible(audioSwitch());
      expect(tester.widget<Switch>(audioSwitch()).value, isFalse);
      await tester.tap(audioSwitch());
      await tester.pumpAndSettle();
      final preferences = await SharedPreferences.getInstance();
      expect(preferences.getBool('audio_streaming'), isTrue);
      expect(DeviceStorage.shared.audioStreamingEnabled.value, isTrue);
      expect(tester.widget<Switch>(audioSwitch()).value, isTrue);
      await tester.tap(audioSwitch());
      await tester.pumpAndSettle();
      expect(preferences.getBool('audio_streaming'), isFalse);
      expect(DeviceStorage.shared.audioStreamingEnabled.value, isFalse);
      expect(tester.widget<Switch>(audioSwitch()).value, isFalse);
    },
    variant: macOS,
  );

  testWidgets(
    'audio switch reflects external changes and detaches on disposal',
    (tester) async {
      await pumpSettings(tester);
      await DeviceStorage.shared.setAudioStreamingEnabled(true);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(audioSwitch()).value, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await DeviceStorage.shared.setAudioStreamingEnabled(false);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
    variant: macOS,
  );

  for (final throwsError in [false, true]) {
    testWidgets('failed audio save leaves the switch off and reports an error '
        '(throws=$throwsError)', (tester) async {
      final completion = Completer<bool>();
      await DeviceStorage.shared.initialize(
        preferences: _ControlledPreferences(
          await SharedPreferences.getInstance(),
          completion.future,
        ),
        privateKeyStore: FakePrivateKeyStore(),
      );
      await pumpSettings(tester);
      await tester.ensureVisible(audioSwitch());
      await tester.tap(audioSwitch());
      await tester.pump();
      expect(tester.widget<Switch>(audioSwitch()).value, isFalse);
      if (throwsError) {
        completion.completeError(StateError('write failed'));
      } else {
        completion.complete(false);
      }
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(audioSwitch()).value, isFalse);
      expect(DeviceStorage.shared.audioStreamingEnabled.value, isFalse);
      expect(
        find.textContaining('Could not save the system audio'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    }, variant: macOS);
  }

  testWidgets('macOS offers automatic locking prevention, off by default', (
    tester,
  ) async {
    await pumpSettings(tester);

    expect(find.text('CONNECTION'), findsOneWidget);
    expect(find.text(preventAutoLock), findsOneWidget);
    expect(tester.widget<Switch>(autoLockSwitch()).value, isFalse);
    expect(find.textContaining('terminal-only connections'), findsOneWidget);
    expect(find.textContaining('exposed to anyone nearby'), findsOneWidget);
    expect(find.textContaining('Manual locks still work'), findsOneWidget);
  }, variant: macOS);

  for (final platform in [TargetPlatform.linux, TargetPlatform.windows]) {
    testWidgets(
      'automatic locking prevention is hidden on ${platform.name}',
      (tester) async {
        await pumpSettings(tester);

        expect(find.text('CONNECTION'), findsNothing);
        expect(find.text(preventAutoLock), findsNothing);
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

  testWidgets('automatic locking toggle persists and survives reopening', (
    tester,
  ) async {
    await pumpSettings(tester);

    await tester.tap(autoLockSwitch());
    await tester.pumpAndSettle();

    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getBool('prevent_auto_lock'), isTrue);
    expect(DeviceStorage.shared.preventAutoLockEnabled.value, isTrue);
    expect(tester.widget<Switch>(autoLockSwitch()).value, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await preferences.reload();
    await DeviceStorage.shared.initialize(
      preferences: preferences,
      privateKeyStore: FakePrivateKeyStore(),
    );
    await pumpSettings(tester);
    expect(tester.widget<Switch>(autoLockSwitch()).value, isTrue);

    await tester.tap(autoLockSwitch());
    await tester.pumpAndSettle();
    expect(preferences.getBool('prevent_auto_lock'), isFalse);
    expect(tester.widget<Switch>(autoLockSwitch()).value, isFalse);
  }, variant: macOS);

  testWidgets('automatic locking toggle reflects changes outside Settings', (
    tester,
  ) async {
    await pumpSettings(tester);

    await DeviceStorage.shared.setPreventAutoLockEnabled(true);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(autoLockSwitch()).value, isTrue);
  }, variant: macOS);

  for (final throwsError in [false, true]) {
    testWidgets('failed automatic locking save '
        '${throwsError ? 'throws' : 'returns false'} and shows an error', (
      tester,
    ) async {
      final completion = Completer<bool>();
      await DeviceStorage.shared.initialize(
        preferences: _ControlledPreferences(
          await SharedPreferences.getInstance(),
          completion.future,
        ),
        privateKeyStore: FakePrivateKeyStore(),
      );
      await pumpSettings(tester);

      await tester.tap(autoLockSwitch());
      await tester.pump();
      expect(tester.widget<Switch>(autoLockSwitch()).value, isFalse);
      if (throwsError) {
        completion.completeError(StateError('write failed'));
      } else {
        completion.complete(false);
      }
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(autoLockSwitch()).value, isFalse);
      expect(DeviceStorage.shared.preventAutoLockEnabled.value, isFalse);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('Could not save'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: macOS);
  }

  testWidgets('failed save after closing Settings does not use its context', (
    tester,
  ) async {
    final completion = Completer<bool>();
    await DeviceStorage.shared.initialize(
      preferences: _ControlledPreferences(
        await SharedPreferences.getInstance(),
        completion.future,
      ),
      privateKeyStore: FakePrivateKeyStore(),
    );
    await pumpSettings(tester);
    await tester.tap(autoLockSwitch());
    await tester.pumpWidget(const SizedBox.shrink());

    completion.completeError(StateError('write failed'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }, variant: macOS);

  testWidgets('Settings exposes General, Support, and About without CLI', (
    tester,
  ) async {
    await pumpSettings(tester);

    expect(find.text('General'), findsOneWidget);
    expect(find.text('Support'), findsOneWidget);
    expect(find.text('About'), findsOneWidget);
    expect(find.text('CLI'), findsNothing);
    expect(find.text('Command Line Tool'), findsNothing);

    await tester.tap(find.text('Support'));
    await tester.pumpAndSettle();
    expect(find.text('DIAGNOSTIC LOGS'), findsOneWidget);

    await tester.tap(find.text('About'));
    await tester.pumpAndSettle();
    expect(find.text('Remote desktop for mobile'), findsOneWidget);

    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    expect(find.text(closeReminder), findsOneWidget);
  });

  testWidgets('the close reminder is offered where closing hides', (
    tester,
  ) async {
    // Both platforms this suite ever runs on hide on close — macOS locally,
    // Linux in CI — so the row is expected either way. Which platforms those
    // are is asserted in `host_lifecycle_test.dart`.
    expect(closingHidesWindow(), isTrue);

    await pumpSettings(tester);

    expect(find.text(closeReminder), findsOneWidget);
  });

  testWidgets('the reminder starts on and switching it off suppresses '
      'the notice', (tester) async {
    await pumpSettings(tester);

    final toggle = find.ancestor(
      of: find.text(closeReminder),
      matching: find.byType(Row),
    );
    final switchFinder = find.descendant(
      of: toggle.first,
      matching: find.byType(Switch),
    );

    expect(tester.widget<Switch>(switchFinder).value, isTrue);
    expect(DeviceStorage.shared.isTerminalCloseNoticeSuppressed, isFalse);

    await tester.tap(switchFinder);
    await tester.pumpAndSettle();

    // Shown as the reminder, stored as the suppression it reverses.
    expect(tester.widget<Switch>(switchFinder).value, isFalse);
    expect(DeviceStorage.shared.isTerminalCloseNoticeSuppressed, isTrue);
  });

  testWidgets('a suppressed notice is reversible from Settings', (
    tester,
  ) async {
    await DeviceStorage.shared.setTerminalCloseNoticeSuppressed(true);

    await pumpSettings(tester);

    final switchFinder = find.descendant(
      of: find
          .ancestor(of: find.text(closeReminder), matching: find.byType(Row))
          .first,
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(switchFinder).value, isFalse);

    await tester.tap(switchFinder);
    await tester.pumpAndSettle();

    expect(DeviceStorage.shared.isTerminalCloseNoticeSuppressed, isFalse);
  });
}

/// Holds writes pending so Settings can exercise failure and disposal paths.
class _ControlledPreferences implements SharedPreferences {
  _ControlledPreferences(this.delegate, this.writeResult);

  final SharedPreferences delegate;
  final Future<bool> writeResult;

  @override
  bool containsKey(String key) => delegate.containsKey(key);

  @override
  String? getString(String key) => delegate.getString(key);

  @override
  List<String>? getStringList(String key) => delegate.getStringList(key);

  @override
  double? getDouble(String key) => delegate.getDouble(key);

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
