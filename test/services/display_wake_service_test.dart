/// Tests platform gating and native video/audio demand and auto-lock contracts.
library;

import 'package:afk_host/services/display_wake_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('app.afkdev.display_wake');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) respond;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    calls = [];
    respond = (_) async => true;
    messenger.setMockMethodCallHandler(channel, (call) {
      calls.add(call);
      return respond(call);
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('video capture pause', () {
    test('passes pause and resume as boolean maps', () async {
      expect(
        await DisplayWakeService.shared.setVideoCapturePaused(true),
        isTrue,
      );
      expect(
        await DisplayWakeService.shared.setVideoCapturePaused(false),
        isTrue,
      );
      expect(calls.map((call) => call.method), [
        'setVideoCapturePaused',
        'setVideoCapturePaused',
      ]);
      expect(calls.map((call) => call.arguments), [
        {'paused': true},
        {'paused': false},
      ]);
    });

    for (final result in [false, null]) {
      test('returns false for native result $result', () async {
        respond = (_) async => result;
        expect(
          await DisplayWakeService.shared.setVideoCapturePaused(true),
          isFalse,
        );
      });
    }

    test('returns false for a failing or missing platform method', () async {
      respond = (_) async => throw PlatformException(code: 'capture_failed');
      expect(
        await DisplayWakeService.shared.setVideoCapturePaused(true),
        isFalse,
      );
      messenger.setMockMethodCallHandler(channel, null);
      expect(
        await DisplayWakeService.shared.setVideoCapturePaused(false),
        isFalse,
      );
    });

    for (final platform in TargetPlatform.values.where(
      (p) => p != TargetPlatform.macOS,
    )) {
      test('keeps sender-only behavior on $platform', () async {
        debugDefaultTargetPlatformOverride = platform;
        expect(
          await DisplayWakeService.shared.setVideoCapturePaused(true),
          isTrue,
        );
        expect(
          await DisplayWakeService.shared.setVideoCapturePaused(false),
          isTrue,
        );
        expect(calls, isEmpty);
      });
    }
  });

  group('system audio capture', () {
    test('passes enable and disable as boolean maps', () async {
      expect(
        await DisplayWakeService.shared.setSystemAudioCaptureEnabled(true),
        isTrue,
      );
      expect(
        await DisplayWakeService.shared.setSystemAudioCaptureEnabled(false),
        isTrue,
      );
      expect(calls.map((call) => call.method), [
        'setSystemAudioCaptureEnabled',
        'setSystemAudioCaptureEnabled',
      ]);
      expect(calls.map((call) => call.arguments), [
        {'enabled': true},
        {'enabled': false},
      ]);
    });

    for (final result in [false, null]) {
      test('returns false for native result $result', () async {
        respond = (_) async => result;
        for (final enabled in [true, false]) {
          expect(
            await DisplayWakeService.shared.setSystemAudioCaptureEnabled(
              enabled,
            ),
            isFalse,
          );
        }
        expect(calls, hasLength(2));
      });
    }

    for (final error in <Exception>[
      PlatformException(code: 'audio_capture_failed'),
      MissingPluginException('system audio method unavailable'),
    ]) {
      test(
        'returns false when the platform throws ${error.runtimeType}',
        () async {
          respond = (_) async => throw error;
          for (final enabled in [true, false]) {
            expect(
              await DisplayWakeService.shared.setSystemAudioCaptureEnabled(
                enabled,
              ),
              isFalse,
            );
          }
          expect(calls, hasLength(2));
        },
      );
    }

    test('returns false when the platform handler is missing', () async {
      messenger.setMockMethodCallHandler(channel, null);
      expect(
        await DisplayWakeService.shared.setSystemAudioCaptureEnabled(true),
        isFalse,
      );
      expect(
        await DisplayWakeService.shared.setSystemAudioCaptureEnabled(false),
        isFalse,
      );
    });

    for (final platform in TargetPlatform.values.where(
      (p) => p != TargetPlatform.macOS,
    )) {
      test('does not invoke native audio capture on $platform', () async {
        debugDefaultTargetPlatformOverride = platform;
        respond = (_) async => throw PlatformException(code: 'must_not_call');
        expect(
          await DisplayWakeService.shared.setSystemAudioCaptureEnabled(true),
          isTrue,
        );
        expect(
          await DisplayWakeService.shared.setSystemAudioCaptureEnabled(false),
          isTrue,
        );
        expect(calls, isEmpty);
      });
    }
  });

  test('supports auto-lock prevention only on native macOS', () {
    for (final platform in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = platform;
      expect(
        DisplayWakeService.shared.supportsAutoLockPrevention,
        !kIsWeb && platform == TargetPlatform.macOS,
        reason: '$platform',
      );
    }
  });

  test('passes enable and disable as direct boolean arguments', () async {
    expect(await DisplayWakeService.shared.setPreventAutoLock(true), isTrue);
    expect(await DisplayWakeService.shared.setPreventAutoLock(false), isTrue);
    expect(calls.map((call) => call.method), [
      'setPreventAutoLock',
      'setPreventAutoLock',
    ]);
    expect(calls.map((call) => call.arguments), [true, false]);
  });

  for (final result in [false, null]) {
    test('returns false for native result $result', () async {
      respond = (_) async => result;
      expect(await DisplayWakeService.shared.setPreventAutoLock(true), isFalse);
      expect(calls, hasLength(1));
    });
  }

  test('returns false when the platform method fails', () async {
    respond = (_) async => throw PlatformException(code: 'assertion_failed');
    expect(await DisplayWakeService.shared.setPreventAutoLock(true), isFalse);
    expect(await DisplayWakeService.shared.setPreventAutoLock(false), isFalse);
    expect(calls, hasLength(2));
  });

  test('returns false when the platform method is missing', () async {
    messenger.setMockMethodCallHandler(channel, null);
    expect(await DisplayWakeService.shared.setPreventAutoLock(true), isFalse);
  });

  for (final platform in TargetPlatform.values.where(
    (p) => p != TargetPlatform.macOS,
  )) {
    test('does not invoke native code on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      expect(DisplayWakeService.shared.supportsAutoLockPrevention, isFalse);
      expect(await DisplayWakeService.shared.setPreventAutoLock(true), isFalse);
      expect(
        await DisplayWakeService.shared.setPreventAutoLock(false),
        isFalse,
      );
      expect(calls, isEmpty);
    });
  }
}
