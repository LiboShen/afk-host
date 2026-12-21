/// Handshake-level tests for TerminalBridge — the terminal_attach protocol
/// (up_to_date / gap / reset), reset journal replay ordering, live-output
/// subscription, mouse-mode checkpoints, and session identity in replies.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:afk_host/services/terminal_bridge.dart';
import 'package:afk_host/services/terminal_session_manager.dart';
import 'package:afk_host/services/terminal_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// PTY-less session: `start` is a no-op and output is emitted by the test
/// through a synchronous controller by default, so journal capture and bridge
/// forwarding are immediate. Async tests retain the production output stream.
class FakeTerminalSession extends TerminalSession {
  final _controller = StreamController<Uint8List>.broadcast(sync: true);
  final written = <Uint8List>[];
  final resizes = <(int, int)>[];
  final bool synchronousOutput;

  FakeTerminalSession({required super.id, this.synchronousOutput = true});

  @override
  Stream<Uint8List> get output =>
      synchronousOutput ? _controller.stream : super.output;

  @override
  void start({int rows = 24, int cols = 80, String? command}) {
    // No PTY in tests.
  }

  void emit(List<int> bytes) {
    final data = Uint8List.fromList(bytes);
    processPtyOutputForTesting(data);
    // In synchronous tests the base stream has no subscribers: only this
    // stream delivers bytes to the manager/bridge, once, after parsing.
    if (synchronousOutput) _controller.add(data);
  }

  @override
  void writeBytes(Uint8List bytes) {
    super.writeBytes(bytes);
    written.add(bytes);
  }

  @override
  void resize(int rows, int cols) => resizes.add((rows, cols));

  @override
  void dispose() {
    _controller.close();
    super.dispose();
  }
}

void main() {
  late TerminalSessionManager mgr;
  late List<String> control;
  late List<Uint8List> frames;
  late TerminalBridge bridge;

  setUp(() {
    mgr = TerminalSessionManager.forTesting();
    mgr.sessionFactory = (id) => FakeTerminalSession(id: id);
    control = [];
    frames = [];
    bridge = TerminalBridge(
      sendControl: control.add,
      sendTerminalFrame: frames.add,
      deviceId: 'device-a',
      manager: mgr,
    );
  });

  tearDown(() {
    bridge.dispose();
    mgr.disposeAll();
  });

  /// Create a session directly on the manager (not through the bridge, so
  /// the bridge has not subscribed to it yet). Returns (sid, session).
  (int, FakeTerminalSession) seedSession() {
    final id = mgr.createSession();
    final sid = mgr.sidForSession(id);
    return (sid, mgr.session(id)! as FakeTerminalSession);
  }

  /// The `data` payload of every control message of [type], in send order.
  List<Map<String, dynamic>> payloads(String type, {List<String>? from}) =>
      (from ?? control)
          .map((s) => jsonDecode(s) as Map<String, dynamic>)
          .where((m) => m['type'] == type)
          .map((m) => m['data'] as Map<String, dynamic>)
          .toList();

  /// The data payload of the most recent control message of [type].
  Map<String, dynamic> lastReply(String type) {
    final matching = payloads(type);
    expect(matching, isNotEmpty, reason: 'no $type control message sent');
    return matching.last;
  }

  /// Let the bridge's coalesced session-list push run.
  Future<void> drainPushes() => Future<void>.delayed(Duration.zero);

  void attach(int sid, int nextOffset, {int reqId = 1}) {
    bridge.handleControl({
      'type': 'terminal_attach',
      'data': {'reqId': reqId, 'sid': sid, 'nextOffset': nextOffset},
    });
  }

  group('terminal_attach up_to_date', () {
    test('sends no bytes and subscribes live output', () {
      final (sid, session) = seedSession();
      session.emit('hello'.codeUnits);

      attach(sid, 5);

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'up_to_date');
      expect(reply['sid'], sid);
      expect(reply['sessionId'], session.id);
      expect(reply['baseOffset'], 0);
      expect(reply['headOffset'], 5);
      expect(frames, isEmpty);

      session.emit('live'.codeUnits);
      expect(frames, hasLength(1));
      expect(frames.single[0], sid);
      expect(utf8.decode(frames.single.sublist(1)), 'live');
    });
  });

  group('terminal_attach gap', () {
    test('sends exactly the missing suffix, then live output', () {
      final (sid, session) = seedSession();
      session.emit('hello world'.codeUnits);

      attach(sid, 6);

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'gap');
      expect(reply['sessionId'], session.id);
      expect(reply['startOffset'], 6);
      expect(reply['endOffset'], 11);

      expect(frames, hasLength(1));
      expect(frames[0][0], sid);
      expect(utf8.decode(frames[0].sublist(1)), 'world');

      session.emit('!'.codeUnits);
      expect(frames, hasLength(2));
      expect(utf8.decode(frames[1].sublist(1)), '!');
    });
  });

  group('terminal_attach reset', () {
    test('offset_expired replays retained journal then live output', () {
      // Cap the ring below the emitted total so the oldest chunk is evicted
      // (production capacity is multi-MiB; the eviction math is what's
      // under test, not the constant).
      mgr.ringBufferBytes = 128 * 1024;
      final (sid, session) = seedSession();
      session.emit(List.filled(60000, 0x41)); // A — evicted
      session.emit(List.filled(60000, 0x42)); // B — retained
      session.emit(List.filled(60000, 0x43)); // C — retained
      expect(mgr.baseOffset(session.id), 60000);
      expect(mgr.headOffset(session.id), 180000);

      attach(sid, 0); // predates the retained window

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'reset');
      expect(reply['reason'], 'offset_expired');
      expect(reply['sessionId'], session.id);
      expect(reply['baseOffset'], 60000);
      expect(reply['headOffset'], 180000);

      // Full retained journal replayed as one frame: B then C.
      expect(frames, hasLength(1));
      expect(frames[0][0], sid);
      expect(frames[0].length, 1 + 120000);
      expect(frames[0][1], 0x42);
      expect(frames[0][120000], 0x43);

      // Live output continues after the replay.
      session.emit('after'.codeUnits);
      expect(frames, hasLength(2));
      expect(utf8.decode(frames[1].sublist(1)), 'after');
    });

    test('offset_beyond_head replays retained journal then live output', () {
      final (sid, session) = seedSession();
      session.emit('fresh start'.codeUnits);

      attach(sid, 84213); // stale mirror from a previous host run

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'reset');
      expect(reply['reason'], 'offset_beyond_head');
      expect(reply['sessionId'], session.id);
      expect(reply['baseOffset'], 0);
      expect(reply['headOffset'], 11);

      expect(frames, hasLength(1));
      expect(utf8.decode(frames[0].sublist(1)), 'fresh start');

      session.emit('!'.codeUnits);
      expect(frames, hasLength(2));
      expect(utf8.decode(frames[1].sublist(1)), '!');
    });

    test('empty journal resets without a replay frame but subscribes', () {
      final (sid, session) = seedSession();

      attach(sid, 42); // beyond head of an empty journal

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'reset');
      expect(reply['reason'], 'offset_beyond_head');
      expect(frames, isEmpty);

      session.emit('live'.codeUnits);
      expect(frames, hasLength(1));
    });

    test('unknown sid resets without bytes or subscription', () {
      final (sid, session) = seedSession();
      session.emit('data'.codeUnits);

      attach(99, 0);

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'reset');
      expect(reply['reason'], 'unknown_session');
      expect(reply.containsKey('mouseState'), isFalse);
      expect(frames, isEmpty);

      // The existing session was never attached — no live forwarding.
      session.emit('more'.codeUnits);
      expect(frames, isEmpty);
    });
  });

  group('terminal_attach mouseState', () {
    for (final (history, modes, tracking, encoding) in [
      ('\x1b[?1003h\x1b[?1002h\x1b[?1006h', [1002, 1003, 1006], 1002, 1006),
      ('\x1b[?1003h\x1b[?1002h\x1b[?1003l', [1002], 0, 0),
      ('\x1b[?1002h\x1b[?1006h\x1b[?1005h', [1002, 1005, 1006], 1002, 1005),
      ('\x1b[?1002h\x1b[?1016h\x1b[?1006h', [1002, 1006, 1016], 1002, 1006),
      ('\x1b[?1002h\x1b[?1006h\x1b[?1005l', [1002, 1006], 1002, 0),
    ]) {
      test('reset preserves effective state $modes → $tracking/$encoding', () {
        mgr.ringBufferBytes = 32;
        final (sid, session) = seedSession();
        session.emit(history.codeUnits);
        session.emit(List.filled(24, 0));
        session.emit(List.filled(24, 0));
        expect(mgr.baseOffset(session.id), greaterThan(history.length));
        final writtenBefore = session.written.length;
        attach(sid, 0);
        final reply = lastReply('terminal_attach');
        expect(reply['status'], 'reset');
        expect(reply['mouseState'], {
          'offset': session.processedOutputOffset,
          'enabledModes': modes,
          'trackingMode': tracking,
          'encodingMode': encoding,
        });
        expect(
          session.written.length,
          writtenBefore,
          reason: 'Native checkpoint probes must not send PTY input',
        );
        expect(frames.single.sublist(1), List.filled(24, 0));
      });
    }

    test('reset retains modes after startup instructions are evicted', () {
      mgr.ringBufferBytes = 32;
      final (sid, session) = seedSession();
      final startup = '\x1b[?1002h\x1b[?1006h'.codeUnits;
      session.emit(startup);
      session.emit(List.filled(24, 0x41));
      session.emit(List.filled(24, 0x42));
      final head = startup.length + 48;
      expect(mgr.baseOffset(session.id), startup.length + 24);
      expect(mgr.ringBufferSnapshot(session.id), List.filled(24, 0x42));

      attach(sid, 0);

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'reset');
      expect(reply['reason'], 'offset_expired');
      expect(reply['mouseState'], {
        'offset': head,
        'enabledModes': [1002, 1006],
        'trackingMode': 1002,
        'encodingMode': 1006,
      });
      expect(frames, hasLength(1));
      expect(frames.single.sublist(1), List.filled(24, 0x42));
    });

    for (final (tracking, encoding) in [
      (9, 1005),
      (1000, 1006),
      (1002, 1015),
      (1003, 1016),
    ]) {
      test('up_to_date reports tracking $tracking and encoding $encoding', () {
        final (sid, session) = seedSession();
        final bytes = '\x1b[?$tracking;${encoding}h'.codeUnits;
        session.emit(bytes);

        attach(sid, bytes.length);

        final reply = lastReply('terminal_attach');
        expect(reply['status'], 'up_to_date');
        expect(reply['mouseState'], {
          'offset': bytes.length,
          'enabledModes': [tracking, encoding],
          'trackingMode': tracking,
          'encodingMode': encoding,
        });
        expect(frames, isEmpty);
      });
    }

    test('gap includes current modes even when suffix omits their setup', () {
      final (sid, session) = seedSession();
      final startup = '\x1b[?1003h\x1b[?1016h'.codeUnits;
      session.emit(startup);
      session.emit(utf8.encode('héllo'));
      final head = startup.length + utf8.encode('héllo').length;

      attach(sid, startup.length);

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'gap');
      expect(reply['mouseState'], {
        'offset': head,
        'enabledModes': [1003, 1016],
        'trackingMode': 1003,
        'encodingMode': 1016,
      });
      expect(utf8.decode(frames.single.sublist(1)), 'héllo');
    });

    test('disabled modes yield an empty checkpoint on reset', () {
      final (sid, session) = seedSession();
      session.emit('\x1b[?1002h\x1b[?1006h'.codeUnits);
      session.emit('\x1b[?1002l\x1b[?1006l'.codeUnits);

      attach(sid, 999);

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'reset');
      expect(reply['reason'], 'offset_beyond_head');
      expect(reply['mouseState'], {
        'offset': mgr.headOffset(session.id),
        'enabledModes': <int>[],
        'trackingMode': 0,
        'encodingMode': 0,
      });
    });

    test('terminal reset clears modes; unrelated TUI modes are excluded', () {
      final (sid, session) = seedSession();
      session.emit('\x1b[?1000h\x1b[?1005h'.codeUnits);
      session.emit('\x1bc\x1b[?1004h\x1b[?1049hTUI'.codeUnits);
      final head = mgr.headOffset(session.id);

      attach(sid, head);

      expect(lastReply('terminal_attach')['mouseState'], {
        'offset': head,
        'enabledModes': <int>[],
        'trackingMode': 0,
        'encodingMode': 0,
      });
    });

    test('empty session still checkpoints disabled modes at zero', () {
      final (sid, _) = seedSession();
      attach(sid, 42);
      expect(lastReply('terminal_attach')['mouseState'], {
        'offset': 0,
        'enabledModes': <int>[],
        'trackingMode': 0,
        'encodingMode': 0,
      });
      expect(frames, isEmpty);
    });

    test(
      'async attach replays startup once and repeated attach does not duplicate',
      () async {
        mgr.sessionFactory = (id) =>
            FakeTerminalSession(id: id, synchronousOutput: false);
        final (sid, session) = seedSession();
        final startup = '\x1b[?1002h\x1b[?1006h'.codeUnits;
        session.emit(startup);
        expect(mgr.headOffset(session.id), 0);
        expect(session.processedOutputOffset, startup.length);

        attach(sid, 0, reqId: 17);
        expect(payloads('terminal_attach'), isEmpty);
        expect(frames, isEmpty);

        await drainPushes();
        final reply = lastReply('terminal_attach');
        expect(reply['reqId'], 17);
        expect(reply['status'], 'gap');
        expect(reply['startOffset'], 0);
        expect(reply['endOffset'], startup.length);
        expect(reply['headOffset'], startup.length);
        expect(reply['mouseState'], {
          'offset': startup.length,
          'enabledModes': [1002, 1006],
          'trackingMode': 1002,
          'encodingMode': 1006,
        });
        expect(mgr.headOffset(session.id), startup.length);
        expect(frames, hasLength(1));
        expect(frames.single[0], sid);
        expect(frames.single.sublist(1), startup);

        // Several queued events require multiple retries. Already subscribed
        // live output must not duplicate the suffix sent by the repeated attach.
        final disabled = utf8.encode('\x1b[?1002l\x1b[?1006lhé');
        session.emit(disabled.sublist(0, 8));
        session.emit(disabled.sublist(8, 16));
        session.emit(disabled.sublist(16));
        expect(mgr.headOffset(session.id), startup.length);
        attach(sid, startup.length, reqId: 18);
        expect(payloads('terminal_attach'), hasLength(1));
        expect(frames, hasLength(1));

        await drainPushes();
        final repeatedReply = lastReply('terminal_attach');
        final head = startup.length + disabled.length;
        expect(payloads('terminal_attach'), hasLength(2));
        expect(repeatedReply['reqId'], 18);
        expect(repeatedReply['status'], 'gap');
        expect(repeatedReply['startOffset'], startup.length);
        expect(repeatedReply['endOffset'], head);
        expect(repeatedReply['headOffset'], head);
        expect(repeatedReply['mouseState'], {
          'offset': head,
          'enabledModes': <int>[],
          'trackingMode': 0,
          'encodingMode': 0,
        });
        expect(mgr.headOffset(session.id), head);
        expect(frames, hasLength(2));
        expect(frames.last.sublist(1), disabled);

        attach(sid, head);
        expect(lastReply('terminal_attach')['status'], 'up_to_date');
        session.emit('live'.codeUnits);
        await drainPushes();
        expect(frames, hasLength(3));
        expect(utf8.decode(frames.last.sublist(1)), 'live');
      },
    );
  });

  group('async terminal_attach ordering', () {
    for (final status in ['gap', 'up_to_date', 'reset']) {
      test('$status waits for every queued journal event', () async {
        mgr.sessionFactory = (id) =>
            FakeTerminalSession(id: id, synchronousOutput: false);
        final (sid, session) = seedSession();
        final chunks = [
          '\x1b[?1002h'.codeUnits,
          'startup'.codeUnits,
          '\x1b[?1002l\x1b[?1006h'.codeUnits,
          utf8.encode('héllo'),
        ];
        final bytes = [for (final chunk in chunks) ...chunk];
        for (final chunk in chunks) {
          session.emit(chunk);
        }
        final nextOffset = switch (status) {
          'gap' => chunks.first.length,
          'up_to_date' => bytes.length,
          _ => bytes.length + 1,
        };

        attach(sid, nextOffset, reqId: 23);
        expect(payloads('terminal_attach'), isEmpty);
        expect(frames, isEmpty);

        await drainPushes();
        final reply = lastReply('terminal_attach');
        expect(payloads('terminal_attach'), hasLength(1));
        expect(reply['reqId'], 23);
        expect(reply['status'], status);
        expect(reply['headOffset'], bytes.length);
        expect(reply['mouseState'], {
          'offset': bytes.length,
          'enabledModes': [1006],
          'trackingMode': 0,
          'encodingMode': 1006,
        });
        if (status == 'up_to_date') {
          expect(frames, isEmpty);
        } else {
          expect(frames, hasLength(1));
          expect(frames.single[0], sid);
          expect(
            frames.single.sublist(1),
            status == 'gap' ? bytes.sublist(nextOffset) : bytes,
          );
        }

        final replayCount = frames.length;
        session.emit('live'.codeUnits);
        await drainPushes();
        expect(frames, hasLength(replayCount + 1));
        expect(utf8.decode(frames.last.sublist(1)), 'live');
      });
    }

    test('disposed bridge does not complete a deferred attach', () async {
      mgr.sessionFactory = (id) =>
          FakeTerminalSession(id: id, synchronousOutput: false);
      final (sid, session) = seedSession();
      session.emit('startup'.codeUnits);
      attach(sid, 0);
      bridge.dispose();

      await drainPushes();
      expect(payloads('terminal_attach'), isEmpty);
      expect(frames, isEmpty);
    });
  });

  group('session identity metadata', () {
    test('terminal_create reply carries sessionId', () {
      bridge.handleControl({
        'type': 'terminal_create',
        'data': {'reqId': 7, 'cols': 80, 'rows': 24},
      });

      final reply = lastReply('terminal_create');
      final sid = reply['sid'] as int;
      final session = mgr.sessionBySid(sid)!;
      expect(reply['sessionId'], session.id);
    });

    test('terminal_list reply carries sessionId and offsets', () {
      final (sid, session) = seedSession();
      session.emit('output'.codeUnits);

      bridge.handleControl({
        'type': 'terminal_list',
        'data': {'reqId': 3},
      });

      final reply = lastReply('terminal_list');
      final sessions = (reply['sessions'] as List).cast<Map<String, dynamic>>();
      expect(sessions, hasLength(1));
      expect(sessions[0]['sid'], sid);
      expect(sessions[0]['sessionId'], session.id);
      expect(sessions[0]['baseOffset'], 0);
      expect(sessions[0]['headOffset'], 6);
    });

    test('notifySessions push carries sessionId and offsets', () {
      final (sid, session) = seedSession();
      session.emit('xyz'.codeUnits);

      bridge.notifySessions();

      final push = lastReply('terminal_list');
      final sessions = (push['sessions'] as List).cast<Map<String, dynamic>>();
      expect(sessions.single['sid'], sid);
      expect(sessions.single['sessionId'], session.id);
      expect(sessions.single['headOffset'], 3);
    });
  });

  group('desktop-created session sync', () {
    test('createSession names the session on the wire', () {
      final id = mgr.createSession();

      // No phone ever asked about this session, yet it is addressable.
      expect(mgr.sidOf(id), isNotNull);
      expect(mgr.sessionBySid(mgr.sidOf(id)!)?.id, id);
      expect(mgr.sidSessions.map((p) => p.$2.id), contains(id));
    });

    test('pushes an unsolicited terminal_list to a connected phone', () async {
      final (sid, session) = seedSession();

      await drainPushes();

      final push = payloads('terminal_list').last;
      expect(push['reqId'], isNull, reason: 'a push carries no reqId');
      final entry = (push['sessions'] as List).single as Map<String, dynamic>;
      expect(entry['sid'], sid);
      expect(entry['sessionId'], session.id);
      expect(entry['holder'], 'host');
      expect(entry['holderExplicit'], false);
    });

    test('same-turn additions coalesce into one push', () async {
      final first = mgr.createSession();
      final second = mgr.createSession();

      await drainPushes();

      final pushes = payloads('terminal_list');
      expect(pushes, hasLength(1), reason: 'two additions, one list');
      final ids = (pushes.single['sessions'] as List)
          .map((s) => (s as Map)['sessionId'])
          .toList();
      expect(ids, containsAll(<String>[first, second]));
    });

    test('the phone attaches before any live bytes reach it', () async {
      final (sid, session) = seedSession();
      session.emit('printed before the phone knew'.codeUnits);

      await drainPushes();

      // The list announced the session, but output stays on the host until
      // the phone completes its offset attach.
      expect(payloads('terminal_list'), hasLength(1));
      expect(frames, isEmpty);

      attach(sid, 0);

      final reply = lastReply('terminal_attach');
      expect(reply['status'], 'gap');
      expect(reply['startOffset'], 0);
      expect(frames, hasLength(1));
      expect(
        utf8.decode(frames.single.sublist(1)),
        'printed before the phone knew',
      );

      // Live output follows only after the handshake.
      session.emit('!'.codeUnits);
      expect(frames, hasLength(2));
      expect(utf8.decode(frames[1].sublist(1)), '!');
    });

    test('output and desktop selection do not push a list', () async {
      final (_, first) = seedSession();
      final second = mgr.createSession();
      await drainPushes();
      final before = payloads('terminal_list').length;

      first.emit('lots of ordinary output'.codeUnits);
      mgr.setActive(second); // desktop-only selection, not shared state
      await drainPushes();

      expect(payloads('terminal_list'), hasLength(before));
    });

    test('additions reach every connected phone', () async {
      final otherControl = <String>[];
      final other = TerminalBridge(
        sendControl: otherControl.add,
        sendTerminalFrame: (_) {},
        deviceId: 'device-b',
        manager: mgr,
      );
      addTearDown(other.dispose);

      final (sid, _) = seedSession();
      await drainPushes();

      final entry =
          (payloads('terminal_list', from: otherControl).single['sessions']
                      as List)
                  .single
              as Map<String, dynamic>;
      expect(entry['sid'], sid);
    });

    test('a disposed bridge sends nothing for a pending addition', () async {
      mgr.createSession();
      bridge.dispose();

      await drainPushes();

      expect(payloads('terminal_list'), isEmpty);
    });

    test(
      'a phone-created session is replied to first, then listed once',
      () async {
        bridge.handleControl({
          'type': 'terminal_create',
          'data': {'reqId': 5},
        });
        final sid = lastReply('terminal_create')['sid'] as int;

        await drainPushes();

        // The reply builds the requester's mirror and the list only confirms
        // it. Reversed, the phone would build a mirror from the list and then
        // tear it down when the reply arrived. The session-added push
        // coalesces into the holder list, so exactly two messages go out.
        final types = control
            .map((s) => (jsonDecode(s) as Map<String, dynamic>)['type'])
            .toList();
        expect(types, ['terminal_create', 'terminal_list']);

        final entry =
            (payloads('terminal_list').single['sessions'] as List).single
                as Map<String, dynamic>;
        expect(entry['sid'], sid);
        expect(entry['holder'], 'device-a');
        expect(entry['holderExplicit'], true);
      },
    );
  });

  group('holdership', () {
    void grab(int sid, {required bool explicit, int reqId = 9}) {
      bridge.handleControl({
        'type': 'terminal_grab',
        'data': {'reqId': reqId, 'sid': sid, 'explicit': explicit},
      });
    }

    test('sessions start held by the host implicitly', () {
      final (sid, session) = seedSession();
      expect(session.holder, 'host');
      expect(session.holderExplicit, false);

      bridge.handleControl({
        'type': 'terminal_list',
        'data': {'reqId': 1},
      });
      final entry =
          (lastReply('terminal_list')['sessions'] as List).single
              as Map<String, dynamic>;
      expect(entry['holder'], 'host');
      expect(entry['holderExplicit'], false);
      expect(sid, isNotNull);
    });

    test('implicit grab succeeds against the host implicit fallback', () {
      final (sid, session) = seedSession();

      grab(sid, explicit: false);

      final reply = lastReply('terminal_grab');
      expect(reply['ok'], true);
      expect(reply['holder'], 'device-a');
      expect(reply['holderExplicit'], false);
      expect(session.holder, 'device-a');
    });

    test('implicit grab is refused when the host holds explicitly', () {
      final (sid, session) = seedSession();
      mgr.setHolder(session.id, holder: 'host', explicit: true);

      grab(sid, explicit: false);

      final reply = lastReply('terminal_grab');
      expect(reply['ok'], false);
      expect(reply['holder'], 'host');
      expect(reply['holderExplicit'], true);
      expect(session.holder, 'host');
    });

    test('implicit grab is refused when another client holds', () {
      final (sid, session) = seedSession();
      mgr.setHolder(session.id, holder: 'device-b', explicit: false);

      grab(sid, explicit: false);

      expect(lastReply('terminal_grab')['ok'], false);
      expect(session.holder, 'device-b');
    });

    test('explicit grab displaces an explicit holder', () {
      final (sid, session) = seedSession();
      mgr.setHolder(session.id, holder: 'host', explicit: true);

      grab(sid, explicit: true);

      expect(lastReply('terminal_grab')['ok'], true);
      expect(session.holder, 'device-a');
      expect(session.holderExplicit, true);
    });

    test('resize is honored only from the holder', () {
      final (sid, session) = seedSession();

      // Not the holder yet: resize is dropped.
      bridge.handleControl({
        'type': 'terminal_resize',
        'data': {'sid': sid, 'cols': 100, 'rows': 40},
      });
      expect(session.resizes, isEmpty);

      // After taking control the same resize is applied.
      grab(sid, explicit: true);
      bridge.handleControl({
        'type': 'terminal_resize',
        'data': {'sid': sid, 'cols': 100, 'rows': 40},
      });
      expect(session.resizes, [(40, 100)]);
    });

    test('input bytes from a non-holder are dropped', () {
      final (sid, session) = seedSession();
      mgr.setHolder(session.id, holder: 'device-b', explicit: true);

      bridge.onTerminalBytes(Uint8List.fromList([sid, ...'ls\n'.codeUnits]));
      expect(session.written, isEmpty);

      grab(sid, explicit: true);
      bridge.onTerminalBytes(Uint8List.fromList([sid, ...'ls\n'.codeUnits]));
      expect(session.written, hasLength(1));
    });

    test('session created through the bridge is held by its creator', () {
      bridge.handleControl({
        'type': 'terminal_create',
        'data': {'reqId': 5},
      });
      final reply = lastReply('terminal_create');
      expect(reply['holder'], 'device-a');
      expect(reply['holderExplicit'], true);

      final session = mgr.sessionBySid(reply['sid'] as int)!;
      expect(session.holder, 'device-a');
      expect(session.holderExplicit, true);
    });

    test('holdership change pushes terminal_list to other bridges', () {
      final otherControl = <String>[];
      final other = TerminalBridge(
        sendControl: otherControl.add,
        sendTerminalFrame: (_) {},
        deviceId: 'device-b',
        manager: mgr,
      );
      addTearDown(other.dispose);

      final (sid, _) = seedSession();
      grab(sid, explicit: true);

      final pushes = otherControl
          .map((s) => jsonDecode(s) as Map<String, dynamic>)
          .where((m) => m['type'] == 'terminal_list')
          .toList();
      expect(pushes, isNotEmpty, reason: 'holder change must be pushed');
      final entry =
          ((pushes.last['data'] as Map)['sessions'] as List).single
              as Map<String, dynamic>;
      expect(entry['holder'], 'device-a');
    });

    test('bridge dispose reverts holdership to the host implicitly', () {
      final (sid, session) = seedSession();
      grab(sid, explicit: true);
      expect(session.holder, 'device-a');

      bridge.dispose();

      expect(session.holder, 'host');
      expect(session.holderExplicit, false);
    });

    test('grab for an unknown session replies ok false', () {
      grab(99, explicit: true);
      final reply = lastReply('terminal_grab');
      expect(reply['ok'], false);
      expect(reply['sid'], 99);
    });
  });
}
