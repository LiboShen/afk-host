/// Widget tests for the Phase 1 desktop terminal screen — the collapsible
/// session sidebar and the terminal pane it selects into.
///
/// Covers the empty / one / many / switch / new / end / collapsed / rented
/// states, the session shortcuts, and the invariant that a bound chord never
/// reaches the PTY while an unbound key still does.
///
/// It also carries the core's integration checks
/// (§Accessibility and focus): the layout at the window's smallest and
/// largest sizes, labels long enough to truncate, keyboard-only operation of
/// every sidebar control, and the invariant that input only ever reaches the
/// session the user is looking at.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:afk_host/services/terminal_service.dart';
import 'package:afk_host/services/terminal_session_manager.dart';
import 'package:afk_host/services/terminal_turn_status_parser.dart';
import 'package:afk_host/theme/app_theme.dart';
import 'package:afk_host/ui/terminal_sidebar.dart';
import 'package:afk_host/ui/terminal_view.dart';
import 'package:flterm/flterm.dart' show TerminalView;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// PTY-less session: `start` is a no-op, PTY writes are recorded, and tests
/// drive the real emulator core by writing raw OSC sequences into
/// [TerminalSession.controller] exactly as PTY output would.
class FakeTerminalSession extends TerminalSession {
  final _controller = StreamController<Uint8List>.broadcast(sync: true);
  final written = <Uint8List>[];

  /// Grid the PTY would have been started at. There is no PTY to ask, and
  /// the emulator is sized by layout rather than by `start`, so this is the
  /// only place the requested size survives.
  (int rows, int cols)? startedGrid;

  FakeTerminalSession({required super.id});

  @override
  Stream<Uint8List> get output => _controller.stream;

  @override
  void start({int rows = 24, int cols = 80, String? command}) {
    // No PTY in tests.
    startedGrid = (rows, cols);
  }

  @override
  void writeBytes(Uint8List bytes) {
    super.writeBytes(bytes);
    written.add(bytes);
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

  setUp(() {
    // Flutter defers idle-priority tasks while any animation runs, and under
    // fake async that deferral re-arms a zero-duration timer immediately —
    // so a pump that elapses time can never return. flterm queues exactly
    // such a task (idle scrollback compression) after terminal activity, and
    // Material transitions supply the animation. Run every queued task
    // instead; production keeps the real strategy.
    TestWidgetsFlutterBinding.ensureInitialized();
    SchedulerBinding.instance.schedulingStrategy =
        ({required int priority, required SchedulerBinding scheduler}) => true;

    mgr = TerminalSessionManager.forTesting();
    mgr.sessionFactory = (id) => FakeTerminalSession(id: id);
  });

  tearDown(() => mgr.disposeAll());

  /// Drain transitions, then the PTY resize debounce — layout arms a 150 ms
  /// trailing / 500 ms maximum timer that would otherwise outlive the test.
  Future<void> settle(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
  }

  /// Phase 1 targets the macOS terminal window, and both this screen and
  /// flterm read `defaultTargetPlatform` for their bindings. The variant (not
  /// a bare setUp) is what restores the override before flutter_test checks
  /// its debug invariants.
  void macTest(String description, WidgetTesterCallback body) => testWidgets(
    description,
    body,
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  /// Pump the terminal screen against the isolated manager. The screen
  /// auto-creates the first session, matching the Open Terminal flow.
  Future<void> pumpScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(body: HostTerminalView(manager: mgr)),
      ),
    );
    await settle(tester);
  }

  /// Stands in for the real Settings pane. This file tests where the window
  /// navigates, not what Settings contains.
  const settingsPaneLabel = 'settings pane';

  /// Pump the shell with a Settings destination, the way the app root wires
  /// it. Without [settingsOpen] the shell keeps its own.
  Future<void> pumpShellWithSettings(
    WidgetTester tester, {
    ValueNotifier<bool>? settingsOpen,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: HostTerminalView(
            manager: mgr,
            settingsOpen: settingsOpen,
            settingsBuilder: (_) => const Text(settingsPaneLabel),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  FakeTerminalSession sessionAt(int index) =>
      mgr.sessions[index] as FakeTerminalSession;

  /// Add [count] extra sessions beyond the auto-created first one, as a
  /// phone would through the bridge.
  void seed(int count) {
    for (var i = 0; i < count; i++) {
      mgr.createSession();
    }
  }

  double sidebarWidth(WidgetTester tester) =>
      tester.getSize(find.byType(TerminalSidebar)).width;

  /// Whether the sidebar row labelled [title] is marked selected for
  /// assistive technology.
  bool rowIsSelected(WidgetTester tester, String title) => tester
      .widgetList<Semantics>(
        find.ancestor(of: find.text(title), matching: find.byType(Semantics)),
      )
      .firstWhere((s) => s.properties.selected != null)
      .properties
      .selected!;

  /// Press [key] with the macOS command modifier (plus shift when asked).
  ///
  /// [physicalKey] is needed for logical keys that no key produces on its own
  /// — `}` is shift plus the bracket key, so the simulator cannot infer it.
  Future<void> pressCommand(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool shift = false,
    PhysicalKeyboardKey? physicalKey,
  }) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(key, physicalKey: physicalKey);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await settle(tester);
  }

  Future<void> openEndDialog(WidgetTester tester, String title) async {
    await tester.tap(find.byTooltip('Actions for $title'));
    await settle(tester);
    await tester.tap(find.text('End Session…'));
    await settle(tester);
  }

  /// Width of the terminal grid — whatever the sidebar leaves behind.
  double terminalWidth(WidgetTester tester) =>
      tester.getSize(find.byType(TerminalView)).width;

  /// The emulator's own row count: what the program running under it sees,
  /// and how many rows the grid draws.
  int emulatorRows(TerminalSession session) =>
      session.controller.scrollbar.visible;

  /// Fraction of the grid's pixels carrying ink. Reads the emulator's repaint
  /// boundary rather than the widget tree, because rows left over from a
  /// session that is no longer showing exist only on the canvas.
  Future<double> inkedFraction(WidgetTester tester) async {
    RenderRepaintBoundary? grid;
    void descend(RenderObject node) {
      if (grid != null) return;
      if (node is RenderRepaintBoundary) {
        grid = node;
        return;
      }
      node.visitChildren(descend);
    }

    descend(tester.renderObject(find.byType(TerminalView)));
    final image = await tester.runAsync(() => grid!.toImage());
    final data = await tester.runAsync(
      () => image!.toByteData(format: ui.ImageByteFormat.rawRgba),
    );
    image!.dispose();
    final pixels = data!.buffer.asUint8List();
    var inked = 0;
    for (var i = 0; i < pixels.length; i += 4) {
      if (pixels[i] > 60 || pixels[i + 1] > 60 || pixels[i + 2] > 60) inked++;
    }
    return inked / (pixels.length / 4);
  }

  void clearWrites(Iterable<FakeTerminalSession> sessions) {
    for (final session in sessions) {
      session.written.clear();
    }
  }

  /// Everything a session has sent to its PTY, as one byte string. Chords are
  /// asserted on bytes because bytes are all the shell ever sees.
  List<int> ptyBytes(FakeTerminalSession session) =>
      session.written.expand((chunk) => chunk).toList();

  /// Send one keystroke at whatever holds focus. Enter is used throughout
  /// because it reaches the PTY as a single byte, with none of the text-input
  /// plumbing a character key would need.
  Future<void> typeOneKey(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
  }

  /// The row tooltip carrying a session's full title, cwd, and holder. This
  /// is what makes truncation in the row itself acceptable, so it is asserted
  /// wherever a label is too long to render whole.
  Tooltip rowTooltip(WidgetTester tester, String label) =>
      tester.widget<Tooltip>(
        find
            .ancestor(of: find.text(label), matching: find.byType(Tooltip))
            .first,
      );

  /// The tooltip of whichever control currently has focus. Sidebar controls
  /// are identified by tooltip everywhere in this file, so this reads
  /// traversal in the same vocabulary as the pointer tests.
  String? focusedTooltip(WidgetTester tester) {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return null;
    String? message;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if (widget is Tooltip) {
        message = widget.message;
        return false;
      }
      return true;
    });
    return message;
  }

  /// Put focus on the sidebar's `+` button. Keyboard traversal has to start
  /// from a sidebar control rather than from the terminal, which keeps Tab
  /// for the shell.
  void focusNewTerminalButton(WidgetTester tester) {
    final iconContext = tester.element(
      find.descendant(
        of: find.byTooltip('New Terminal (⌘T)'),
        matching: find.byIcon(Icons.add),
      ),
    );
    Focus.of(iconContext).requestFocus();
  }

  /// Tab until the control with [tooltip] holds focus, failing the test if
  /// traversal never reaches it.
  Future<void> tabUntil(WidgetTester tester, String tooltip) async {
    for (var i = 0; i < 12; i++) {
      if (focusedTooltip(tester) == tooltip) return;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await settle(tester);
    }
    fail('focus traversal never reached “$tooltip”');
  }

  /// Visible ready-for-input dots. Selection no longer uses this icon.
  Finder waitingDots() => find.byWidgetPredicate(
    (widget) => widget is Icon && widget.semanticLabel == 'Waiting for input',
  );

  /// Whether an icon-only control is marked selected for assistive
  /// technology — how the collapsed rail says which destination you are on.
  bool iconIsSelected(WidgetTester tester, String tooltip) => tester
      .widgetList<Semantics>(
        find.ancestor(
          of: find.byTooltip(tooltip),
          matching: find.byType(Semantics),
        ),
      )
      .any((s) => s.properties.selected == true);

  /// Render at an exact logical window size for the duration of one test.
  void useWindowSize(WidgetTester tester, Size size) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
  }

  /// The macOS window's own minimum content size, mirrored from
  /// `TerminalWindowGeometry.minimumTerminalSize`. The desktop shell has to
  /// stay usable at exactly this size.
  const minimumWindow = Size(480, 320);
  const largeWindow = Size(1600, 1000);

  /// Labels chosen to overflow their row at any window size.
  const longTitle =
      'claude — refactoring the terminal session manager and its bridge';
  const longCwd = '/var/lib/afk/build/artifacts/host/lib/services/terminal';

  group('empty state', () {
    macTest('offers New Terminal and keeps the sidebar header', (tester) async {
      await pumpScreen(tester);
      mgr.disposeAll();
      await settle(tester);

      expect(mgr.sessions, isEmpty);
      expect(find.text('No terminal sessions'), findsOneWidget);
      expect(
        find.widgetWithText(OutlinedButton, 'New Terminal'),
        findsOneWidget,
      );
      // The sidebar stays put so `+` is still reachable.
      expect(find.text('Terminals'), findsOneWidget);
      expect(find.byTooltip('New Terminal (⌘T)'), findsOneWidget);

      await tester.tap(find.widgetWithText(OutlinedButton, 'New Terminal'));
      await settle(tester);

      expect(mgr.sessions, hasLength(1));
      expect(mgr.activeSessionId, mgr.sessions.single.id);
      expect(find.text('No terminal sessions'), findsNothing);
    });
  });

  group('session rows', () {
    macTest('one session renders with its fallback label and is active', (
      tester,
    ) async {
      await pumpScreen(tester);

      expect(mgr.sessions, hasLength(1));
      expect(find.text('Terminal 1'), findsOneWidget);
      expect(find.text('No terminal sessions'), findsNothing);
      expect(rowIsSelected(tester, 'Terminal 1'), isTrue);
    });

    macTest('many sessions each get a row, host- and phone-created alike', (
      tester,
    ) async {
      await pumpScreen(tester);
      // Sessions created outside the desktop UI (e.g. by a phone through the
      // bridge) are already in the manager, so they must be listed too.
      seed(2);
      await settle(tester);

      expect(find.text('Terminal 1'), findsOneWidget);
      expect(find.text('Terminal 2'), findsOneWidget);
      expect(find.text('Terminal 3'), findsOneWidget);
      // Exactly one row carries the active treatment.
      expect(rowIsSelected(tester, 'Terminal 1'), isTrue);
      expect(rowIsSelected(tester, 'Terminal 2'), isFalse);
      expect(rowIsSelected(tester, 'Terminal 3'), isFalse);
    });

    macTest('waiting dot is independent from desktop selection', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final first = sessionAt(0);
      final second = sessionAt(1);
      expect(first.turnState, TerminalTurnState.unknown);
      expect(second.turnState, TerminalTurnState.unknown);
      expect(waitingDots(), findsNothing);

      // Only a completed running turn latches the notification dot.
      second.emit('\x1b]9;4;0\x07');
      await settle(tester);
      expect(waitingDots(), findsNothing);
      second.emit('\x1b]9;4;3\x07');
      second.emit('\x1b]9;4;0\x07');
      await settle(tester);

      expect(second.turnState, TerminalTurnState.waiting);
      expect(second.hasWaitingNotification, isTrue);
      expect(waitingDots(), findsOneWidget);
      expect(rowIsSelected(tester, 'Terminal 1'), isTrue);
      expect(rowIsSelected(tester, 'Terminal 2'), isFalse);
      expect(
        rowTooltip(tester, 'Terminal 2').message,
        contains('Waiting for input'),
      );

      // Visiting a background session acknowledges its dot immediately.
      await tester.tap(find.text('Terminal 2'));
      await settle(tester);
      expect(waitingDots(), findsNothing);
      expect(rowIsSelected(tester, 'Terminal 2'), isTrue);

      // A completion already in view remains marked until real user input.
      second.emit('\x1b]9;4;3\x07');
      second.emit('\x1b]9;4;0\x07');
      await settle(tester);
      expect(waitingDots(), findsOneWidget);

      await tester.tap(find.byType(TerminalView));
      await settle(tester);
      expect(waitingDots(), findsNothing);

      second.emit('\x1b]9;4;3\x07\x1b]9;4;0\x07');
      await settle(tester);
      second.writeBytes(Uint8List.fromList(const [0x61]));
      await settle(tester);
      expect(waitingDots(), findsNothing);
    });

    macTest('title and cwd changes relabel the row without a new PTY', (
      tester,
    ) async {
      await pumpScreen(tester);
      final session = sessionAt(0);
      final controller = session.controller;

      session.emit('\x1b]2;claude\x07');
      session.emit('\x1b]7;file:///var/log\x07');
      await settle(tester);

      expect(find.text('claude'), findsOneWidget);
      expect(find.text('/var/log'), findsOneWidget);
      expect(find.text('Terminal 1'), findsNothing);
      // Same session object, same emulator core: nothing was recreated.
      expect(mgr.sessions.single, same(session));
      expect(session.controller, same(controller));
    });
  });

  group('switching', () {
    macTest('tapping a row changes only the desktop selection', (tester) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final first = sessionAt(0);
      final second = sessionAt(1);
      final firstSid = mgr.sidForSession(first.id);
      final secondSid = mgr.sidForSession(second.id);
      expect(mgr.activeSessionId, first.id);

      await tester.tap(find.text('Terminal 2'));
      await settle(tester);

      expect(mgr.activeSessionId, second.id);
      expect(rowIsSelected(tester, 'Terminal 2'), isTrue);
      // No PTY restart, no holdership change, no phone-facing sid churn.
      expect(mgr.sessions, hasLength(2));
      expect(mgr.session(first.id), same(first));
      expect(first.holder, 'host');
      expect(second.holder, 'host');
      expect(mgr.sidOf(first.id), firstSid);
      expect(mgr.sidOf(second.id), secondSid);
    });

    macTest('the session switched to is sized to the pane, not to its maker', (
      tester,
    ) async {
      await pumpScreen(tester);
      final paneRows = emulatorRows(sessionAt(0));
      // A session the phone opens starts at the protocol default, which is
      // nothing like this window.
      seed(1);
      await settle(tester);
      final second = sessionAt(1);
      expect(emulatorRows(second), isNot(paneRows));

      await tester.tap(find.text('Terminal 2'));
      await settle(tester);

      expect(emulatorRows(second), paneRows);
    });

    macTest('the session switched away from leaves no rows on screen', (
      tester,
    ) async {
      await pumpScreen(tester);
      // Past the bottom of the pane, so every row of the grid carries text.
      for (var i = 0; i < 60; i++) {
        sessionAt(0).emit('${'W' * 40}\r\n');
      }
      await settle(tester);
      expect(await inkedFraction(tester), greaterThan(0.2));

      await tester.tap(find.byTooltip('New Terminal (⌘T)'));
      await settle(tester);

      // A shell that has printed nothing draws nothing but its cursor.
      expect(await inkedFraction(tester), lessThan(0.01));
    });
  });

  group('new session', () {
    macTest('+ creates a session, selects it, and keeps the others', (
      tester,
    ) async {
      await pumpScreen(tester);
      final first = sessionAt(0);

      await tester.tap(find.byTooltip('New Terminal (⌘T)'));
      await settle(tester);

      expect(mgr.sessions, hasLength(2));
      expect(mgr.session(first.id), same(first));
      expect(mgr.activeSessionId, mgr.sessions.last.id);
      expect(mgr.activeSessionId, isNot(first.id));
      expect(find.text('Terminal 2'), findsOneWidget);
    });

    macTest('+ starts the PTY at the grid the pane is already showing', (
      tester,
    ) async {
      await pumpScreen(tester);
      final pane = sessionAt(0).hostViewGrid;
      // This window is nothing like the protocol default, so a session left
      // at the default would draw its first screen at the wrong width.
      expect(pane, isNot((24, 80)));

      await tester.tap(find.byTooltip('New Terminal (⌘T)'));
      await settle(tester);

      expect(sessionAt(1).startedGrid, pane);
    });

    macTest('the first session has no pane to copy and takes the default', (
      tester,
    ) async {
      await pumpScreen(tester);

      expect(sessionAt(0).startedGrid, (24, 80));
    });
  });

  group('end session', () {
    macTest('confirmation names the session and explains the cost', (
      tester,
    ) async {
      await pumpScreen(tester);
      sessionAt(0).emit('\x1b]2;dev server\x07');
      await settle(tester);

      await openEndDialog(tester, 'dev server');

      expect(find.text('End “dev server”?'), findsOneWidget);
      expect(
        find.textContaining('stops the shell and any commands or agents'),
        findsOneWidget,
      );
      expect(find.widgetWithText(TextButton, 'End Session'), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Cancel'), findsOneWidget);
    });

    macTest('cancelling is side-effect free', (tester) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final before = mgr.activeSessionId;

      await openEndDialog(tester, 'Terminal 1');
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await settle(tester);

      expect(mgr.sessions, hasLength(2));
      expect(mgr.activeSessionId, before);
      expect(find.text('Terminal 1'), findsOneWidget);
    });

    macTest('confirming disposes the session and selects its neighbour', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(2);
      await settle(tester);
      final first = sessionAt(0);
      final second = sessionAt(1);
      expect(mgr.activeSessionId, first.id);

      await openEndDialog(tester, 'Terminal 1');
      await tester.tap(find.widgetWithText(TextButton, 'End Session'));
      await settle(tester);

      expect(mgr.sessions, hasLength(2));
      expect(mgr.session(first.id), isNull);
      expect(mgr.activeSessionId, second.id);
      expect(find.text('Terminal 1'), findsNothing);
      expect(rowIsSelected(tester, 'Terminal 2'), isTrue);
    });

    macTest('ending the last session falls back to the empty state', (
      tester,
    ) async {
      await pumpScreen(tester);

      await openEndDialog(tester, 'Terminal 1');
      await tester.tap(find.widgetWithText(TextButton, 'End Session'));
      await settle(tester);

      expect(mgr.sessions, isEmpty);
      expect(mgr.activeSessionId, isNull);
      expect(find.text('No terminal sessions'), findsOneWidget);
    });
  });

  group('collapsed sidebar', () {
    macTest('collapses to a rail with a labelled way back', (tester) async {
      await pumpScreen(tester);
      expect(find.text('Terminal 1'), findsOneWidget);
      expect(sidebarWidth(tester), kTerminalSidebarWidth);

      await tester.tap(find.byTooltip('Hide Sidebar (⌘B)'));
      await settle(tester);

      expect(sidebarWidth(tester), kTerminalSidebarRailWidth);
      expect(find.text('Terminals'), findsNothing);
      expect(find.text('Terminal 1'), findsNothing);
      expect(find.byTooltip('Show Sidebar (⌘B)'), findsOneWidget);
      // Sessions are untouched by a chrome change.
      expect(mgr.sessions, hasLength(1));

      await tester.tap(find.byTooltip('Show Sidebar (⌘B)'));
      await settle(tester);

      expect(sidebarWidth(tester), kTerminalSidebarWidth);
      expect(find.text('Terminal 1'), findsOneWidget);
    });
  });

  group('rented session', () {
    macTest('blackout and take-control are unchanged; the row shows the holder '
        'passively', (tester) async {
      await pumpScreen(tester);
      final session = sessionAt(0);
      mgr.setHolder(session.id, holder: 'phone-device', explicit: true);
      await settle(tester);

      expect(find.text('In use on a connected device'), findsOneWidget);
      expect(find.text('Click anywhere to take control'), findsOneWidget);
      // Passive glyph only — the sidebar offers no way to grab the session.
      expect(find.byIcon(Icons.smartphone), findsOneWidget);

      await tester.tap(find.text('Click anywhere to take control'));
      await settle(tester);

      expect(session.holder, 'host');
      expect(session.holderExplicit, isTrue);
      expect(find.text('Click anywhere to take control'), findsNothing);
      expect(find.byIcon(Icons.smartphone), findsNothing);
    });

    macTest('taking control leaves the terminal ready to type', (tester) async {
      // Focus is parked on the screen root while a client holds the session,
      // and cannot move to the grid until the rebuild drops `ExcludeFocus`.
      // Without that, taking control looks done but the first keystroke goes
      // nowhere and the user has to click the grid to start typing.
      await pumpScreen(tester);
      final session = sessionAt(0);
      mgr.setHolder(session.id, holder: 'phone-device', explicit: true);
      await settle(tester);

      await tester.tap(find.text('Click anywhere to take control'));
      await settle(tester);
      clearWrites([session]);

      await typeOneKey(tester);

      expect(
        session.written,
        isNotEmpty,
        reason: 'typing must reach the PTY without a second click',
      );
    });

    macTest('a client hanging up leaves the terminal ready to type', (
      tester,
    ) async {
      // Same parked focus, reached the other way: the client disconnects and
      // the host silently gets the session back.
      await pumpScreen(tester);
      final session = sessionAt(0);
      mgr.setHolder(session.id, holder: 'phone-device', explicit: true);
      await settle(tester);

      mgr.releaseHolder('phone-device');
      await settle(tester);
      clearWrites([session]);

      await typeOneKey(tester);

      expect(session.written, isNotEmpty);
    });

    macTest('a rented row is selectable without taking control', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final second = sessionAt(1);
      mgr.setHolder(second.id, holder: 'phone-device', explicit: true);
      await settle(tester);

      await tester.tap(find.text('Terminal 2'));
      await settle(tester);

      expect(mgr.activeSessionId, second.id);
      expect(second.holder, 'phone-device');
      expect(find.text('Click anywhere to take control'), findsOneWidget);
    });
  });

  group('shortcuts', () {
    macTest('⌘T creates and selects a session', (tester) async {
      await pumpScreen(tester);

      await pressCommand(tester, LogicalKeyboardKey.keyT);

      expect(mgr.sessions, hasLength(2));
      expect(mgr.activeSessionId, mgr.sessions.last.id);
    });

    macTest('⌘B toggles the sidebar', (tester) async {
      await pumpScreen(tester);

      await pressCommand(tester, LogicalKeyboardKey.keyB);
      expect(sidebarWidth(tester), kTerminalSidebarRailWidth);

      await pressCommand(tester, LogicalKeyboardKey.keyB);
      expect(sidebarWidth(tester), kTerminalSidebarWidth);
    });

    macTest('⌘⇧] and ⌘⇧[ walk sessions and wrap', (tester) async {
      await pumpScreen(tester);
      seed(2);
      await settle(tester);
      final ids = mgr.sessions.map((s) => s.id).toList();

      await pressCommand(tester, LogicalKeyboardKey.bracketRight, shift: true);
      expect(mgr.activeSessionId, ids[1]);

      await pressCommand(tester, LogicalKeyboardKey.bracketRight, shift: true);
      expect(mgr.activeSessionId, ids[2]);

      await pressCommand(tester, LogicalKeyboardKey.bracketRight, shift: true);
      expect(mgr.activeSessionId, ids[0], reason: 'wraps forward');

      await pressCommand(tester, LogicalKeyboardKey.bracketLeft, shift: true);
      expect(mgr.activeSessionId, ids[2], reason: 'wraps backward');
    });

    macTest('the shifted-brace form of ⌘⇧] and ⌘⇧[ walks sessions too', (
      tester,
    ) async {
      // macOS derives the logical key from the shifted character, so the
      // chord can arrive as `}`/`{` rather than `]`/`[`. Both must bind.
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final ids = mgr.sessions.map((s) => s.id).toList();

      await pressCommand(
        tester,
        LogicalKeyboardKey.braceRight,
        shift: true,
        physicalKey: PhysicalKeyboardKey.bracketRight,
      );
      expect(mgr.activeSessionId, ids[1]);

      await pressCommand(
        tester,
        LogicalKeyboardKey.braceLeft,
        shift: true,
        physicalKey: PhysicalKeyboardKey.bracketLeft,
      );
      expect(mgr.activeSessionId, ids[0]);
    });

    macTest('bound chords never reach the PTY; other keys still do', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      for (final session in mgr.sessions) {
        (session as FakeTerminalSession).written.clear();
      }

      await pressCommand(tester, LogicalKeyboardKey.keyT);
      await pressCommand(tester, LogicalKeyboardKey.keyB);
      await pressCommand(tester, LogicalKeyboardKey.bracketRight, shift: true);
      await pressCommand(tester, LogicalKeyboardKey.bracketLeft, shift: true);
      await pressCommand(
        tester,
        LogicalKeyboardKey.braceRight,
        shift: true,
        physicalKey: PhysicalKeyboardKey.bracketRight,
      );
      await pressCommand(
        tester,
        LogicalKeyboardKey.braceLeft,
        shift: true,
        physicalKey: PhysicalKeyboardKey.bracketLeft,
      );

      for (final session in mgr.sessions) {
        expect(
          (session as FakeTerminalSession).written,
          isEmpty,
          reason: 'session shortcuts must not leak into the shell',
        );
      }

      final active = mgr.activeSession! as FakeTerminalSession;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);

      expect(
        active.written,
        isNotEmpty,
        reason: 'unbound keys must still reach the PTY',
      );
    });

    macTest('shortcuts work while a client holds the session', (tester) async {
      // The terminal grid is excluded from focus while rented, so this
      // exercises the ancestor Shortcuts path rather than the emulator's.
      await pumpScreen(tester);
      mgr.setHolder(sessionAt(0).id, holder: 'phone-device', explicit: true);
      await settle(tester);

      await pressCommand(tester, LogicalKeyboardKey.keyB);

      expect(sidebarWidth(tester), kTerminalSidebarRailWidth);
    });

    macTest('shortcuts work while focus is on a sidebar control', (
      tester,
    ) async {
      await pumpScreen(tester);
      final iconContext = tester.element(
        find.descendant(
          of: find.byTooltip('New Terminal (⌘T)'),
          matching: find.byIcon(Icons.add),
        ),
      );
      Focus.of(iconContext).requestFocus();
      await settle(tester);

      await pressCommand(tester, LogicalKeyboardKey.keyB);

      expect(sidebarWidth(tester), kTerminalSidebarRailWidth);
    });
  });

  group('terminal-owned macOS chords', () {
    macTest('⌘V pastes the clipboard into the PTY', (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          return {'text': 'paste-probe'};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await pumpScreen(tester);
      final active = sessionAt(0);
      clearWrites([active]);

      await pressCommand(tester, LogicalKeyboardKey.keyV);

      expect(utf8.decode(ptyBytes(active)), 'paste-probe');
    });

    // Command is not a terminal modifier, so these bytes exist only because
    // the grid names them. The values match Ghostty's own defaults
    // (`super+arrow_left=text:\x01`) and iTerm2's Natural Text Editing preset.
    macTest('⌘←, ⌘→ and ⌘⌫ reach the PTY as ^A, ^E and ^U', (tester) async {
      await pumpScreen(tester);
      final active = sessionAt(0);
      clearWrites([active]);

      await pressCommand(tester, LogicalKeyboardKey.arrowLeft);
      expect(ptyBytes(active), [0x01]);
      clearWrites([active]);

      await pressCommand(tester, LogicalKeyboardKey.arrowRight);
      expect(ptyBytes(active), [0x05]);
      clearWrites([active]);

      await pressCommand(tester, LogicalKeyboardKey.backspace);
      expect(ptyBytes(active), [0x15]);
    });

    macTest('the chords are the grid\'s, not the window\'s', (tester) async {
      // They write to the PTY, so they must not fire while the user is
      // reaching for a sidebar control — unlike the session shortcuts, which
      // work from anywhere in the window.
      await pumpScreen(tester);
      final active = sessionAt(0);
      focusNewTerminalButton(tester);
      await settle(tester);
      clearWrites([active]);

      await pressCommand(tester, LogicalKeyboardKey.arrowLeft);
      await pressCommand(tester, LogicalKeyboardKey.arrowRight);
      await pressCommand(tester, LogicalKeyboardKey.backspace);

      expect(ptyBytes(active), isEmpty);
    });

    macTest('a chord goes to the session the user is looking at', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      await tester.tap(find.text('Terminal 2'));
      await settle(tester);
      clearWrites(mgr.sessions.cast<FakeTerminalSession>());

      await pressCommand(tester, LogicalKeyboardKey.arrowLeft);

      expect(ptyBytes(sessionAt(1)), [0x01]);
      expect(ptyBytes(sessionAt(0)), isEmpty);
    });
  });

  group('settings destination', () {
    macTest('is absent where the window offers no Settings', (tester) async {
      await pumpScreen(tester);

      expect(find.text('Settings'), findsNothing);
    });

    macTest('opening Settings deselects every session row', (tester) async {
      await pumpShellWithSettings(tester);
      seed(2);
      await settle(tester);

      await tester.tap(find.text('Settings'));
      await settle(tester);

      expect(find.text(settingsPaneLabel), findsOneWidget);
      expect(rowIsSelected(tester, 'Settings'), isTrue);
      // The sidebar shows exactly one place, and it is not a session.
      for (final title in ['Terminal 1', 'Terminal 2', 'Terminal 3']) {
        expect(rowIsSelected(tester, title), isFalse);
      }
      // Sessions keep running behind it — this is a viewer change only.
      expect(mgr.sessions, hasLength(3));
    });

    macTest('selecting a session is the way back out', (tester) async {
      await pumpShellWithSettings(tester);
      seed(1);
      await settle(tester);
      await tester.tap(find.text('Settings'));
      await settle(tester);

      await tester.tap(find.text('Terminal 2'));
      await settle(tester);

      expect(find.text(settingsPaneLabel), findsNothing);
      expect(rowIsSelected(tester, 'Terminal 2'), isTrue);
      expect(rowIsSelected(tester, 'Settings'), isFalse);
      expect(mgr.activeSessionId, mgr.sessions[1].id);
    });

    macTest('⌘, opens Settings and ⌘T comes back with a new session', (
      tester,
    ) async {
      await pumpShellWithSettings(tester);

      await pressCommand(tester, LogicalKeyboardKey.comma);
      expect(find.text(settingsPaneLabel), findsOneWidget);

      await pressCommand(tester, LogicalKeyboardKey.keyT);

      expect(find.text(settingsPaneLabel), findsNothing);
      expect(mgr.sessions, hasLength(2));
      expect(mgr.activeSessionId, mgr.sessions.last.id);
    });

    macTest('opening straight to Settings starts no shell', (tester) async {
      // Changing a preference from the menu bar should not leave a process
      // behind, so the window skips its first-session bootstrap.
      await pumpShellWithSettings(
        tester,
        settingsOpen: ValueNotifier<bool>(true),
      );

      expect(mgr.sessions, isEmpty);
      expect(find.text(settingsPaneLabel), findsOneWidget);
    });

    macTest('the app root can open Settings on a window already up', (
      tester,
    ) async {
      final settingsOpen = ValueNotifier<bool>(false);
      await pumpShellWithSettings(tester, settingsOpen: settingsOpen);
      expect(find.text(settingsPaneLabel), findsNothing);

      // What the menu bar's Settings item does through the app root.
      settingsOpen.value = true;
      await settle(tester);

      expect(find.text(settingsPaneLabel), findsOneWidget);
    });

    macTest('the collapsed rail keeps Settings reachable', (tester) async {
      await pumpShellWithSettings(tester);

      await pressCommand(tester, LogicalKeyboardKey.keyB);
      expect(sidebarWidth(tester), kTerminalSidebarRailWidth);

      await tester.tap(find.byTooltip('Settings (⌘,)'));
      await settle(tester);

      expect(find.text(settingsPaneLabel), findsOneWidget);
    });
  });

  group('window sizes', () {
    macTest('the smallest window still leaves the terminal a usable pane', (
      tester,
    ) async {
      useWindowSize(tester, minimumWindow);
      await pumpScreen(tester);

      // The split is the sidebar's fixed width against everything else, and
      // no part of the chrome overflows to get there.
      expect(sidebarWidth(tester), kTerminalSidebarWidth);
      expect(
        terminalWidth(tester),
        minimumWindow.width - kTerminalSidebarWidth,
      );
      expect(find.text('Terminal 1'), findsOneWidget);
    });

    macTest('collapsing at the smallest window hands the width back', (
      tester,
    ) async {
      useWindowSize(tester, minimumWindow);
      await pumpScreen(tester);

      await pressCommand(tester, LogicalKeyboardKey.keyB);

      // The narrow-window answer is to collapse rather than to squeeze the
      // terminal, so collapsing has to be worth the trip.
      expect(sidebarWidth(tester), kTerminalSidebarRailWidth);
      expect(
        terminalWidth(tester),
        minimumWindow.width - kTerminalSidebarRailWidth,
      );
    });

    macTest('the empty state fits the smallest window', (tester) async {
      useWindowSize(tester, minimumWindow);
      await pumpScreen(tester);
      mgr.disposeAll();
      await settle(tester);

      expect(find.text('No terminal sessions'), findsOneWidget);
      expect(
        find.widgetWithText(OutlinedButton, 'New Terminal'),
        findsOneWidget,
      );
    });

    macTest('a large window gives every extra pixel to the terminal', (
      tester,
    ) async {
      useWindowSize(tester, largeWindow);
      await pumpScreen(tester);

      expect(sidebarWidth(tester), kTerminalSidebarWidth);
      expect(terminalWidth(tester), largeWindow.width - kTerminalSidebarWidth);
    });
  });

  group('long labels', () {
    macTest('a long title truncates in the row but stays available in full', (
      tester,
    ) async {
      await pumpScreen(tester);
      sessionAt(0).emit('\x1b]2;$longTitle\x07');
      await settle(tester);

      final label = tester.widget<Text>(find.text(longTitle));
      expect(label.maxLines, 1);
      expect(label.overflow, TextOverflow.ellipsis);
      // Truncating is only acceptable because the whole value is still one
      // hover — or one semantic read — away.
      expect(rowTooltip(tester, longTitle).message, contains(longTitle));
    });

    macTest('a long cwd truncates in the row but stays available in full', (
      tester,
    ) async {
      await pumpScreen(tester);
      sessionAt(0).emit('\x1b]7;file://$longCwd\x07');
      await settle(tester);

      final label = tester.widget<Text>(find.text(longCwd));
      expect(label.maxLines, 1);
      expect(label.overflow, TextOverflow.ellipsis);
      expect(rowTooltip(tester, 'Terminal 1').message, contains(longCwd));
    });

    macTest('long labels never widen the sidebar at the smallest window', (
      tester,
    ) async {
      useWindowSize(tester, minimumWindow);
      await pumpScreen(tester);
      sessionAt(0).emit('\x1b]2;$longTitle\x07');
      sessionAt(0).emit('\x1b]7;file://$longCwd\x07');
      await settle(tester);

      // A label must never cost the terminal its width.
      expect(sidebarWidth(tester), kTerminalSidebarWidth);
      expect(
        terminalWidth(tester),
        minimumWindow.width - kTerminalSidebarWidth,
      );
    });

    macTest('a long title still names the session in its end confirmation', (
      tester,
    ) async {
      await pumpScreen(tester);
      sessionAt(0).emit('\x1b]2;$longTitle\x07');
      await settle(tester);

      await openEndDialog(tester, longTitle);

      expect(find.text('End “$longTitle”?'), findsOneWidget);
    });
  });

  group('input follows the selected session', () {
    macTest('typing after a tap reaches only the newly selected session', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final first = sessionAt(0);
      final second = sessionAt(1);

      await tester.tap(find.text('Terminal 2'));
      await settle(tester);
      clearWrites([first, second]);
      await typeOneKey(tester);

      expect(second.written, isNotEmpty);
      expect(
        first.written,
        isEmpty,
        reason: 'a deselected PTY must never be typed into',
      );
    });

    macTest('typing after ⌘⇧] reaches only the newly selected session', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final first = sessionAt(0);
      final second = sessionAt(1);

      await pressCommand(tester, LogicalKeyboardKey.bracketRight, shift: true);
      clearWrites([first, second]);
      await typeOneKey(tester);

      expect(mgr.activeSessionId, second.id);
      expect(second.written, isNotEmpty);
      expect(first.written, isEmpty);
    });

    macTest('typing after ending a session reaches only the survivor', (
      tester,
    ) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      final first = sessionAt(0);
      final second = sessionAt(1);

      await openEndDialog(tester, 'Terminal 1');
      await tester.tap(find.widgetWithText(TextButton, 'End Session'));
      await settle(tester);
      clearWrites([first, second]);
      await typeOneKey(tester);

      expect(mgr.activeSessionId, second.id);
      expect(second.written, isNotEmpty);
      expect(
        first.written,
        isEmpty,
        reason: 'the ended PTY is gone and must not receive the keystroke',
      );
    });

    macTest('no PTY is typed into while a client holds the session', (
      tester,
    ) async {
      await pumpScreen(tester);
      final session = sessionAt(0);
      mgr.setHolder(session.id, holder: 'phone-device', explicit: true);
      await settle(tester);
      clearWrites([session]);

      await typeOneKey(tester);

      expect(session.written, isEmpty);
    });

    macTest('Settings takes input away and a session row gives it back', (
      tester,
    ) async {
      await pumpShellWithSettings(tester);
      final session = sessionAt(0);

      await pressCommand(tester, LogicalKeyboardKey.comma);
      clearWrites([session]);
      await typeOneKey(tester);

      expect(
        session.written,
        isEmpty,
        reason: 'the terminal is not the destination on screen',
      );

      await tester.tap(find.text('Terminal 1'));
      await settle(tester);
      await typeOneKey(tester);

      expect(session.written, isNotEmpty);
    });
  });

  group('keyboard-only operation', () {
    macTest('Tab belongs to the shell rather than to focus traversal', (
      tester,
    ) async {
      // A terminal that spent Tab on traversal would break shell completion.
      // This is also why sidebar traversal has to start somewhere else.
      await pumpScreen(tester);
      final session = sessionAt(0);
      clearWrites([session]);
      final before = FocusManager.instance.primaryFocus;

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await settle(tester);

      expect(session.written, isNotEmpty);
      expect(FocusManager.instance.primaryFocus, same(before));
    });

    macTest('Tab reaches every sidebar control in reading order', (
      tester,
    ) async {
      await pumpShellWithSettings(tester);
      focusNewTerminalButton(tester);
      await settle(tester);

      final visited = <String?>[];
      for (var i = 0; i < 6; i++) {
        visited.add(focusedTooltip(tester));
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await settle(tester);
      }

      expect(
        visited,
        containsAll(<String>[
          'New Terminal (⌘T)',
          'Hide Sidebar (⌘B)',
          'Terminal 1',
          'Actions for Terminal 1',
          'Settings (⌘,)',
        ]),
      );
    });

    macTest('Enter selects the focused session row', (tester) async {
      await pumpScreen(tester);
      seed(1);
      await settle(tester);
      expect(mgr.activeSessionId, sessionAt(0).id);

      focusNewTerminalButton(tester);
      await settle(tester);
      await tabUntil(tester, 'Terminal 2');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);

      expect(mgr.activeSessionId, sessionAt(1).id);
    });

    macTest('End Session… is reachable and cancellable without a pointer', (
      tester,
    ) async {
      await pumpScreen(tester);
      focusNewTerminalButton(tester);
      await settle(tester);
      await tabUntil(tester, 'Actions for Terminal 1');

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await settle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);

      expect(find.text('End “Terminal 1”?'), findsOneWidget);

      // Escape is the keyboard's Cancel, and cancelling costs nothing.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);

      expect(find.text('End “Terminal 1”?'), findsNothing);
      expect(mgr.sessions, hasLength(1));
    });

    macTest('Enter on the end confirmation takes the safe answer', (
      tester,
    ) async {
      // The destructive button is never the one focus lands on, so a
      // reflexive Enter cannot end a session.
      await pumpScreen(tester);
      await openEndDialog(tester, 'Terminal 1');

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);

      expect(find.text('End “Terminal 1”?'), findsNothing);
      expect(mgr.sessions, hasLength(1));
    });
  });

  group('accessibility', () {
    macTest('every icon-only control carries a semantic label', (tester) async {
      final handle = tester.ensureSemantics();
      await pumpShellWithSettings(tester);

      // The tooltip adds the accelerator; the semantic label is the action
      // itself, so screen-reader users hear a verb rather than a chord.
      for (final label in [
        'New Terminal',
        'Hide Sidebar',
        'Actions for Terminal 1',
      ]) {
        expect(find.bySemanticsLabel(label), findsWidgets, reason: label);
      }

      await pressCommand(tester, LogicalKeyboardKey.keyB);
      expect(find.bySemanticsLabel('Show Sidebar'), findsWidgets);
      expect(find.bySemanticsLabel('Settings'), findsWidgets);

      handle.dispose();
    });

    macTest('a remotely held session is announced in words, not by glyph', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      await pumpScreen(tester);
      mgr.setHolder(sessionAt(0).id, holder: 'phone-device', explicit: true);
      await settle(tester);

      // The row reads as one node, so the holder arrives with the session it
      // belongs to rather than as a stray glyph beside it.
      const held = 'In use on a connected device';
      expect(find.bySemanticsLabel(RegExp('Terminal 1\n$held')), findsWidgets);
      expect(rowTooltip(tester, 'Terminal 1').message, contains(held));

      handle.dispose();
    });

    macTest('the collapsed rail still says which destination is selected', (
      tester,
    ) async {
      await pumpShellWithSettings(tester);
      await pressCommand(tester, LogicalKeyboardKey.keyB);
      expect(sidebarWidth(tester), kTerminalSidebarRailWidth);
      expect(
        iconIsSelected(tester, 'Settings (⌘,)'),
        isFalse,
        reason: 'a session is the destination',
      );

      await tester.tap(find.byTooltip('Settings (⌘,)'));
      await settle(tester);

      // Selection survives losing the label — the rail is not colour alone.
      expect(iconIsSelected(tester, 'Settings (⌘,)'), isTrue);
    });
  });
}
