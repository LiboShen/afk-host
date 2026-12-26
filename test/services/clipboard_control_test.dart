/// Exercises per-peer clipboard controls against paired, flow-controlled muxes.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:afk_host/services/clipboard_control.dart';
import 'package:afk_shared/afk_shared.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;

final _png = ClipItem.png(
  image.encodePng(image.Image(width: 2, height: 1)),
  2,
  1,
);

class _Board implements ClipBoardAdapter {
  ClipItem item = const ClipItem.text('snapshot');
  int reads = 0;
  int validations = 0;
  final writes = <ClipItem>[];
  Completer<ClipItem>? reading;
  Completer<void>? validating;
  Completer<void>? writing;

  @override
  Future<ClipItem> read() {
    reads++;
    return reading?.future ?? Future.value(item);
  }

  @override
  Future<void> validatePng(ClipItem item) {
    validations++;
    return validating?.future ?? Future.value();
  }

  @override
  Future<void> write(ClipItem item) {
    writes.add(item);
    return writing?.future ?? Future.value();
  }
}

class _Peer {
  _Peer(this.board, {bool announce = true, bool pasteCurrent = false}) {
    control = ClipboardControl(
      board: board,
      send: (type, data) => replies.add({'type': type, ...data}),
      isCurrent: () => current,
      tunnelOpen: () => tunnel && !host.isClosed,
      pasteCurrent: pasteCurrent,
    );
    host = TunnelMux(
      send: (f) => scheduleMicrotask(() => phone.handleMessage(f)),
      onStream: control.accept,
    );
    phone = TunnelMux(
      send: (f) => scheduleMicrotask(() => host.handleMessage(f)),
    );
    if (announce) {
      control.announce();
      replies.clear();
    }
    addTearDown(() {
      control.dispose();
      host.close();
      phone.close();
    });
  }

  final _Board board;
  final replies = <Map<String, dynamic>>[];
  late final ClipboardControl control;
  late final TunnelMux host;
  late final TunnelMux phone;
  bool current = true;
  bool tunnel = true;

  void put(int id, String text) =>
      control.handle(kClipPut, {'id': id, 'text': text});
  void get(
    int id, {
    List<String> accept = const ['text', 'png'],
    int maxText = kClipMaxTextBytes,
    int maxPng = kClipMaxPngBytes,
  }) => control.handle(kClipGet, {
    'id': id,
    'accept': accept,
    'maxTextBytes': maxText,
    'maxPngBytes': maxPng,
  });
  void cancel(int id) => control.handle(kClipCancel, {'id': id});
  void commit(int id) => control.handle(kClipCommit, {'id': id});
  String offer(int id) {
    control.handle(kClipOffer, {'id': id, 'png': _png.png!.toJson()});
    expect(replies.last['type'], kClipReady);
    return replies.last['token'] as String;
  }

  TunnelStream open(int id, String token) =>
      phone.open(payload: ClipOpen(id, token).encode());
  TunnelStream upload(int id) {
    final stream = open(id, offer(id));
    unawaited(stream.write(_png.bytes!));
    stream.end();
    return stream;
  }
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);
Map<String, dynamic> _result(int id, String status) => {
  'type': kClipResult,
  'id': id,
  'status': status,
};

void main() {
  late _Board board;
  late _Peer peer;
  setUp(() {
    board = _Board();
    peer = _Peer(board);
  });

  test(
    'announces once, before tunnel readiness; text never needs a tunnel',
    () async {
      final other = _Peer(board, announce: false, pasteCurrent: true)
        ..tunnel = false;
      other.get(1);
      other.put(2, 'not negotiated');
      expect(board.reads, 0);
      expect(board.writes, isEmpty);
      other.control
        ..announce()
        ..announce();
      expect(other.replies.single, {
        'type': kClipCaps,
        ...const ClipCaps(pasteCurrent: true).toJson(),
      });
      other.get(3, accept: ['png']);
      await _settle();
      other.control.handle(kClipOffer, {'id': 4, 'png': _png.png!.toJson()});
      expect(board.reads, 0);
      expect(other.replies.skip(1), [
        _result(3, 'failed'),
        _result(4, 'failed'),
      ]);
      other.get(5, accept: ['text']);
      await _settle();
      expect(other.replies.last, {
        'type': kClipItem,
        'id': 5,
        'text': 'snapshot',
      });
      expect(peer.replies, isEmpty);
    },
  );

  test(
    'preserves text, acknowledges the write once, and consumes busy IDs',
    () async {
      board.writing = Completer();
      const text = ' \n⭐️\t \r\n';
      peer.put(2, text);
      peer.put(2, 'duplicate');
      peer.put(1, 'older');
      expect(peer.replies, isEmpty);
      peer.get(3);
      expect(peer.replies.single, _result(3, 'failed'));
      board.writing!.complete();
      await _settle();
      peer.put(2, 'again');
      peer.get(3);
      expect(board.writes.single.text, text);
      expect(board.reads, 0);
      expect(peer.replies, [_result(3, 'failed'), _result(2, 'ok')]);
    },
  );

  test(
    'rejects malformed requests and limits before touching the clipboard',
    () async {
      for (final id in [0, -1, 1.5, '1', null]) {
        peer.control.handle(kClipPut, {'id': id, 'text': 'bad ID'});
      }
      expect(peer.replies, isEmpty);
      peer.put(1, 'a\u0000b');
      peer.put(2, 'é' * (kClipMaxTextBytes ~/ 2 + 1));
      peer.control.handle(kClipPut, {
        'id': 3,
        'text': 'both',
        'png': _png.png!.toJson(),
      });
      peer.control.handle(kClipOffer, {
        'id': 4,
        'png': {..._png.png!.toJson(), 'bytes': kClipMaxPngBytes + 1},
      });
      peer.get(5, maxText: 0);
      await _settle();
      peer.get(6, accept: []);
      await _settle();
      expect(peer.replies, hasLength(6));
      expect(peer.replies[1], {
        ..._result(2, 'too_large'),
        'metric': 'textBytes',
        'actual': kClipMaxTextBytes + 2,
        'limit': kClipMaxTextBytes,
      });
      expect(peer.replies.skip(2), [
        for (var id = 3; id <= 6; id++) _result(id, 'failed'),
      ]);
      expect(board.reads, 0);
      expect(board.writes, isEmpty);
    },
  );

  test(
    'get intersects formats and byte limits; errors expose no content or OS details',
    () async {
      board.item = const ClipItem.text('é');
      peer.get(1, maxText: 1);
      await _settle();
      board.item = _png;
      peer.get(2, accept: ['text']);
      await _settle();
      peer.get(3, maxPng: 1);
      await _settle();
      board.reading = Completer();
      peer.get(4);
      board.reading!.completeError(
        const ClipFailure('unreadable', reason: 'private'),
      );
      await _settle();
      board.writing = Completer();
      peer.put(5, 'sensitive');
      board.writing!.completeError(StateError('sensitive platform error'));
      await _settle();
      expect(peer.replies, [
        {
          ..._result(1, 'too_large'),
          'metric': 'textBytes',
          'actual': 2,
          'limit': 1,
        },
        {..._result(2, 'unreadable'), 'reason': 'unsupported'},
        {
          ..._result(3, 'too_large'),
          'metric': 'pngBytes',
          'actual': _png.bytes!.length,
          'limit': 1,
        },
        {..._result(4, 'unreadable'), 'reason': 'private'},
        _result(5, 'failed'),
      ]);
    },
  );

  test(
    'serializes writers across peers and skips stale or disposed sessions',
    () async {
      final stale = _Peer(board);
      final closed = _Peer(board);
      final next = _Peer(board);
      board.writing = Completer();
      peer.put(1, 'first');
      stale.put(1, 'stale');
      closed.put(1, 'closed');
      next.put(1, 'next');
      expect(board.writes.single.text, 'first');
      stale.current = false;
      closed.control.dispose();
      peer.current = false;
      board.writing!.complete();
      await _settle();
      expect(board.writes.map((item) => item.text), ['first', 'next']);
      expect([...peer.replies, ...stale.replies, ...closed.replies], isEmpty);
      expect(next.replies.single, _result(1, 'ok'));
    },
  );

  test(
    'binds a typed open to the peer and ID and consumes it before streaming',
    () async {
      final other = _Peer(board);
      final token = peer.offer(1);
      expect(isClipToken(token), isTrue);
      other.offer(1);
      final wrong = [
        other.open(1, token),
        peer.open(2, token),
        peer.open(1, 'wrong'),
        peer.phone.open(payload: Uint8List.fromList([0xff])),
      ];
      final stream = peer.open(1, token);
      wrong.add(peer.open(1, token));
      await _settle();
      expect(wrong.every((s) => s.isTerminated), isTrue);
      expect(stream.isTerminated, isFalse);
      final response = stream.input.toList();
      await stream.write(_png.bytes!);
      stream.end();
      expect(await response, isEmpty);
      await _settle();
      expect(stream.isTerminated, isFalse);
      expect(peer.host.openStreams, 0);
      expect(board.validations, 1);
      expect(board.writes, isEmpty);
      expect(peer.replies.last, {'type': kClipStaged, 'id': 1});
      peer.commit(1);
      peer.commit(1);
      await _settle();
      peer.commit(1);
      expect(board.writes.single.bytes, _png.bytes);
      expect(peer.replies.length, 3);
      expect(peer.replies.last, _result(1, 'ok'));
      expect(other.replies.single['type'], kClipReady);
    },
  );

  test(
    'rejects unsolicited and premature commits and invalidates the reservation',
    () async {
      peer.commit(1);
      final token = peer.offer(2);
      peer.commit(2);
      final late = peer.open(2, token);
      board.validating = Completer();
      final pending = peer.upload(3);
      await _settle();
      expect(board.validations, 1);
      peer.commit(3);
      board.validating!.complete();
      await _settle();
      expect(late.isTerminated && pending.isTerminated, isTrue);
      expect(peer.replies.where((r) => r['type'] != kClipReady), [
        for (var id = 1; id <= 3; id++) _result(id, 'failed'),
      ]);
      expect(board.writes, isEmpty);
    },
  );

  test(
    'requires exact, clean EOF, matching dimensions and native validation',
    () async {
      final overflow = peer.open(1, peer.offer(1));
      await overflow.write([..._png.bytes!, 0]);
      await _settle();
      expect(overflow.isTerminated, isTrue);
      peer.open(2, peer.offer(2)).end();
      await _settle();
      final mismatch = peer.open(3, peer.offer(3));
      await mismatch.write(Uint8List.fromList(_png.bytes!)..[19] = 1);
      mismatch.end();
      await _settle();
      final reset = peer.open(4, peer.offer(4));
      await reset.write(_png.bytes!);
      reset.reset();
      await _settle();
      expect(board.validations, 0);
      board.validating = Completer();
      peer.upload(5);
      await _settle();
      board.validating!.completeError(StateError('decoder details'));
      await _settle();
      expect(peer.replies.where((r) => r['type'] != kClipReady), [
        for (var id = 1; id <= 5; id++) _result(id, 'failed'),
      ]);
      expect(board.writes, isEmpty);
      expect(peer.host.openStreams, 0);
    },
  );

  test(
    'cancel and reset during validation invalidate work; staged cancel drops the item',
    () async {
      for (final id in [1, 2]) {
        board.validating = Completer();
        final stream = peer.upload(id);
        await _settle();
        if (id == 1) {
          peer.cancel(id);
        } else {
          stream.reset();
        }
        await _settle();
        board.validating!.complete();
        await _settle();
        expect(stream.isTerminated, isTrue);
        peer.commit(id);
      }
      expect(peer.replies.any((r) => r['type'] == kClipStaged), isFalse);
      peer.upload(3);
      await _settle();
      expect(peer.replies.last['type'], kClipStaged);
      peer.cancel(3);
      peer.commit(3);
      expect(board.writes, isEmpty);
    },
  );

  test(
    'download waits for empty EOF and sends one paced snapshot without rereading',
    () async {
      final bytes = image.encodePng(
        image.Image(width: 400, height: 400),
        level: 0,
      );
      expect(bytes.length, greaterThan(kTunnelInitialWindow));
      board.item = ClipItem.png(bytes, 400, 400);
      peer.get(1);
      await _settle();
      final descriptor = peer.replies.single;
      expect(descriptor['type'], kClipItem);
      expect(descriptor['png'], board.item.png!.toJson());
      board.item = const ClipItem.text('replacement');
      final stream = peer.open(1, descriptor['token']);
      stream.end();
      await _settle();
      expect(peer.host.openStreams, 1);
      final received = await receiveClipPng(
        stream,
        ClipPng.tryParse(descriptor['png'])!,
      );
      await _settle();
      expect(received.bytes, bytes);
      expect(board.reads, 1);
      expect(peer.host.openStreams, 0);
      expect(peer.replies, hasLength(1));
      expect(board.writes, isEmpty);
    },
  );

  test(
    'cancel discards a download even before the request half ends',
    () async {
      board.item = _png;
      peer.get(1);
      await _settle();
      final token = peer.replies.single['token'] as String;
      final stream = peer.open(1, token);
      final received = stream.input.toList();
      await _settle();
      peer.cancel(1);
      stream.end();
      final replay = peer.open(1, token);
      board.item = const ClipItem.text('new item');
      peer.get(2);
      await _settle();
      expect(await received, isEmpty);
      expect(stream.isTerminated && replay.isTerminated, isTrue);
      expect(peer.replies.skip(1), [
        {'type': kClipItem, 'id': 2, 'text': 'new item'},
      ]);
    },
  );

  test(
    'a nonempty download request resets without disclosing any bytes',
    () async {
      board.item = _png;
      peer.get(1);
      await _settle();
      final stream = peer.open(1, peer.replies.single['token']);
      final received = stream.input.toList();
      await stream.write([1]);
      stream.end();
      await _settle();
      expect(await received, isEmpty);
      expect(stream.isTerminated, isTrue);
      expect(peer.replies.last, _result(1, 'failed'));
    },
  );

  test(
    'late reads, timed-out writes and stale disconnect callbacks never reply twice',
    () {
      fakeAsync((time) {
        final first = board.reading = Completer();
        peer.get(1);
        peer.cancel(1);
        final second = board.reading = Completer();
        peer.get(2);
        first.complete(_png);
        time.elapse(const Duration(seconds: 59));
        expect(peer.replies, isEmpty);
        time.elapse(const Duration(seconds: 1));
        second.complete(_png);
        board.writing = Completer();
        peer.put(3, 'write');
        time.elapse(const Duration(seconds: 10));
        board.writing!.complete();
        time.flushMicrotasks();
        peer.get(4);
        peer.control.dispose();
        time.flushMicrotasks();
        expect(peer.replies, [_result(2, 'failed'), _result(3, 'failed')]);
      });
    },
  );

  test(
    'idle expiry invalidates tokens and staging; progress cannot extend total deadline',
    () {
      fakeAsync((time) {
        final token = peer.offer(1);
        time.elapse(const Duration(seconds: 10));
        final expired = peer.open(1, token);
        peer.upload(2);
        time.flushMicrotasks();
        expect(expired.isTerminated, isTrue);
        expect(peer.replies.last['type'], kClipStaged);
        time.elapse(const Duration(seconds: 10));
        peer.commit(2);
        final active = peer.open(3, peer.offer(3));
        for (var i = 0; i < 6; i++) {
          time.elapse(const Duration(seconds: 9));
          unawaited(active.write([_png.bytes![i]]));
          time.flushMicrotasks();
          expect(active.isTerminated, isFalse);
        }
        time.elapse(const Duration(seconds: 6));
        expect(active.isTerminated, isTrue);
        expect(peer.replies.where((r) => r['type'] == kClipResult), [
          for (var id = 1; id <= 3; id++) _result(id, 'failed'),
        ]);
        expect(board.writes, isEmpty);
      });
    },
  );
}
