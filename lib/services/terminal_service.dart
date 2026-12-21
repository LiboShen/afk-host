/// One terminal session: a PTY paired with a flterm emulator core.
///
/// Bridges a cross-platform pseudo-terminal ([Pty] from `flutter_pty`) with
/// a terminal emulator ([TerminalController] from `flterm`, Ghostty's VT
/// engine via libghostty):
///
/// - PTY stdout → emulator core (rendered by any viewer)
/// - emulator onOutput (keystrokes/paste/escape replies) → PTY
/// - emulator onResize (cols×rows) → PTY resize (SIGWINCH / ConPTY)
/// - emulator onTitleChanged (OSC 0/2) → session title
/// - emulator onPwdChanged (OSC 7/9/1337) → session cwd
/// - raw OSC 9;4 / OSC 133 output → terminal turn status
///
/// Title and cwd are display metadata for session pickers (desktop sidebar,
/// window chrome); changes fire [onMetadataChanged]. Turn-state and waiting
/// notification changes fire [onTurnStatusChanged]. Both let the manager
/// notify UI listeners without sessions knowing about widgets.
///
/// The session is owned by [TerminalSessionManager], not by any view. Views
/// (host local terminal, phone) are viewers that attach and detach; the PTY
/// keeps running across view switches and disconnects.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:afk_shared/afk_shared.dart' show kTerminalHolderHost;
import 'package:afk_terminal/afk_terminal.dart';
import 'package:flterm/flterm.dart';
// ignore: implementation_imports
import 'package:flterm/src/widgets/terminal_view_binding.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_pty/flutter_pty.dart';

import 'log_service.dart';
import 'terminal_image_decoder.dart';
import 'terminal_output_batcher.dart';
import 'terminal_resize_debouncer.dart';
import 'terminal_turn_status_parser.dart';

/// A PTY + emulator core pair, owned by the session manager.
class TerminalSession {
  /// Stable identifier assigned by the manager. Used as the `sid` on the wire.
  final String id;

  /// The emulator core. Render this with flterm's `TerminalView`.
  final TerminalController controller;

  Pty? _pty;
  StreamSubscription<Uint8List>? _outputSub;
  late final ResizeDebouncer _resizeDebouncer;
  late final TerminalOutputBatcher _outputBatcher;
  late final TerminalTurnStatusParser _turnStatusParser;
  TerminalTurnState _previousTurnState = TerminalTurnState.unknown;
  bool _hasWaitingNotification = false;
  bool _processingPtyOutput = false;
  int _processedOutputOffset = 0;
  bool _disposed = false;

  /// Broadcast stream of raw PTY output bytes.
  ///
  /// The manager subscribes to ring-buffer output for reconnect replay; the
  /// per-client `TerminalBridge` subscribes to forward bytes to the phone.
  /// The emulator core is also fed from the same PTY output internally.
  final _outputController = StreamController<Uint8List>.broadcast();

  /// Current session title (OSC 0/2), trimmed. Used as the session label
  /// by viewers. Starts at the placeholder 'Terminal' until the program
  /// sets one (see [hasOscTitle]).
  String title;

  /// Whether [title] came from an OSC 0/2 sequence rather than the initial
  /// placeholder. Lets UI fall back to a stable label (e.g. `Terminal 1`)
  /// until the program names its session.
  bool get hasOscTitle => _hasOscTitle;
  bool _hasOscTitle = false;

  /// Current working directory reported by the shell (OSC 7/9/1337),
  /// decoded to a plain filesystem path. Null when the shell hasn't
  /// reported one (or cleared it).
  String? get cwd => _cwd;
  String? _cwd;

  /// The shell process's actual working directory, for shells that do not
  /// report one. Null when unknown or unsupported on this platform.
  Future<String?> processWorkingDirectory() async {
    final pid = _pty?.pid;
    if (pid == null) return null;
    try {
      if (Platform.isLinux) {
        return Link('/proc/$pid/cwd').resolveSymbolicLinksSync();
      }
      if (!Platform.isMacOS) return null;
      final result = await Process.run('lsof', [
        '-a',
        '-p',
        '$pid',
        '-d',
        'cwd',
        '-Fn',
      ]);
      for (final line in '${result.stdout}'.split('\n')) {
        if (line.startsWith('n/')) return line.substring(1);
      }
    } catch (_) {}
    return null;
  }

  /// Called when display metadata — the OSC title or [cwd] — changes.
  /// The manager wires this to notify UI listeners; sessions stay
  /// decoupled from widgets.
  void Function()? onMetadataChanged;

  /// Best terminal-native indication of whether the program is working or
  /// ready for input. Unsupported sessions remain [TerminalTurnState.unknown].
  TerminalTurnState get turnState => _turnStatusParser.state;

  /// Whether a `running → waiting` transition has not yet been acknowledged.
  /// This presentation latch is separate from [turnState], so the dot can
  /// survive later terminal output until the user returns to the session.
  bool get hasWaitingNotification => _hasWaitingNotification;

  /// Called when [turnState] or [hasWaitingNotification] changes.
  void Function()? onTurnStatusChanged;

  /// Current holder of this session: [kTerminalHolderHost] or a client
  /// deviceId. The holder is the only surface that renders live, sends
  /// input, resizes the PTY, and whose emulator answers in-band queries.
  /// Mutated only through [TerminalSessionManager.setHolder] so changes are
  /// broadcast to all viewers. See design doc §Session Holdership.
  String holder = kTerminalHolderHost;

  /// Whether the current holdership came from a deliberate user action
  /// (take-control tap/click) rather than a fallback (host default,
  /// revert-on-disconnect). Implicit auto-takes may only displace an
  /// implicit host holdership.
  bool holderExplicit = false;

  /// Last grid size reported by the host's local view layout, retained even
  /// while a client holds the session so the host can re-impose its size on
  /// take-control.
  int? _hostViewCols;
  int? _hostViewRows;

  /// Called when the PTY process exits (all output flushed). The manager
  /// wires this to dispose the session so viewers stay in sync.
  void Function()? onExit;

  /// AFK's version, reported to programs as TERM_PROGRAM_VERSION and in the
  /// XTVERSION reply. Set once at startup.
  static String appVersion = '';

  /// Where OSC 52 clipboard writes go: the host's own clipboard, the same
  /// one AFK's terminal paste reads and tools like `pbcopy` write.
  /// Replaceable in tests.
  static void Function(String text) clipboardWriter = (text) =>
      unawaited(Clipboard.setData(ClipboardData(text: text)));

  /// Largest OSC 52 write accepted, in bytes of text.
  static const maxClipboardBytes = 1024 * 1024;

  /// Handles an OSC 52 write from a program in this terminal. Only the host's
  /// emulator registers this, so each write lands once however many phones
  /// mirror the session. Reads (`OSC 52 ; c ; ?`) have no handler and are
  /// never answered. Empty writes do not clear the clipboard.
  @visibleForTesting
  static ClipboardWriteResult handleClipboardWrite(ClipboardWrite write) {
    if (write.location != ClipboardLocation.standard) {
      return ClipboardWriteResult.denied;
    }
    final text = write.contents
        .where((c) => c.mime.startsWith('text/plain'))
        .firstOrNull;
    if (text == null || text.data.isEmpty) return ClipboardWriteResult.denied;
    if (text.data.length > maxClipboardBytes) {
      return ClipboardWriteResult.denied;
    }
    clipboardWriter(utf8.decode(text.data, allowMalformed: true));
    return ClipboardWriteResult.success;
  }

  TerminalSession({required this.id, this.title = 'Terminal'})
    : controller = TerminalController() {
    installAfkTerminalIdentity(
      // flterm exposes the emulator only through its view binding.
      // ignore: invalid_use_of_internal_member
      (controller as TerminalViewBinding).terminal,
      appVersion,
    );
    controller.onClipboardWrite = handleClipboardWrite;
    // TerminalController installs flterm's decoder on first construction;
    // replace it with the host's bounded cache before any PTY bytes arrive.
    TerminalImageDecoder.shared.install();
    _turnStatusParser = TerminalTurnStatusParser(
      onStateChanged: (next) {
        if (_previousTurnState == TerminalTurnState.running &&
            next == TerminalTurnState.waiting) {
          _hasWaitingNotification = true;
        }
        _previousTurnState = next;
        onTurnStatusChanged?.call();
      },
    );
    _outputBatcher = TerminalOutputBatcher(
      onFlush: _processPtyOutput,
      onReadAcknowledged: () => _pty?.ackRead(),
    );

    // Both local viewport changes and external (phone) resize commands flow
    // through this coalescer so that rapid resize storms (keyboard animation,
    // window drag, AnimatedSize) produce only the final PTY resize.
    _resizeDebouncer = ResizeDebouncer(
      onFlush: (rows, cols) {
        try {
          _pty?.resize(rows, cols);
        } catch (e) {
          hlog('[$id] PTY resize failed: $e', source: 'Terminal');
        }
      },
    );
    // Only the holder's emulator may write to the PTY — keystrokes from the
    // host window and the emulator's automatic query replies alike. While a
    // client holds the session the host surface is silent, so in-band
    // queries are answered exactly once (by the holder).
    controller.onOutput = (bytes) {
      if (holder == kTerminalHolderHost) writeBytes(bytes);
    };
    // The host view's layout drives the PTY size only while the host holds
    // the session; otherwise the grid is cached so take-control can
    // re-impose it.
    controller.onResize = (cols, rows) {
      _hostViewCols = cols;
      _hostViewRows = rows;
      if (holder == kTerminalHolderHost) {
        // Debouncer expects (rows, cols).
        _resizeDebouncer.enqueue(rows, cols);
      }
    };
    controller.onTitleChanged = () {
      // Prompt redraws often re-emit the same title; only a real change is
      // a metadata update.
      final t = controller.title.trim();
      if (t.isNotEmpty && t != title) {
        title = t;
        _hasOscTitle = true;
        onMetadataChanged?.call();
      }
    };
    controller.onPwdChanged = () {
      final next = _parseCwd(controller.pwd);
      if (next != _cwd) {
        _cwd = next;
        onMetadataChanged?.call();
      }
    };
  }

  /// Decode the raw emulator pwd value to a plain filesystem path.
  ///
  /// libghostty stores whatever bytes the shell emitted: OSC 7 reports a
  /// `file://host/path` URI (possibly percent-encoded), OSC 1337 (iTerm2)
  /// a bare path, and OSC 9;9 (ConEmu) a double-quoted path. Returns null
  /// when unset or empty.
  static String? _parseCwd(String raw) {
    if (raw.isEmpty) return null;
    final uri = Uri.tryParse(raw);
    var path = (uri != null && uri.scheme == 'file')
        ? Uri.decodeFull(uri.path)
        : raw;
    if (path.length >= 2 && path.startsWith('"') && path.endsWith('"')) {
      path = path.substring(1, path.length - 1);
    }
    return path.isEmpty ? null : path;
  }

  /// [cwd] shortened for compact display: the user's home directory
  /// collapses to `~`. Null when the shell hasn't reported a cwd.
  String? get displayCwd {
    final path = _cwd;
    if (path == null) return null;
    final home = _homeDirectory();
    final cmpPath = Platform.isWindows ? path.toLowerCase() : path;
    final cmpHome = Platform.isWindows ? home.toLowerCase() : home;
    if (cmpPath == cmpHome) return '~';
    final prefix = cmpHome.endsWith('/') ? cmpHome : '$cmpHome/';
    if (cmpPath.startsWith(prefix)) {
      return '~${path.substring(prefix.length - 1)}';
    }
    return path;
  }

  /// Raw PTY output stream. Subscribe for ring-buffering or remote mirroring.
  Stream<Uint8List> get output => _outputController.stream;

  /// Absolute PTY byte position already parsed by [controller].
  ///
  /// Advances synchronously, before the asynchronous output broadcast reaches
  /// the journal. Emulator-state checkpoints must use this, not journal head.
  int get processedOutputOffset => _processedOutputOffset;

  /// Spawn the shell (or [command]) in a PTY. Safe to call once.
  void start({int rows = 24, int cols = 80, String? command}) {
    if (_pty != null) return;

    final (executable, args) = command != null
        ? _commandFor(command)
        : _shellCommand();
    final env = _shellEnvironment();

    try {
      _pty = Pty.start(
        executable,
        arguments: args,
        environment: env,
        workingDirectory: _homeDirectory(),
        rows: rows,
        columns: cols,
        // The native Unix reader emits 1 KiB chunks. ACK mode lets the Dart
        // side pause that reader while a bounded batch is parsed and painted.
        ackRead: true,
      );
    } catch (e) {
      hlog('[$id] Failed to start PTY: $e', source: 'Terminal');
      controller.write(
        Uint8List.fromList(utf8.encode('Failed to start terminal: $e\r\n')),
      );
      // Let the manager dispose the dead session. Deferred so the creation
      // flow (map insert, create reply) completes before teardown runs.
      Future.microtask(() => onExit?.call());
      return;
    }

    hlog(
      '[$id] PTY started: $executable (pid=${_pty!.pid})',
      source: 'Terminal',
    );

    _outputSub = _pty!.output.listen(
      _onPtyOutput,
      onDone: () {
        // Output stream done = process exited. Flush the final coalesced bytes
        // before retiring the session so viewers see all process output.
        _outputBatcher.flushNow();
        if (!_disposed) {
          hlog('[$id] PTY exited', source: 'Terminal');
          onExit?.call();
        }
      },
      onError: (e) {
        hlog('[$id] PTY output error: $e', source: 'Terminal');
      },
    );
  }

  void _onPtyOutput(Uint8List data) {
    if (_disposed) return;
    _outputBatcher.add(data);
  }

  void _processPtyOutput(Uint8List data) {
    if (_disposed || data.isEmpty) return;
    // Observe lifecycle escapes without consuming them. One coalesced write
    // then replaces up to 64 native 1 KiB writes. The emulator still receives
    // the exact byte stream, including split UTF-8 and Kitty APC sequences,
    // but performs far fewer synchronous listener traversals.
    _turnStatusParser.add(data);
    _processingPtyOutput = true;
    try {
      controller.write(data);
      _processedOutputOffset += data.length;
    } finally {
      _processingPtyOutput = false;
    }
    // Broadcast the same batch to the journal and any attached clients.
    if (!_outputController.isClosed) _outputController.add(data);
  }

  /// Feed bytes through the production PTY-output path in PTY-less tests.
  @visibleForTesting
  void processPtyOutputForTesting(Uint8List data) => _processPtyOutput(data);

  /// Clear the latched waiting notification after the user attends to this
  /// session. Returns whether anything changed.
  bool acknowledgeWaitingNotification() {
    if (!_hasWaitingNotification) return false;
    _hasWaitingNotification = false;
    onTurnStatusChanged?.call();
    return true;
  }

  /// Write text to the PTY as if typed (quick-reply / paste / remote input).
  void write(String text) => writeBytes(Uint8List.fromList(utf8.encode(text)));

  /// Write already-encoded input directly to the PTY.
  void writeBytes(Uint8List bytes) {
    // Output produced outside controller.write is real user input. Device
    // query replies produced synchronously while ingesting PTY output must
    // not acknowledge a notification before the user sees it.
    if (!_processingPtyOutput) acknowledgeWaitingNotification();
    _pty?.write(bytes);
  }

  /// Resize the PTY from an external viewer's dimensions (phone / remote).
  /// Coalesced with local viewport resizes through the same debouncer.
  /// Callers must enforce holdership (see [TerminalBridge]).
  void resize(int rows, int cols) {
    _resizeDebouncer.enqueue(rows, cols);
  }

  /// The grid the host's local view last laid this session out at, or null
  /// while it has never been shown there. Lets the next session the desktop
  /// opens start its PTY at the size it will appear at.
  (int rows, int cols)? get hostViewGrid {
    final rows = _hostViewRows;
    final cols = _hostViewCols;
    return (rows == null || cols == null) ? null : (rows, cols);
  }

  /// Re-impose the host view's last laid-out grid on the PTY, immediately.
  /// Called when the host takes control: the take is the resize trigger.
  void applyHostViewSize() {
    final cols = _hostViewCols;
    final rows = _hostViewRows;
    if (cols == null || rows == null) return;
    _resizeDebouncer.enqueue(rows, cols);
    _resizeDebouncer.flushNow();
  }

  /// Start the shell in the user's home directory, like a fresh Terminal.app
  /// window. A GUI app's own cwd is `/` when launched from Finder/Dock, which
  /// is a useless place for an interactive shell.
  String _homeDirectory() {
    final home = Platform.isWindows
        ? Platform.environment['USERPROFILE']
        : Platform.environment['HOME'];
    return (home != null && home.isNotEmpty) ? home : Directory.current.path;
  }

  (String, List<String>) _shellCommand() {
    if (Platform.isWindows) {
      final ps = Platform.environment['PSModulePath'] != null;
      return ps ? ('powershell.exe', const ['-NoLogo']) : ('cmd.exe', const []);
    }
    final shell = Platform.environment['SHELL'] ?? '/bin/bash';
    return (shell, const ['-l']);
  }

  /// Parse a command string like "claude --resume" into executable + args.
  (String, List<String>) _commandFor(String command) {
    final parts = command
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.isEmpty) return _shellCommand();
    return (parts.first, parts.skip(1).toList());
  }

  Map<String, String> _shellEnvironment() =>
      shellEnvironment(Platform.environment, appVersion);

  /// The PTY environment: a useful subset of the host's so login shells,
  /// mise and nvm behave, and AFK's own terminal identity rather than that
  /// of whatever terminal the host app was started from.
  @visibleForTesting
  static Map<String, String> shellEnvironment(
    Map<String, String> host,
    String version,
  ) {
    final env = <String, String>{};
    for (final k in const [
      'PATH',
      'HOME',
      'USER',
      'LOGNAME',
      'LANG',
      'LC_ALL',
    ]) {
      final v = host[k];
      if (v != null && v.isNotEmpty) env[k] = v;
    }
    env.addAll(afkTerminalEnvironment(version));
    env['TERM'] = 'xterm-256color';
    return env;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _resizeDebouncer.dispose();
    _outputBatcher.dispose();
    _outputSub?.cancel();
    _outputSub = null;
    controller.dispose();
    _pty?.kill();
    _pty = null;
    _outputController.close();
  }
}
