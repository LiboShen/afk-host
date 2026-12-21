/// Terminal session manager — owns terminal sessions, decoupled from viewers.
///
/// Holds [TerminalSession]s as long-lived objects keyed by id. Views (the host
/// local terminal, the phone) are viewers that attach and detach; sessions
/// survive view switches and connection drops.
///
/// Each session's raw PTY output is captured into a bounded ring buffer so it
/// can be replayed to a reconnecting viewer (see `TerminalBridge`, which
/// forwards session bytes to the phone over the WebRTC data channels).
///
/// The manager is a [ChangeNotifier]: it notifies on session create/dispose,
/// active-session changes, session display metadata (OSC title/cwd), and
/// terminal turn-state changes so host-side views can follow the lifecycle.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:afk_shared/afk_shared.dart' show kTerminalHolderHost;
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'log_service.dart';
import 'terminal_service.dart';

/// Maximum ring-buffer size per session (512 KiB of recent output).
///
/// Bounds fresh-attach replay cost. Large kitty image transfers can evict
/// recent text or be only partially retained, so image recovery is best-effort.
const int _kRingBufferBytes = 512 * 1024;

/// A single chunk in the offset ring buffer.
class RingChunk {
  final int offset; // absolute byte offset of the first byte in this chunk
  final Uint8List data;

  const RingChunk(this.offset, this.data);

  int get length => data.length;
  int get endOffset => offset + length;
}

/// A bounded FIFO byte buffer of recent PTY output with absolute offsets.
///
/// Each chunk records the global [headOffset] at the time it was ingested.
/// The buffer exposes [baseOffset] (first retained byte) and [headOffset]
/// (next byte to be written) so the attach handshake can compute gaps.
class OffsetRingBuffer {
  final int maxBytes;
  final _queue = Queue<RingChunk>();
  int _bytes = 0;

  /// Absolute offset of the first byte still retained, or 0 if empty.
  int _baseOffset = 0;

  /// Monotonically increasing counter: offset of the next byte to be
  /// written. Equal to total bytes ever fed to this buffer.
  int _headOffset = 0;

  OffsetRingBuffer(this.maxBytes);

  /// Absolute offset of the first retained byte. 0 if the buffer is empty.
  int get baseOffset => _queue.isEmpty ? _headOffset : _baseOffset;

  /// Offset where the next byte will be written (total bytes fed).
  int get headOffset => _headOffset;

  /// True when no chunks are retained.
  bool get isEmpty => _queue.isEmpty;

  /// Append [chunk] at the current head, then advance. Evicts leading chunks
  /// that exceed the byte budget.
  void add(Uint8List chunk) {
    if (chunk.isEmpty) return;
    final entry = RingChunk(_headOffset, chunk);
    _queue.add(entry);
    _bytes += chunk.length;
    _headOffset += chunk.length;

    while (_bytes > maxBytes && _queue.length > 1) {
      final dropped = _queue.removeFirst();
      _bytes -= dropped.length;
      _baseOffset = dropped.endOffset;
    }
  }

  /// Concatenate all retained bytes into one sequence (best-effort replay for
  /// a full reset).
  Uint8List snapshot() {
    final out = BytesBuilder();
    for (final chunk in _queue) {
      out.add(chunk.data);
    }
    return out.toBytes();
  }

  /// Return all retained bytes with offset >= [fromOffset] as a single
  /// concatenated buffer. Returns an empty buffer if [fromOffset] is at or
  /// beyond head, or null if [fromOffset] predates the retained window
  /// (caller must fall back to reset).
  Uint8List? suffixFrom(int fromOffset) {
    if (fromOffset >= _headOffset) return Uint8List(0);
    if (fromOffset < baseOffset) return null; // expired

    final out = BytesBuilder();
    for (final chunk in _queue) {
      if (chunk.endOffset <= fromOffset) continue;
      if (chunk.offset >= fromOffset) {
        out.add(chunk.data);
      } else {
        // Partial overlap: take the tail of this chunk.
        final skip = fromOffset - chunk.offset;
        out.add(Uint8List.sublistView(chunk.data, skip));
      }
    }
    return out.toBytes();
  }

  void clear() {
    _queue.clear();
    _bytes = 0;
    _baseOffset = 0;
    _headOffset = 0;
  }
}

/// Owns all terminal sessions on the host.
class TerminalSessionManager extends ChangeNotifier {
  static final TerminalSessionManager shared = TerminalSessionManager._();
  TerminalSessionManager._();

  /// Isolated manager for tests (production code uses [shared]).
  @visibleForTesting
  TerminalSessionManager.forTesting();

  /// Test seam: when set, [createSession] builds sessions through this
  /// instead of spawning a real PTY-backed [TerminalSession].
  @visibleForTesting
  TerminalSession Function(String id)? sessionFactory;

  /// Ring-buffer capacity applied to sessions created after it is set.
  /// Overridable so eviction tests don't have to emit production-sized
  /// (multi-MiB) output.
  @visibleForTesting
  int ringBufferBytes = _kRingBufferBytes;

  final _uuid = const Uuid();
  final _sessions = <String, TerminalSession>{};
  final _ringBuffers = <String, OffsetRingBuffer>{};
  final _bufferSubs = <String, StreamSubscription<Uint8List>>{};

  /// Manager-lifetime ordinals for stable fallback labels (`Terminal 1`,
  /// `Terminal 2`, …). Assigned at creation and never reused or renumbered,
  /// so a session's label doesn't shift as other sessions come and go.
  final _ordinals = <String, int>{};
  int _nextOrdinal = 1;

  /// Stable 1-byte wire sid (0–255) ↔ session UUID. Owned by the manager so
  /// mappings survive bridge teardown/reconnect — a reconnecting viewer
  /// inherits the same sids. Allocated when the session is created, not when
  /// a phone first asks about it, so a session that so far exists only on the
  /// desktop is still addressable on the wire.
  final _sidToSession = <int, String>{};
  final _sessionToSid = <String, int>{};
  int _nextSid = 1;

  /// The session shown in the host's local terminal view.
  String? activeSessionId;

  /// Notified when a session is disposed (so bridges can tell the phone).
  /// Receives (sid, sessionId). Multiple bridges may subscribe.
  final _disposedListeners = <void Function(int sid, String sessionId)>[];

  /// Notified when a session joins the set (so bridges push an updated
  /// `terminal_list` to their clients). Deliberately narrower than the
  /// [ChangeNotifier] surface, which also fires for selection and title
  /// changes that the wire protocol has no reason to hear about.
  final _sessionAddedListeners = <void Function()>[];

  /// Notified when any session's holdership changes (so bridges push an
  /// updated `terminal_list` to their clients).
  final _holderListeners = <void Function()>[];

  /// Subscribe to session-disposed events. Returns an unsubscribe function.
  void Function() addDisposedListener(
    void Function(int sid, String sessionId) fn,
  ) {
    _disposedListeners.add(fn);
    return () => _disposedListeners.remove(fn);
  }

  /// Subscribe to session-set additions. Returns an unsubscribe function.
  void Function() addSessionAddedListener(void Function() fn) {
    _sessionAddedListeners.add(fn);
    return () => _sessionAddedListeners.remove(fn);
  }

  /// Subscribe to holdership changes. Returns an unsubscribe function.
  void Function() addHolderChangedListener(void Function() fn) {
    _holderListeners.add(fn);
    return () => _holderListeners.remove(fn);
  }

  // MARK: - Holdership (see design doc §Session Holdership)

  /// Set a session's holder, broadcasting the change to the host UI
  /// (ChangeNotifier) and to all bridges (holder listeners). No-op when
  /// nothing changes. Enforcement of the explicit-beats-implicit rule is the
  /// caller's job ([TerminalBridge] for grabs; the host UI is always
  /// explicit).
  void setHolder(
    String sessionId, {
    required String holder,
    required bool explicit,
  }) {
    final session = _sessions[sessionId];
    if (session == null) return;
    if (session.holder == holder && session.holderExplicit == explicit) {
      return;
    }
    session.holder = holder;
    session.holderExplicit = explicit;
    hlog(
      'Session $sessionId held by $holder '
      '(${explicit ? 'explicit' : 'implicit'})',
      source: 'TermMgr',
    );
    for (final fn in List.of(_holderListeners)) {
      fn();
    }
    notifyListeners();
  }

  /// The host takes control of a session by deliberate user action.
  void takeControlForHost(String sessionId) {
    setHolder(sessionId, holder: kTerminalHolderHost, explicit: true);
    _sessions[sessionId]?.applyHostViewSize();
  }

  /// Revert every session held by [deviceId] to the host's implicit
  /// fallback. Called when that client's bridge is torn down (disconnect).
  void releaseHolder(String deviceId) {
    for (final session in _sessions.values) {
      if (session.holder == deviceId) {
        setHolder(session.id, holder: kTerminalHolderHost, explicit: false);
      }
    }
  }

  /// All sessions, ordered by creation.
  List<TerminalSession> get sessions =>
      _sessions.values.toList(growable: false);

  /// The active session, if any.
  TerminalSession? get activeSession =>
      activeSessionId == null ? null : _sessions[activeSessionId];

  /// Get a session by id.
  TerminalSession? session(String id) => _sessions[id];

  /// Get a session by its 1-byte wire sid.
  TerminalSession? sessionBySid(int sid) {
    final id = _sidToSession[sid];
    return id == null ? null : _sessions[id];
  }

  /// Assign (or reuse) a stable 1-byte sid for a session id.
  int sidForSession(String sessionId) {
    final existing = _sessionToSid[sessionId];
    if (existing != null) return existing;
    final sid = _nextSid++;
    _sidToSession[sid] = sessionId;
    _sessionToSid[sessionId] = sid;
    return sid;
  }

  /// Look up the sid for a session id, if assigned.
  int? sidOf(String sessionId) => _sessionToSid[sessionId];

  /// All (sid, session) pairs, ordered by sid.
  List<(int, TerminalSession)> get sidSessions => _sidToSession.entries
      .where((e) => _sessions.containsKey(e.value))
      .map((e) => (e.key, _sessions[e.value]!))
      .toList(growable: false);

  /// Snapshot of recent output for a session (for reset replay).
  Uint8List? ringBufferSnapshot(String id) => _ringBuffers[id]?.snapshot();

  /// Absolute offset of the first retained byte, or 0 if empty.
  int baseOffset(String id) => _ringBuffers[id]?.baseOffset ?? 0;

  /// Total bytes ever written to this session's PTY.
  int headOffset(String id) => _ringBuffers[id]?.headOffset ?? 0;

  /// Bytes from [fromOffset] to head, or null if the offset expired.
  Uint8List? ringBufferSuffix(String id, int fromOffset) =>
      _ringBuffers[id]?.suffixFrom(fromOffset);

  /// The manager-lifetime ordinal backing [displayTitleFor]'s fallback
  /// label, or null for an unknown session.
  int? ordinalOf(String sessionId) => _ordinals[sessionId];

  /// Human-readable display title for a session: the trimmed OSC title when
  /// the program has set one, otherwise a stable `Terminal <n>` fallback.
  /// UI must use this instead of raw session ids — never expose UUIDs or
  /// wire sids in labels.
  String displayTitleFor(String sessionId) {
    final session = _sessions[sessionId];
    final ordinal = _ordinals[sessionId];
    final fallback = ordinal == null ? 'Terminal' : 'Terminal $ordinal';
    if (session == null || !session.hasOscTitle) return fallback;
    return session.title;
  }

  /// Create a new session. Starts the PTY immediately. Returns the session id.
  ///
  /// If [command] is null, runs the user's default login shell. Otherwise
  /// runs the given command string (e.g. "claude --resume").
  String createSession({String? command, int rows = 24, int cols = 80}) {
    final id = _uuid.v4();
    final session = sessionFactory?.call(id) ?? TerminalSession(id: id);
    _sessions[id] = session;
    _ordinals[id] = _nextOrdinal++;
    // Name the session on the wire at birth. A session created from the
    // desktop UI has no phone request to trigger allocation, and a session
    // without a sid is invisible to `terminal_list`.
    sidForSession(id);
    _ringBuffers[id] = OffsetRingBuffer(ringBufferBytes);

    // Capture PTY output into the ring buffer for reconnect replay.
    _bufferSubs[id] = session.output.listen((data) {
      _ringBuffers[id]?.add(data);
    });

    // When the PTY process exits, retire the session so all viewers stay in
    // sync (bridges push terminal_destroy to phones via the disposed listener).
    session.onExit = () => disposeSession(id);

    // Surface OSC title/cwd changes as a single manager update per change,
    // so session pickers (desktop sidebar, window chrome) stay current
    // without polling the emulator.
    session.onMetadataChanged = () => notifyListeners();
    session.onTurnStatusChanged = () => notifyListeners();

    // Reset the ring buffer right before starting the PTY so headOffset
    // starts from 0 for the new session.
    _ringBuffers[id]?.clear();

    session.start(rows: rows, cols: cols, command: command);

    // First created session becomes active by default.
    activeSessionId ??= id;

    hlog('Created session $id (${_sessions.length} total)', source: 'TermMgr');
    for (final fn in List.of(_sessionAddedListeners)) {
      fn();
    }
    notifyListeners();
    return id;
  }

  /// Set the active session (the one the host local view renders).
  ///
  /// This is the desktop's selection only — each phone keeps its own
  /// independent attach/active choice (see `TerminalBridge`).
  void setActive(String id) {
    final session = _sessions[id];
    if (session != null && activeSessionId != id) {
      activeSessionId = id;
      // Selecting a background session acknowledges its waiting dot. The
      // status callback observes the already-updated selection and supplies
      // the one manager notification needed for both changes.
      if (!session.acknowledgeWaitingNotification()) notifyListeners();
    }
  }

  /// Close and dispose a session (kills the PTY). Idempotent — a PTY-exit
  /// callback can race an explicit destroy from a viewer.
  void disposeSession(String id) {
    if (!_sessions.containsKey(id)) return;
    // Captured before removal so the desktop can fall back to a neighbour of
    // the retired session rather than jumping across the list.
    final order = _sessions.keys.toList(growable: false);
    final session = _sessions.remove(id)!;
    _bufferSubs.remove(id)?.cancel();
    _ringBuffers.remove(id);
    _ordinals.remove(id);
    session.dispose();

    // Remove stable sid mapping and notify listeners.
    final sid = _sessionToSid.remove(id);
    if (sid != null) {
      _sidToSession.remove(sid);
      for (final fn in _disposedListeners) {
        fn(sid, id);
      }
    }

    if (activeSessionId == id) {
      activeSessionId = _adjacentTo(order, id);
    }

    hlog(
      'Disposed session $id (${_sessions.length} remaining)',
      source: 'TermMgr',
    );
    notifyListeners();
  }

  /// The session that inherits the desktop selection when [removed] retires:
  /// the one after it in [order], else the one before, else none. [order] is
  /// the session list as it stood while [removed] was still in it.
  static String? _adjacentTo(List<String> order, String removed) {
    final index = order.indexOf(removed);
    if (index < 0) return null;
    if (index + 1 < order.length) return order[index + 1];
    if (index > 0) return order[index - 1];
    return null;
  }

  /// Dispose all sessions (on app teardown).
  void disposeAll() {
    for (final id in _sessions.keys.toList()) {
      disposeSession(id);
    }
  }
}
