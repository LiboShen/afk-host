/// The desktop window's shell — the sidebar plus whichever destination is
/// selected: the active session's terminal, or Settings.
///
/// This is a *viewer* of the [TerminalSession]s owned by
/// [TerminalSessionManager]. It creates a session only if none exists, and
/// never disposes sessions on view teardown — sessions outlive viewers. It
/// listens to the manager so it follows the session lifecycle: new sessions
/// appear in the sidebar, title/cwd changes re-label rows in place, and when
/// the displayed session ends it moves to an adjacent session or offers to
/// start a new one.
///
/// Settings is a destination inside this window rather than a separate one,
/// so the session list stays visible while you pair a device or change
/// preferences, and the window never changes shape underneath you.
///
/// The shell owns desktop selection and focus; the sidebar reports intent
/// and the manager owns session lifecycle. Phone selection and holdership
/// are untouched by anything here.
library;

import 'package:afk_shared/afk_shared.dart' show kTerminalHolderHost;
import 'package:flterm/flterm.dart';
import 'package:flutter/material.dart' hide Key;
import 'package:flutter/scheduler.dart';

import '../services/device_storage.dart';
import '../services/terminal_service.dart';
import '../services/terminal_session_manager.dart';
import 'lifecycle_prompts.dart';
import 'terminal_shortcuts.dart';
import 'terminal_sidebar.dart';

class HostTerminalView extends StatefulWidget {
  /// Session manager to view. Defaults to the process-wide manager;
  /// tests inject an isolated one.
  final TerminalSessionManager? manager;

  /// Builds the Settings destination. Supplied by the app root, which owns
  /// pairing and the services Settings needs. Null leaves this window with
  /// terminals only — the sidebar then shows no Settings row.
  final WidgetBuilder? settingsBuilder;

  /// Which destination is showing, shared with the app root so the menu bar
  /// can open Settings on a window that is already up. The shell keeps its
  /// own when none is supplied.
  final ValueNotifier<bool>? settingsOpen;

  const HostTerminalView({
    super.key,
    this.manager,
    this.settingsBuilder,
    this.settingsOpen,
  });

  @override
  State<HostTerminalView> createState() => _HostTerminalViewState();
}

class _HostTerminalViewState extends State<HostTerminalView> {
  static final _terminalTheme = TerminalTheme.dark().copyWith(fontSize: 12);

  /// Focus for the terminal grid itself (typing goes to the PTY).
  final _focusNode = FocusNode(debugLabel: 'HostTerminal');

  /// Root of this screen's focus subtree. Holds focus when the terminal
  /// cannot — no session, or a client holds the session — so the session
  /// shortcuts keep working instead of dispatching above this screen.
  final _rootFocusNode = FocusNode(
    debugLabel: 'HostTerminalRoot',
    skipTraversal: true,
  );

  late final TerminalSessionManager _manager;
  late final Map<ShortcutActivator, Intent> _shortcuts;

  /// Chords the grid claims on top of [_shortcuts]. Kept off the ancestor
  /// `Shortcuts` because they write to the PTY.
  late final Map<ShortcutActivator, Intent> _gridShortcuts;

  /// Owned only when the app root did not supply one.
  ValueNotifier<bool>? _ownedSettingsOpen;
  ValueNotifier<bool> get _settingsOpen =>
      widget.settingsOpen ?? (_ownedSettingsOpen ??= ValueNotifier(false));

  /// Whether Settings, rather than a terminal, is the current destination.
  /// Always false where the window was given no Settings destination.
  bool get _showSettings =>
      widget.settingsBuilder != null && _settingsOpen.value;

  bool _sidebarCollapsed = false;

  @override
  void initState() {
    super.initState();
    _manager = widget.manager ?? TerminalSessionManager.shared;
    _shortcuts = terminalSessionShortcuts();
    _gridShortcuts = {..._shortcuts, ...terminalLineEditingShortcuts()};
    // Use the active session, or create one if this is the first terminal.
    // Opening straight to Settings starts no shell: a window opened to change
    // a preference should not leave a process behind.
    if (!_showSettings && _manager.activeSession == null) {
      _manager.createSession(rows: 24, cols: 80);
    }
    _manager.addListener(_onSessionsChanged);
    _settingsOpen.addListener(_onDestinationChanged);
    _afterFrame(_ensureFocusInsideScreen);
  }

  void _onSessionsChanged() {
    if (!mounted) return;
    setState(() {});
    _afterFrame(_ensureFocusInsideScreen);
  }

  void _onDestinationChanged() {
    if (!mounted) return;
    setState(() {});
    _afterFrame(_ensureFocusInsideScreen);
  }

  @override
  void dispose() {
    // NOTE: intentionally do NOT dispose the sessions. They are owned by the
    // manager and survive view switches. Only release local view state.
    _manager.removeListener(_onSessionsChanged);
    _settingsOpen.removeListener(_onDestinationChanged);
    _ownedSettingsOpen?.dispose();
    _focusNode.dispose();
    _rootFocusNode.dispose();
    super.dispose();
  }

  /// The session the terminal pane renders.
  TerminalSession? get _session => _manager.activeSession;

  /// Whether the terminal grid may take focus. While a client holds the
  /// session the host surface is a passive monitor (see [_buildTerminalPane]),
  /// and while Settings is showing the grid is not in the tree at all.
  bool get _terminalFocusable {
    if (_showSettings) return false;
    final session = _session;
    return session != null && session.holder == kTerminalHolderHost;
  }

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: _shortcuts,
      child: Actions(
        actions: <Type, Action<Intent>>{
          NewTerminalIntent: CallbackAction<NewTerminalIntent>(
            onInvoke: (_) => _newSession(),
          ),
          ToggleSidebarIntent: CallbackAction<ToggleSidebarIntent>(
            onInvoke: (_) => _toggleSidebar(),
          ),
          NextSessionIntent: CallbackAction<NextSessionIntent>(
            onInvoke: (_) => _cycleSession(1),
          ),
          PreviousSessionIntent: CallbackAction<PreviousSessionIntent>(
            onInvoke: (_) => _cycleSession(-1),
          ),
          OpenSettingsIntent: CallbackAction<OpenSettingsIntent>(
            onInvoke: (_) => _openSettings(),
          ),
          // Only ever invoked from the grid, whose session is the active one.
          LineStartIntent: CallbackAction<LineStartIntent>(
            onInvoke: (_) => _sendControl(Key.a),
          ),
          LineEndIntent: CallbackAction<LineEndIntent>(
            onInvoke: (_) => _sendControl(Key.e),
          ),
          DeleteToLineStartIntent: CallbackAction<DeleteToLineStartIntent>(
            onInvoke: (_) => _sendControl(Key.u),
          ),
        },
        child: Focus(
          focusNode: _rootFocusNode,
          // One scope above every session's grid, so the glyph atlas is built
          // once and outlives the per-session views that come and go.
          child: TerminalScope(
            child: Container(
              color: const Color(0xFF000000),
              padding: const EdgeInsets.fromLTRB(
                0,
                24,
                0,
                0,
              ), // top room for title bar
              child: Row(
                children: [
                  TerminalSidebar(
                    manager: _manager,
                    collapsed: _sidebarCollapsed,
                    onToggleCollapsed: _toggleSidebar,
                    onNewSession: _newSession,
                    onSelectSession: _selectSession,
                    onEndSession: _confirmEndSession,
                    holderLabel: _holderLabel,
                    onOpenSettings: widget.settingsBuilder == null
                        ? null
                        : _openSettings,
                    settingsSelected: _showSettings,
                  ),
                  Expanded(
                    child: _showSettings
                        ? widget.settingsBuilder!(context)
                        : _buildTerminalPane(),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTerminalPane() {
    final session = _session;
    if (session == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'No terminal sessions',
              style: TextStyle(color: Colors.white54),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: _newSession,
              child: const Text('New Terminal'),
            ),
          ],
        ),
      );
    }

    // While a client holds the session the host surface is a passive,
    // dimmed monitor: input and focus are blocked, and clicking anywhere is
    // the take-control gesture (design doc §Session Holdership).
    final rented = session.holder != kTerminalHolderHost;

    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: rented,
          child: IgnorePointer(
            ignoring: rented,
            // Keyed per session so each one gets its own grid. Swapping only
            // the controller keeps the previous session's row count and its
            // already-painted rows: flterm sizes the emulator and invalidates
            // rows from *view* geometry, which does not change when the
            // controller does, so the incoming session would render into the
            // outgoing one's grid and leave its untouched rows on screen.
            child: Listener(
              onPointerDown: (_) => session.acknowledgeWaitingNotification(),
              child: TerminalView(
                key: ValueKey(session.id),
                controller: session.controller,
                autofocus: !rented,
                focusNode: _focusNode,
                theme: _terminalTheme,
                // Installed inside the emulator's own shortcut scope so these
                // chords are claimed before the key reaches the PTY.
                shortcuts: _gridShortcuts,
              ),
            ),
          ),
        ),
        if (rented)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _takeControl(session),
            child: ColoredBox(
              color: const Color(0xB3000000),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'In use on ${_holderLabel(session.holder)}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Click anywhere to take control',
                      style: TextStyle(color: Colors.white54, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  // MARK: - Session actions

  /// Create a session and select it on the desktop. The phone's own attach
  /// choice is untouched.
  void _newSession() {
    // Start the PTY at the grid this pane is already showing. Left at the
    // 24×80 default, the program would lay its first screen out at 80 columns
    // and reflow it once layout reports the real size a moment later. Nothing
    // to copy from before the first session — that pane has never been
    // measured either.
    final grid = _session?.hostViewGrid;
    final id = grid == null
        ? _manager.createSession()
        : _manager.createSession(rows: grid.$1, cols: grid.$2);
    _manager.setActive(id);
    _showTerminalDestination();
    _afterFrame(_focusTerminal);
  }

  /// Change only the desktop selection, then return focus to the terminal so
  /// typing never lands on a session the user is no longer looking at.
  void _selectSession(String id) {
    _manager.setActive(id);
    _showTerminalDestination();
    _afterFrame(_focusTerminal);
  }

  void _openSettings() {
    if (widget.settingsBuilder == null) return;
    _settingsOpen.value = true;
  }

  /// Any act of reaching for a session is also a way back out of Settings —
  /// which is why the sidebar needs no separate close affordance.
  void _showTerminalDestination() {
    _settingsOpen.value = false;
  }

  void _toggleSidebar() {
    setState(() => _sidebarCollapsed = !_sidebarCollapsed);
    _afterFrame(_ensureFocusInsideScreen);
  }

  /// Select the session [delta] positions from the active one, wrapping.
  /// A no-op below two sessions — but still an invoked action, so the chord
  /// never falls through to the PTY.
  void _cycleSession(int delta) {
    final ids = _manager.sessions.map((s) => s.id).toList(growable: false);
    if (ids.length < 2) {
      // Nothing to cycle between, but reaching for a session is still a way
      // back out of Settings.
      _showTerminalDestination();
      return;
    }
    final index = ids.indexOf(_manager.activeSessionId ?? '');
    if (index < 0) {
      _selectSession(ids.first);
      return;
    }
    _selectSession(ids[(index + delta) % ids.length]);
  }

  /// Ending a session kills its PTY and anything running under it, so it is
  /// always explicit and confirmed by name. Cancelling is side-effect free.
  Future<void> _confirmEndSession(String id) async {
    final confirmed = await showEndSessionConfirmation(
      context,
      sessionTitle: _manager.displayTitleFor(id),
    );
    if (!mounted) return;
    if (confirmed) {
      // Park focus on the screen root first. Closing the dialog restores
      // focus to whatever held it before — often this terminal — and ending
      // the session disposes its emulator synchronously, so a focus change
      // delivered before the rebuild would drive flterm into the controller
      // that just went away.
      _rootFocusNode.requestFocus();
      // Idempotent in the manager: the PTY may have exited while the dialog
      // was open.
      _manager.disposeSession(id);
      // Ending a session is also a choice of what to look at next, so focus
      // lands on the session that takes its place — as selecting a row does.
      // Without this the parked root focus looks settled and typing would go
      // nowhere until the user clicked the terminal.
      _afterFrame(_focusTerminal);
    }
    _afterFrame(_ensureFocusInsideScreen);
  }

  void _takeControl(TerminalSession session) {
    _manager.takeControlForHost(session.id);
    // Focus cannot move until the rebuild drops `ExcludeFocus`: requesting it
    // now walks ancestors, finds the grid still excluded, and is discarded —
    // leaving focus parked on the root, where the first keystroke goes
    // nowhere and macOS beeps.
    _afterFrame(_focusTerminal);
  }

  /// Send a control-modified key to the active session's PTY.
  ///
  /// Encoded as a key event rather than written as a raw byte so it follows
  /// whatever the running program negotiated: 0x01 for a plain shell, the
  /// Kitty form for a program that asked for it.
  void _sendControl(Key key) {
    _session?.controller.sendKey(key, mods: const Mods.ctrl());
  }

  // MARK: - Focus

  /// Put focus back on the terminal grid, unless a client holds the session
  /// (the grid is excluded from focus while rented).
  void _focusTerminal() {
    if (_terminalFocusable) _focusNode.requestFocus();
  }

  /// Keep focus somewhere inside this screen so the session shortcuts stay
  /// reachable. Leaves focus alone when the user has already put it on a
  /// sidebar control.
  void _ensureFocusInsideScreen() {
    final primary = FocusManager.instance.primaryFocus;
    final inside =
        primary != null &&
        (primary == _rootFocusNode ||
            primary.ancestors.contains(_rootFocusNode));
    // The terminal's node sits inside this screen but stops being a valid
    // holder the moment a client takes the session. `ExcludeFocus` drops it a
    // microtask later, so `inside` alone would read as settled and leave the
    // shortcuts stranded once the drop lands.
    final onExcludedTerminal = primary == _focusNode && !_terminalFocusable;
    // The root is a parking spot, never a place the user put focus. Holding it
    // once the grid can take focus again — a client released the session, or
    // handed it back — would read as settled and leave typing going nowhere.
    final onParkedRoot = primary == _rootFocusNode && _terminalFocusable;
    if (inside && !onExcludedTerminal && !onParkedRoot) return;
    if (_terminalFocusable) {
      _focusNode.requestFocus();
    } else {
      _rootFocusNode.requestFocus();
    }
  }

  /// Run [action] once the pending build has been laid out, so focus targets
  /// exist. Skipped if the screen went away in the meantime.
  void _afterFrame(VoidCallback action) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) action();
    });
  }

  /// Friendly name for the client device holding a session. Falls back to a
  /// generic phrase for a device that is connected but not (or no longer) in
  /// stored pairings.
  String _holderLabel(String holder) {
    for (final client in DeviceStorage.shared.getPairedClients()) {
      if (client.deviceId == holder) {
        final name = client.deviceName;
        if (name != null && name.isNotEmpty) return name;
      }
    }
    return 'a connected device';
  }
}
