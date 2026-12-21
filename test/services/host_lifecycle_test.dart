/// Tests the rules behind Close, Quit, and the menu-bar session count:
/// when each one prompts, what a cancellation is allowed to change, and what
/// the menu bar is told.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:afk_host/services/device_storage.dart';
import 'package:afk_host/services/host_lifecycle.dart';
import 'package:afk_host/services/terminal_service.dart';
import 'package:afk_host/services/terminal_session_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_private_key_store.dart';

/// PTY-less session, as in `terminal_session_metadata_test.dart`.
class _FakeTerminalSession extends TerminalSession {
  final _controller = StreamController<Uint8List>.broadcast(sync: true);

  _FakeTerminalSession({required super.id});

  @override
  Stream<Uint8List> get output => _controller.stream;

  @override
  void start({int rows = 24, int cols = 80, String? command}) {}

  @override
  void dispose() {
    _controller.close();
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TerminalSessionManager manager;
  late DeviceStorage storage;

  // Recorded prompt/window traffic for the assertions below.
  late List<String> events;
  late CloseNoticeAnswer closeAnswer;
  late bool quitAnswer;
  late List<int> publishedCounts;
  int? lastWarnedCount;

  Future<DeviceStorage> freshStorage([
    Map<String, Object> values = const {},
  ]) async {
    SharedPreferences.setMockInitialValues(values);
    final created = DeviceStorage.forTesting();
    await created.initialize(
      preferences: await SharedPreferences.getInstance(),
      privateKeyStore: FakePrivateKeyStore(),
    );
    return created;
  }

  HostLifecycleController build() => HostLifecycleController(
    manager: manager,
    storage: storage,
    showCloseNotice: () async {
      events.add('close-notice');
      return closeAnswer;
    },
    showQuitWarning: (count) async {
      events.add('quit-warning');
      lastWarnedCount = count;
      return quitAnswer;
    },
    presentWindow: () async => events.add('present-window'),
    dismissWindow: () async => events.add('dismiss-window'),
    publishSessionCount: (count) async => publishedCounts.add(count),
  );

  setUp(() async {
    manager = TerminalSessionManager.forTesting();
    manager.sessionFactory = (id) => _FakeTerminalSession(id: id);
    storage = await freshStorage();
    events = [];
    publishedCounts = [];
    closeAnswer = (proceed: true, dontShowAgain: false);
    quitAnswer = true;
    lastWarnedCount = null;
  });

  tearDown(() => manager.disposeAll());

  group('window close', () {
    test('hides without a word when no session is at stake', () async {
      expect(await build().confirmWindowClose(), isTrue);
      expect(events, isEmpty);
    });

    test('explains once, then hides', () async {
      manager.createSession();

      expect(await build().confirmWindowClose(), isTrue);
      expect(events, ['close-notice']);
    });

    test('cancelling keeps the window open and the session running', () async {
      final id = manager.createSession();
      closeAnswer = (proceed: false, dontShowAgain: false);

      expect(await build().confirmWindowClose(), isFalse);
      expect(manager.session(id), isNotNull);
    });

    test('“don’t show again” persists and silences later closes', () async {
      manager.createSession();
      closeAnswer = (proceed: true, dontShowAgain: true);

      final lifecycle = build();
      expect(await lifecycle.confirmWindowClose(), isTrue);
      expect(storage.isTerminalCloseNoticeSuppressed, isTrue);

      events.clear();
      expect(await lifecycle.confirmWindowClose(), isTrue);
      expect(events, isEmpty);
    });

    test('a suppressed preference survives a restart', () async {
      manager.createSession();
      storage = await freshStorage({'terminal_close_notice_suppressed': true});

      expect(await build().confirmWindowClose(), isTrue);
      expect(events, isEmpty);
    });

    test('turning the reminder back on brings the notice back', () async {
      manager.createSession();
      await storage.setTerminalCloseNoticeSuppressed(true);
      final lifecycle = build();
      expect(await lifecycle.confirmWindowClose(), isTrue);
      expect(events, isEmpty);

      // What the Settings switch does — the preference is reversible.
      await storage.setTerminalCloseNoticeSuppressed(false);

      expect(await lifecycle.confirmWindowClose(), isTrue);
      expect(events, ['close-notice']);
    });

    test('ticking the box but cancelling records nothing', () async {
      manager.createSession();
      closeAnswer = (proceed: false, dontShowAgain: true);

      expect(await build().confirmWindowClose(), isFalse);
      expect(storage.isTerminalCloseNoticeSuppressed, isFalse);
    });

    test('a second ask while one notice is open is refused', () async {
      manager.createSession();
      final gate = Completer<CloseNoticeAnswer>();
      final lifecycle = HostLifecycleController(
        manager: manager,
        storage: storage,
        showCloseNotice: () {
          events.add('close-notice');
          return gate.future;
        },
        showQuitWarning: (_) async => true,
        presentWindow: () async {},
        dismissWindow: () async {},
        publishSessionCount: (_) async {},
      );

      final first = lifecycle.confirmWindowClose();
      expect(await lifecycle.confirmWindowClose(), isFalse);
      expect(events, ['close-notice']);

      gate.complete((proceed: true, dontShowAgain: false));
      expect(await first, isTrue);
    });
  });

  group('quit', () {
    test('shuts down unprompted when nothing is running', () async {
      expect(await build().confirmQuit(), isTrue);
      expect(events, isEmpty);
    });

    test('warns with the live count, in the window it raised', () async {
      manager.createSession();
      manager.createSession();

      expect(await build().confirmQuit(), isTrue);
      expect(events, ['present-window', 'quit-warning']);
      expect(lastWarnedCount, 2);
    });

    test('cancelling puts the window back and ends nothing', () async {
      final id = manager.createSession();
      quitAnswer = false;

      expect(await build().confirmQuit(), isFalse);
      expect(events, ['present-window', 'quit-warning', 'dismiss-window']);
      expect(manager.session(id), isNotNull);
    });
  });

  group('platform rules', () {
    test('the window layer asks wherever a native shell asks it', () {
      // macOS asks from the menu bar and the close button, Linux from the GTK
      // runner's delete-event. Windows has nothing that asks yet, so leaving
      // the handler uninstalled is what keeps its close behaving as before.
      expect(nativeShellAsksLifecycleQuestions('macos'), isTrue);
      expect(nativeShellAsksLifecycleQuestions('linux'), isTrue);
      expect(nativeShellAsksLifecycleQuestions('windows'), isFalse);
    });

    test('closing hides the window everywhere the notice is offered', () {
      // The notice explains a window that hides; where closing quits instead
      // there is nothing to explain and nothing to reverse in Settings.
      expect(closingHidesWindow('macos'), isTrue);
      expect(closingHidesWindow('linux'), isTrue);
      expect(closingHidesWindow('windows'), isFalse);
    });

    test('the running platform is the default subject', () {
      expect(
        nativeShellAsksLifecycleQuestions(),
        nativeShellAsksLifecycleQuestions(Platform.operatingSystem),
      );
      expect(
        closingHidesWindow(),
        closingHidesWindow(Platform.operatingSystem),
      );
    });
  });

  group('menu bar session count', () {
    test('publishes the current count, then every change', () async {
      final lifecycle = build();
      lifecycle.start();
      addTearDown(lifecycle.stop);

      final first = manager.createSession();
      final second = manager.createSession();
      manager.disposeSession(first);
      manager.disposeSession(second);

      expect(publishedCounts, [0, 1, 2, 1, 0]);
    });

    test('stays quiet while sessions only retitle themselves', () async {
      final id = manager.createSession();
      final lifecycle = build();
      lifecycle.start();
      addTearDown(lifecycle.stop);
      publishedCounts.clear();

      manager.setActive(id);
      (manager.session(id)! as _FakeTerminalSession).controller.write(
        Uint8List.fromList('\x1b]2;busy\x07'.codeUnits),
      );

      expect(manager.displayTitleFor(id), 'busy');
      expect(publishedCounts, isEmpty);
    });

    test('stops publishing once the shell is gone', () async {
      final lifecycle = build();
      lifecycle.start();
      lifecycle.stop();
      publishedCounts.clear();

      manager.createSession();

      expect(publishedCounts, isEmpty);
    });
  });
}
