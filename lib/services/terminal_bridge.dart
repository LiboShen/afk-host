/// Terminal bridge — relays terminal sessions between the host manager and a
/// connected phone over the WebRTC data channels.
///
/// Per connected client, forwards raw PTY bytes (`[sid][bytes]`) to the phone
/// on the `terminal` channel and writes incoming phone bytes back to the PTY.
/// On the `data` channel it handles `terminal_*` JSON control
/// (create/destroy/list/resize/attach/grab) with `reqId` replies. Input and
/// resize are honored only from a session's current holder, and `grab`
/// transfers holdership with host-side explicit-beats-implicit enforcement
/// (see design doc §Session Holdership).
///
/// Changes the phone did not ask for are pushed unsolicited: `terminal_list`
/// when a session joins the set or holdership moves, `terminal_destroy` when
/// one dies. This is what keeps a terminal started on the desktop from
/// needing a phone reconnect to appear.
///
/// Reconnect uses a client-driven offset-based attach: the client sends
/// `terminal_attach` with the next byte it expects; the host sends only the
/// missing suffix, or on reset replies, replays the retained journal, and
/// subscribes live output in one atomic step. Session metadata carries the
/// session UUID so a reused sid can never resume a different stream.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:afk_shared/afk_shared.dart';
import 'package:afk_terminal/afk_terminal.dart';
// ignore: implementation_imports
import 'package:flterm/src/widgets/terminal_view_binding.dart';
import 'log_service.dart';
import 'terminal_service.dart';
import 'terminal_session_manager.dart';

/// Sends a JSON control message to a specific client over the `data` channel.
typedef SendControlMessage = void Function(String message);

/// Sends a binary frame to a specific client over the `terminal` channel.
typedef SendTerminalFrame = void Function(Uint8List frame);

/// Per-client terminal bridge.
class TerminalBridge {
  final SendControlMessage sendControl;
  final SendTerminalFrame sendTerminalFrame;

  /// The connected client's device id — the value used in `holder` fields
  /// when this client holds a session.
  final String deviceId;

  /// Session manager backing this bridge (injectable for handshake tests).
  final TerminalSessionManager _manager;

  /// Active output subscriptions per session UUID (created after client
  /// attaches; not on terminal-open).
  final _outputSubs = <String, StreamSubscription<Uint8List>>{};

  /// Sessions that have completed the attach handshake (by sid).
  final _attachedSids = <int>{};

  /// Unsubscribe handles for manager listeners.
  void Function()? _unsubscribeDisposed;
  void Function()? _unsubscribeHolder;
  void Function()? _unsubscribeAdded;

  /// Set while the phone is owed a session list it has not been sent yet.
  bool _sessionsPushPending = false;

  /// True once [dispose] has run, so a queued push never writes to a channel
  /// belonging to a client that has already gone away.
  bool _disposed = false;

  TerminalBridge({
    required this.sendControl,
    required this.sendTerminalFrame,
    required this.deviceId,
    TerminalSessionManager? manager,
  }) : _manager = manager ?? TerminalSessionManager.shared {
    // Push unsolicited terminal_destroy when a session dies on the host
    // (e.g. PTY exit), so the phone stays in sync without asking.
    _unsubscribeDisposed = _manager.addDisposedListener((sid, sessionId) {
      _attachedSids.remove(sid);
      _detachSession(sessionId);
      sendControl(
        jsonEncode({
          'type': kTerminalDestroy,
          'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
          'data': {'sid': sid, 'ok': true},
        }),
      );
    });
    // Push an updated terminal_list whenever any session's holdership
    // changes, so every surface renders its held/dimmed state without
    // polling (design doc §Session Holdership).
    _unsubscribeHolder = _manager.addHolderChangedListener(notifySessions);
    // Push an updated terminal_list whenever a session joins the set, so a
    // terminal started on the desktop reaches an already-connected phone
    // without a reconnect or a manual refresh.
    _unsubscribeAdded = _manager.addSessionAddedListener(_scheduleSessionsPush);
  }

  /// Note that the phone's session list is stale and send it once this turn
  /// settles.
  ///
  /// A single action can add a session and move its holdership — the bridge's
  /// own `terminal_create` handling does both, synchronously, while a reply
  /// is still owed. Deferring to a microtask lets those collapse into one
  /// list: any [notifySessions] that runs first satisfies the debt, so the
  /// phone reconciles a new session once rather than building a mirror it
  /// immediately replaces.
  void _scheduleSessionsPush() {
    if (_sessionsPushPending) return;
    _sessionsPushPending = true;
    scheduleMicrotask(() {
      if (_disposed || !_sessionsPushPending) return;
      notifySessions();
    });
  }

  /// Session metadata entry as sent in `terminal_list` messages.
  Map<String, dynamic> _sessionJson(int sid, TerminalSession s) => {
    'sid': sid,
    'sessionId': s.id,
    'title': s.title,
    'baseOffset': _manager.baseOffset(s.id),
    'headOffset': _manager.headOffset(s.id),
    'holder': s.holder,
    'holderExplicit': s.holderExplicit,
  };

  // MARK: - Reconnect notification (no bytes yet)

  /// Push the session list (with offsets) when the terminal channel opens.
  /// The host sends no bytes until the client explicitly attaches via
  /// `terminal_attach`. This eliminates the cross-channel unknown-sid race.
  void notifySessions() {
    // Whatever prompted this call, the phone is about to hold the current
    // list — any push queued behind it would be a duplicate.
    _sessionsPushPending = false;

    final pairs = _manager.sidSessions;
    if (pairs.isEmpty) return;

    final sessionsJson = <Map<String, dynamic>>[
      for (final (sid, s) in pairs) _sessionJson(sid, s),
    ];
    sendControl(
      jsonEncode({
        'type': kTerminalList,
        'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        'data': {'sessions': sessionsJson},
      }),
    );
    hlog(
      'Terminal: notified ${pairs.length} session(s), waiting for attach',
      source: 'TermBridge',
    );
  }

  // MARK: - Terminal channel (binary)

  /// Called when the phone sends raw bytes on the `terminal` channel.
  /// Frame format: [sid:1][bytes...].
  void onTerminalBytes(Uint8List frame) {
    if (frame.isEmpty) return;
    final sid = frame[0];
    final bytes = Uint8List.sublistView(frame, 1);
    final session = _manager.sessionBySid(sid);
    if (session == null) {
      hlog('Terminal: unknown sid $sid', source: 'TermBridge');
      return;
    }
    // Only the holder sends input. The client gates itself (non-holder
    // surfaces are silent), so a byte from a non-holder indicates a stale
    // or misbehaving client; drop it rather than interleave it into a
    // session someone else is using.
    if (session.holder != deviceId) {
      hlog(
        'Terminal: dropped ${bytes.length} byte(s) for sid $sid from '
        'non-holder $deviceId (holder ${session.holder})',
        source: 'TermBridge',
      );
      return;
    }
    // The phone already UTF-8 encoded terminal input. Preserve those bytes
    // rather than decoding and re-encoding them at an arbitrary frame edge.
    session.writeBytes(bytes);
  }

  /// Start forwarding a session's PTY output to the phone.
  void _attachSession(String sessionId, int sid) {
    if (_outputSubs.containsKey(sessionId)) return; // already attached
    final session = _manager.session(sessionId);
    if (session == null) return;

    _attachedSids.add(sid);
    _outputSubs[sessionId] = session.output.listen((data) {
      // Frame: [sid][bytes]
      final frame = BytesBuilder()
        ..addByte(sid)
        ..add(data);
      sendTerminalFrame(frame.toBytes());
    });
  }

  /// Stop forwarding a session's output to the phone.
  void _detachSession(String sessionId) {
    _outputSubs.remove(sessionId)?.cancel();
  }

  // MARK: - Client-driven attach

  /// Checkpoint the authoritative emulator, independently of retained history.
  /// Attach waits for the journal to catch up with parsing, so these modes
  /// describe exactly the reply's head offset.
  TerminalMouseState _mouseState(TerminalSession session) {
    final state = captureTerminalMouseState(
      // ignore: invalid_use_of_internal_member
      (session.controller as TerminalViewBinding).terminal,
      session.processedOutputOffset,
    );
    hlog(
      'Terminal: ${session.id} mouse checkpoint at ${state.offset}: '
      'tracking=${state.trackingMode} encoding=${state.encodingMode} '
      'flags=${state.enabledModes}',
      source: 'TermBridge',
    );
    return state;
  }

  /// Handle a `terminal_attach` request: compute the gap between the
  /// client's [nextOffset] and the journal, send only the missing suffix
  /// (or reset: replay the full retained journal), then subscribe to live
  /// output.
  void _onTerminalAttach(int reqId, Map<String, dynamic> data) {
    final rawSid = data['sid'] as int?;
    final nextOffset = (data['nextOffset'] as num?)?.toInt() ?? 0;

    final session = rawSid == null ? null : _manager.sessionBySid(rawSid);
    if (session == null || rawSid == null) {
      _sendReply(kTerminalAttach, reqId, {
        'sid': rawSid,
        'status': 'reset',
        'reason': 'unknown_session',
      });
      return;
    }
    final sid = rawSid;

    final baseOffset = _manager.baseOffset(session.id);
    final headOffset = _manager.headOffset(session.id);

    if (session.processedOutputOffset > headOffset) {
      // Async broadcast listeners never receive events added before listening.
      // Wait until all parsed bytes are journaled before replying or subscribing.
      // Cancel existing live delivery so pending bytes arrive only via replay.
      _detachSession(session.id);
      scheduleMicrotask(() {
        if (!_disposed) _onTerminalAttach(reqId, data);
      });
      // A subscription delivers one queued event per microtask. Recheck each
      // turn: the manager's next delivery is queued before the next retry, so
      // every retry advances through the finite backlog without polling timers.
      return;
    }

    if (nextOffset == headOffset) {
      // Client is up to date — nothing to send.
      _attachSession(session.id, sid);
      _sendReply(kTerminalAttach, reqId, {
        'sid': sid,
        'sessionId': session.id,
        'status': 'up_to_date',
        'mouseState': _mouseState(session).toJson(),
        'baseOffset': baseOffset,
        'headOffset': headOffset,
      });
      hlog(
        'Terminal: sid $sid up-to-date (offset $nextOffset)',
        source: 'TermBridge',
      );
      return;
    }

    if (nextOffset > headOffset) {
      // Client claims an offset beyond reality (host restart, session
      // replacement): its state describes a different stream.
      _resetAndReplay(reqId, sid, session, 'offset_beyond_head');
      return;
    }

    // nextOffset < headOffset — client may be within the journal.
    final suffix = _manager.ringBufferSuffix(session.id, nextOffset);
    if (suffix == null) {
      // Offset expired (predates the journal window).
      _resetAndReplay(reqId, sid, session, 'offset_expired');
      return;
    }

    // Send the missing suffix, then subscribe to live output.
    _sendReply(kTerminalAttach, reqId, {
      'sid': sid,
      'sessionId': session.id,
      'status': 'gap',
      'mouseState': _mouseState(session).toJson(),
      'startOffset': nextOffset,
      'endOffset': headOffset,
      'baseOffset': baseOffset,
      'headOffset': headOffset,
    });

    if (suffix.isNotEmpty) {
      final frame = BytesBuilder()
        ..addByte(sid)
        ..add(suffix);
      sendTerminalFrame(frame.toBytes());
    }

    _attachSession(session.id, sid);
    hlog(
      'Terminal: sid $sid gap ${suffix.length} byte(s) '
      '($nextOffset → $headOffset)',
      source: 'TermBridge',
    );
  }

  /// Reset recovery in one atomic step: send the reset reply, replay the
  /// full retained journal as one binary frame, then subscribe to live
  /// output. Running synchronously guarantees retained bytes precede live
  /// bytes on the wire; the client resolves cross-channel arrival order by
  /// buffering terminal bytes while its attach is pending. The client sends
  /// no follow-up attach, so reset completes in a single round trip.
  void _resetAndReplay(
    int reqId,
    int sid,
    TerminalSession session,
    String reason,
  ) {
    final baseOffset = _manager.baseOffset(session.id);
    final headOffset = _manager.headOffset(session.id);

    _sendReply(kTerminalAttach, reqId, {
      'sid': sid,
      'sessionId': session.id,
      'status': 'reset',
      'mouseState': _mouseState(session).toJson(),
      'reason': reason,
      'baseOffset': baseOffset,
      'headOffset': headOffset,
    });

    final snapshot = _manager.ringBufferSnapshot(session.id);
    if (snapshot != null && snapshot.isNotEmpty) {
      final frame = BytesBuilder()
        ..addByte(sid)
        ..add(snapshot);
      sendTerminalFrame(frame.toBytes());
    }

    _attachSession(session.id, sid);
    hlog(
      'Terminal: sid $sid reset ($reason), replayed '
      '${snapshot?.length ?? 0} byte(s) [$baseOffset, $headOffset)',
      source: 'TermBridge',
    );
  }

  // MARK: - Control channel (JSON)

  /// Handle a `terminal_*` control message. Returns true if handled.
  bool handleControl(Map<String, dynamic> json) {
    final type = json['type'] as String?;
    if (type == null || !type.startsWith('terminal_')) return false;

    final data = json['data'] as Map<String, dynamic>? ?? const {};
    final reqId = data[kFieldReqId] as int?;

    switch (type) {
      case kTerminalCreate:
        final command = data['command'] as String?;
        final cols = (data['cols'] as num?)?.toInt() ?? 80;
        final rows = (data['rows'] as num?)?.toInt() ?? 24;
        final sessionId = _manager.createSession(
          command: command,
          rows: rows,
          cols: cols,
        );
        final sid = _manager.sidForSession(sessionId);
        final session = _manager.session(sessionId);
        _attachSession(sessionId, sid);
        // Reply before taking holdership. Both the reply and the holder
        // change announce the session, and the requester must learn about it
        // from the reply: a phone that meets a new sid in a session list
        // builds a mirror for it, which the reply then tears down and
        // rebuilds, discarding any bytes buffered for the attach that first
        // mirror had in flight. The reply states the holdership the next
        // line establishes.
        _sendReply(kTerminalCreate, reqId, {
          'sid': sid,
          'sessionId': sessionId,
          'title': session?.title ?? 'Terminal',
          'holder': deviceId,
          'holderExplicit': true,
        });
        // The creating device starts as the session's holder: creating is a
        // deliberate act, so the holdership is explicit.
        _manager.setHolder(sessionId, holder: deviceId, explicit: true);
        return true;

      case kTerminalDestroy:
        final sid = data['sid'] as int?;
        final session = sid == null ? null : _manager.sessionBySid(sid);
        if (session != null) {
          _detachSession(session.id);
          _manager.disposeSession(session.id);
        }
        _sendReply(kTerminalDestroy, reqId, {'sid': sid, 'ok': true});
        return true;

      case kTerminalList:
        final sessions = <Map<String, dynamic>>[
          for (final (sid, s) in _manager.sidSessions) _sessionJson(sid, s),
        ];
        _sendReply(kTerminalList, reqId, {'sessions': sessions});
        return true;

      case kTerminalAttach:
        if (reqId != null) _onTerminalAttach(reqId, data);
        return true;

      case kTerminalResize:
        final sid = data['sid'] as int?;
        final cols = (data['cols'] as num?)?.toInt() ?? 80;
        final rows = (data['rows'] as num?)?.toInt() ?? 24;
        final session = sid == null ? null : _manager.sessionBySid(sid);
        // The PTY size belongs to the holder; a resize from anyone else is
        // stale layout noise (e.g. a dimmed phone rotating) and is dropped.
        if (session != null && session.holder == deviceId) {
          session.resize(rows, cols);
        }
        // Fire-and-forget; no reply.
        return true;

      case kTerminalGrab:
        _onTerminalGrab(reqId, data);
        return true;

      default:
        return false;
    }
  }

  /// Handle a `terminal_grab` request: transfer holdership to this client.
  /// The host enforces explicit-beats-implicit — an implicit auto-take is
  /// honored only while the session sits with the host's implicit fallback;
  /// an explicit tap displaces anyone.
  void _onTerminalGrab(int? reqId, Map<String, dynamic> data) {
    final sid = data['sid'] as int?;
    final explicit = data['explicit'] == true;
    final session = sid == null ? null : _manager.sessionBySid(sid);

    if (session == null) {
      _sendReply(kTerminalGrab, reqId, {'sid': sid, 'ok': false});
      return;
    }

    final alreadyHolder = session.holder == deviceId;
    final hostImplicit =
        session.holder == kTerminalHolderHost && !session.holderExplicit;
    if (!explicit && !alreadyHolder && !hostImplicit) {
      _sendReply(kTerminalGrab, reqId, {
        'sid': sid,
        'ok': false,
        'holder': session.holder,
        'holderExplicit': session.holderExplicit,
      });
      return;
    }

    _manager.setHolder(session.id, holder: deviceId, explicit: explicit);
    _sendReply(kTerminalGrab, reqId, {
      'sid': sid,
      'ok': true,
      'holder': deviceId,
      'holderExplicit': explicit,
    });
  }

  void _sendReply(String type, int? reqId, Map<String, dynamic> data) {
    sendControl(
      jsonEncode({
        'type': type,
        'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        'data': {kFieldReqId: ?reqId, ...data},
      }),
    );
  }

  /// Tear down: stop all forwarding for this client. Does not dispose sessions
  /// (the manager owns them; they survive viewer detach), but holdership
  /// reverts to the host's implicit fallback so it never sits with a
  /// disconnected client.
  void dispose() {
    _disposed = true;
    _unsubscribeDisposed?.call();
    _unsubscribeHolder?.call();
    _unsubscribeAdded?.call();
    for (final sub in _outputSubs.values) {
      sub.cancel();
    }
    _outputSubs.clear();
    _attachedSids.clear();
    _manager.releaseHolder(deviceId);
  }
}
