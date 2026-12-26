/// Handles explicit clipboard copies for one opted-in peer and connection.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:afk_shared/afk_shared.dart';
import 'package:uuid/uuid.dart';

enum _Phase { reading, uploading, staged, downloading, writing }

class _Transfer {
  _Transfer(this.id);

  final int id;
  _Phase phase = _Phase.reading;
  Timer? deadline;
  Timer? idle;
  String? token;
  TunnelStream? stream;
  ClipPng? offer;
  ClipItem? item;
}

class ClipboardControl {
  ClipboardControl({
    required ClipBoardAdapter board,
    required void Function(String type, Map<String, dynamic> data) send,
    required bool Function() isCurrent,
    required bool Function() tunnelOpen,
    required bool pasteCurrent,
  }) : _board = board,
       _send = send,
       _isCurrent = isCurrent,
       _tunnelOpen = tunnelOpen,
       _caps = ClipCaps(pasteCurrent: pasteCurrent);

  static const _total = Duration(seconds: 60);
  static const _idle = Duration(seconds: 10);
  static const _writeTimeout = Duration(seconds: 10);
  static const _failed = ClipFailure('failed');

  final ClipBoardAdapter _board;
  final void Function(String, Map<String, dynamic>) _send;
  final bool Function() _isCurrent;
  final bool Function() _tunnelOpen;
  final ClipCaps _caps;
  bool _announced = false;
  bool _disposed = false;
  int _lastId = 0;
  _Transfer? _pending;

  bool get _live => _announced && !_disposed && _isCurrent();

  void announce() {
    if (_disposed || _announced || !_isCurrent()) return;
    _announced = true;
    _reply(kClipCaps, _caps.toJson());
  }

  void handle(String type, Map<String, dynamic> data) {
    final id = data['id'];
    if (!_live || id is! int || id <= 0) return;
    final current = _pending;
    if (type == kClipCancel) {
      if (current != null &&
          current.id == id &&
          current.phase != _Phase.writing) {
        _clear(current);
      }
      return;
    }
    if (type == kClipCommit && current != null && current.id == id) {
      if (current.phase == _Phase.writing) return;
      if (current.phase != _Phase.staged || !_tunnelOpen()) {
        _fail(current);
        return;
      }
      _write(current, current.item!);
      return;
    }

    if (type != kClipGet &&
        type != kClipPut &&
        type != kClipOffer &&
        type != kClipCommit) {
      return;
    }
    if (id <= _lastId) return;
    // Consume rejected IDs too: retries must never become new clipboard actions.
    _lastId = id;
    if (current != null || type == kClipCommit) {
      _reply(kClipResult, {'id': id, ..._failed.toJson()});
      return;
    }
    final op = _pending = _Transfer(id);
    op.deadline = Timer(_total, () => _fail(op));
    unawaited(_start(op, type, data));
  }

  Future<void> _start(
    _Transfer op,
    String type,
    Map<String, dynamic> data,
  ) async {
    try {
      switch (type) {
        case kClipPut:
          final text = data['text'];
          if (text is! String || data.containsKey('png')) throw _failed;
          final item = ClipItem.text(text)..validate();
          _write(op, item);
        case kClipOffer:
          final png = ClipPng.tryParse(data['png']);
          if (png == null || data.containsKey('text')) throw _failed;
          op.phase = _Phase.uploading;
          op.offer = png;
          _reserve(op);
        case kClipGet:
          await _read(op, data);
      }
    } catch (error) {
      _fail(op, error);
    }
  }

  int _limit(Object? value, int local) {
    if (value is! int || value <= 0) throw _failed;
    return min(value, local);
  }

  Future<void> _read(_Transfer op, Map<String, dynamic> data) async {
    final accept = data['accept'];
    if (accept is! List || accept.any((v) => v is! String)) throw _failed;
    final text = accept.contains('text');
    final png = accept.contains('png') && _tunnelOpen();
    if (!text && !png) throw _failed;
    final maxText = text
        ? _limit(data['maxTextBytes'], kClipMaxTextBytes)
        : kClipMaxTextBytes;
    final maxPng = png
        ? _limit(data['maxPngBytes'], kClipMaxPngBytes)
        : kClipMaxPngBytes;

    // Host access prompts get the full request deadline, not the idle timer.
    final item = await _board.read();
    if (_pending != op) return;
    if (!_live) {
      _clear(op);
      return;
    }
    if (item.text != null ? !text : !png) {
      throw const ClipFailure('unreadable', reason: 'unsupported');
    }
    item.validate(maxTextBytes: maxText, maxPngBytes: maxPng);
    if (item.text != null) {
      _clear(op);
      _reply(kClipItem, {'id': op.id, 'text': item.text});
    } else {
      op.phase = _Phase.downloading;
      op.item = item;
      _reserve(op);
    }
  }

  void _reserve(_Transfer op) {
    if (!_progress(op)) return;
    op.token = const Uuid().v4();
    final download = op.phase == _Phase.downloading;
    _reply(download ? kClipItem : kClipReady, {
      'id': op.id,
      if (download) 'png': op.item!.png!.toJson(),
      'token': op.token,
    });
  }

  /// The token belongs only to this connection's reserved direction and item.
  void accept(TunnelStream stream) {
    final op = _pending;
    final open = ClipOpen.tryDecode(stream.openPayload);
    if (op == null ||
        open == null ||
        open.id != op.id ||
        open.token != op.token ||
        stream.isTerminated ||
        !_progress(op)) {
      stream.reset();
      return;
    }
    op.token = null;
    op.stream = stream;
    // A reset can arrive after EOF, while the native decoder is still running.
    unawaited(
      stream.done.then((_) {
        if (stream.isTerminated && op.stream == stream) _fail(op);
      }),
    );
    unawaited(_transfer(op, stream));
  }

  bool _progress(_Transfer op) {
    if (_pending != op) return false;
    if (!_live || !_tunnelOpen()) {
      _fail(op);
      return false;
    }
    op.idle?.cancel();
    op.idle = Timer(_idle, () => _fail(op));
    return true;
  }

  Future<void> _transfer(_Transfer op, TunnelStream stream) async {
    void progress(int _) => _progress(op);
    try {
      if (op.phase == _Phase.downloading) {
        await for (final _ in stream.input) {
          throw _failed;
        }
        if (stream.isTerminated) throw _failed;
        if (!_progress(op)) return;
        await sendClipPng(stream, op.item!.bytes!, onProgress: progress);
        await stream.done;
        if (stream.isTerminated) throw _failed;
        op.stream = null;
        _clear(op);
        return;
      }

      final item = await receiveClipPng(
        stream,
        op.offer!,
        onProgress: progress,
      );
      if (!_progress(op)) return;
      await _board.validatePng(item);
      if (stream.isTerminated) throw _failed;
      if (!_progress(op)) return;
      stream.end();
      if (stream.isTerminated) throw _failed;
      op.stream = null;
      op.item = item;
      op.phase = _Phase.staged;
      _reply(kClipStaged, {'id': op.id});
    } catch (_) {
      _fail(op);
    }
  }

  // All peers share the desktop clipboard. Only writes queue; a disconnected
  // peer or an expired request must not publish once the current writer exits.
  static final _writers = Queue<ClipboardControl>();
  static bool _writing = false;

  void _write(_Transfer op, ClipItem item) {
    op.phase = _Phase.writing;
    op.item = item;
    op.idle?.cancel();
    op.deadline?.cancel();
    op.deadline = Timer(_writeTimeout, () => _fail(op));
    _writers.add(this);
    if (!_writing) unawaited(_drainWrites());
  }

  static Future<void> _drainWrites() async {
    _writing = true;
    try {
      while (_writers.isNotEmpty) {
        final peer = _writers.removeFirst();
        final op = peer._pending!;
        if (!peer._live) {
          peer._clear(op);
          continue;
        }
        try {
          await peer._board.write(op.item!);
        } catch (_) {
          peer._fail(op);
          continue;
        }
        if (peer._clear(op)) {
          peer._reply(kClipResult, {'id': op.id, 'status': 'ok'});
        }
      }
    } finally {
      _writing = false;
    }
  }

  void _fail(_Transfer op, [Object? error]) {
    if (!_clear(op)) return;
    final failure = error is ClipFailure ? error : _failed;
    _reply(kClipResult, {'id': op.id, ...failure.toJson()});
  }

  bool _clear(_Transfer op) {
    if (_pending != op) return false;
    _pending = null;
    if (op.phase == _Phase.writing) _writers.remove(this);
    op.idle?.cancel();
    op.deadline?.cancel();
    op.item = null;
    op.token = null;
    op.stream?.reset();
    op.stream = null;
    return true;
  }

  void _reply(String type, Map<String, dynamic> data) {
    if (!_live) return;
    try {
      _send(type, data);
    } catch (_) {
      dispose();
    }
  }

  void dispose() {
    _disposed = true;
    final op = _pending;
    if (op != null) _clear(op);
  }
}
