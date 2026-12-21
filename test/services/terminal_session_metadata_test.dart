/// Tests for observable session metadata — OSC title/cwd exposure, stable
/// fallback labels, and manager notifications — plus desktop-only active
/// selection.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:afk_host/services/terminal_service.dart';
import 'package:afk_host/services/terminal_session_manager.dart';
import 'package:afk_host/services/terminal_turn_status_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// PTY-less session: `start` is a no-op; tests drive the real emulator core
/// by writing raw OSC sequences into [TerminalSession.controller], exactly
/// as PTY output would.
class FakeTerminalSession extends TerminalSession {
  final _controller = StreamController<Uint8List>.broadcast(sync: true);

  FakeTerminalSession({required super.id});

  @override
  Stream<Uint8List> get output => _controller.stream;

  @override
  void start({int rows = 24, int cols = 80, String? command}) {
    // No PTY in tests.
  }

  /// Feed raw PTY bytes through the production observer/emulator path.
  void emit(String text) =>
      processPtyOutputForTesting(Uint8List.fromList(utf8.encode(text)));

  @override
  void dispose() {
    _controller.close();
    super.dispose();
  }
}

void main() {
  late TerminalSessionManager mgr;
  var notifications = 0;

  String home() {
    final home = Platform.isWindows
        ? Platform.environment['USERPROFILE']
        : Platform.environment['HOME'];
    expect(home, isNotNull, reason: 'test environment must define a home dir');
    return home!;
  }

  FakeTerminalSession create() {
    final id = mgr.createSession();
    return mgr.session(id)! as FakeTerminalSession;
  }

  setUp(() {
    mgr = TerminalSessionManager.forTesting();
    mgr.sessionFactory = (id) => FakeTerminalSession(id: id);
    notifications = 0;
    mgr.addListener(() => notifications++);
  });

  tearDown(() => mgr.disposeAll());

  group('fallback labels', () {
    test('are human-readable and stable for the manager lifetime', () {
      final s1 = create();
      final s2 = create();
      notifications = 0;

      expect(mgr.displayTitleFor(s1.id), 'Terminal 1');
      expect(mgr.displayTitleFor(s2.id), 'Terminal 2');
      // Never expose UUIDs or wire sids in UI labels.
      expect(mgr.displayTitleFor(s1.id), isNot(contains(s1.id)));

      // Disposing an earlier session must not renumber the survivors.
      mgr.disposeSession(s1.id);
      expect(mgr.displayTitleFor(s2.id), 'Terminal 2');

      // Ordinals are never reused within the manager lifetime.
      final s3 = create();
      expect(mgr.displayTitleFor(s3.id), 'Terminal 3');
    });
  });

  group('OSC title', () {
    test('change produces one manager update and current metadata', () {
      final s = create();
      notifications = 0;

      s.emit('\x1b]2;My App\x07');

      expect(notifications, 1);
      expect(s.hasOscTitle, isTrue);
      expect(s.title, 'My App');
      expect(mgr.displayTitleFor(s.id), 'My App');
    });

    test('title is trimmed; fallback applies until a title is set', () {
      final s = create();
      expect(mgr.displayTitleFor(s.id), 'Terminal 1');
      notifications = 0;

      s.emit('\x1b]0;  spaced  \x07');

      expect(notifications, 1);
      expect(mgr.displayTitleFor(s.id), 'spaced');
    });

    test('re-emitted or empty titles are not metadata changes', () {
      final s = create();
      s.emit('\x1b]2;steady\x07');
      notifications = 0;

      s.emit('\x1b]2;steady\x07'); // unchanged
      s.emit('\x1b]2;\x07'); // empty: placeholder only
      s.emit('\x1b]2;   \x07'); // whitespace-only

      expect(notifications, 0);
      expect(mgr.displayTitleFor(s.id), 'steady');
    });
  });

  group('cwd', () {
    test('OSC 7 file URI is decoded and produces one manager update', () {
      final s = create();
      expect(s.cwd, isNull);
      expect(s.displayCwd, isNull);
      notifications = 0;

      s.emit('\x1b]7;file://localhost${home()}/code%20base\x07');

      expect(notifications, 1);
      expect(s.cwd, '${home()}/code base');
      expect(s.displayCwd, '~/code base');
    });

    test('paths outside home are shown verbatim; home itself collapses', () {
      final s = create();

      s.emit('\x1b]7;file:///var/log\x07');
      expect(s.cwd, '/var/log');
      expect(s.displayCwd, '/var/log');

      s.emit('\x1b]7;file://localhost${home()}\x07');
      expect(s.cwd, home());
      expect(s.displayCwd, '~');
    });

    test('OSC 9;9 (ConEmu) quoted path is unwrapped', () {
      final s = create();
      notifications = 0;

      s.emit('\x1b]9;9;"/opt/tools"\x07');

      expect(notifications, 1);
      expect(s.cwd, '/opt/tools');
    });

    test('OSC 1337 (iTerm2) bare path is used as-is', () {
      final s = create();
      notifications = 0;

      s.emit('\x1b]1337;CurrentDir=/opt/iterm\x07');

      expect(notifications, 1);
      expect(s.cwd, '/opt/iterm');
    });

    test('cleared or re-emitted cwd updates state without extra noise', () {
      final s = create();
      s.emit('\x1b]7;file:///var/log\x07');
      notifications = 0;

      s.emit('\x1b]7;file:///var/log\x07'); // unchanged
      expect(notifications, 0);

      s.emit('\x1b]7;\x07'); // cleared by the shell
      expect(notifications, 1);
      expect(s.cwd, isNull);
      expect(s.displayCwd, isNull);
    });
  });

  group('terminal turn status', () {
    test('latches a dot only for a completed running turn', () {
      final s = create();
      expect(s.turnState, TerminalTurnState.unknown);
      expect(s.hasWaitingNotification, isFalse);
      notifications = 0;

      // An initial clear is synchronization, not completed work.
      s.emit('\x1b]9;4;0\x07');
      expect(s.turnState, TerminalTurnState.waiting);
      expect(s.hasWaitingNotification, isFalse);
      expect(notifications, 1);

      s.emit('\x1b]9;4;3\x07');
      expect(s.turnState, TerminalTurnState.running);
      expect(notifications, 2);

      s.emit('\x1b]9;4;3\x07');
      expect(notifications, 2);

      s.emit('\x1b]9;4;0\x07');
      expect(s.turnState, TerminalTurnState.waiting);
      expect(s.hasWaitingNotification, isTrue);
      expect(notifications, 3);

      // Lifecycle can move on without acknowledging completed work.
      s.emit('\x1b]9;4;3\x07');
      expect(s.turnState, TerminalTurnState.running);
      expect(s.hasWaitingNotification, isTrue);
      expect(notifications, 4);
    });

    test('real input acknowledges but automatic terminal replies do not', () {
      final s = create();
      s.emit('\x1b]9;4;3\x07\x1b]9;4;0\x07');
      expect(s.hasWaitingNotification, isTrue);
      notifications = 0;

      // Device Attributes makes the emulator answer through onOutput while it
      // is ingesting PTY output; that is not user attention.
      s.emit('\x1b[c');
      expect(s.hasWaitingNotification, isTrue);
      expect(notifications, 0);

      s.write('x');
      expect(s.hasWaitingNotification, isFalse);
      expect(notifications, 1);
    });

    test('selecting a background session acknowledges it once', () {
      final s1 = create();
      final s2 = create();
      s2.emit('\x1b]9;4;3\x07\x1b]9;4;0\x07');
      expect(mgr.activeSessionId, s1.id);
      expect(s2.hasWaitingNotification, isTrue);
      notifications = 0;

      mgr.setActive(s2.id);

      expect(mgr.activeSessionId, s2.id);
      expect(s2.hasWaitingNotification, isFalse);
      expect(notifications, 1);
    });
  });

  group('desktop active selection', () {
    test('setActive changes only the desktop active choice', () {
      final s1 = create();
      final s2 = create();
      final sid1 = mgr.sidForSession(s1.id);
      final sid2 = mgr.sidForSession(s2.id);
      expect(mgr.activeSessionId, s1.id); // first created is active
      notifications = 0;

      mgr.setActive(s2.id);

      expect(notifications, 1);
      expect(mgr.activeSessionId, s2.id);
      expect(mgr.activeSession, same(s2));
      // Holdership and phone-facing sid mapping are untouched.
      expect(s1.holder, 'host');
      expect(s2.holder, 'host');
      expect(mgr.sidOf(s1.id), sid1);
      expect(mgr.sidOf(s2.id), sid2);
    });

    test('metadata updates do not change the active selection', () {
      final s1 = create();
      final s2 = create();
      notifications = 0;

      s2.emit('\x1b]2;background\x07');

      expect(notifications, 1);
      expect(mgr.activeSessionId, s1.id);
    });
  });
}
