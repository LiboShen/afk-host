/// Multiplexed byte streams over the `tunnel` data channel.
///
/// Each channel message is one frame: `[type:1][stream:4 BE][payload]`.
///
/// - `open`: only the phone opens streams. An empty payload means preview;
///   nonempty payloads require explicit dispatch by the host.
/// - `data`: payload bytes, at most [kTunnelMaxPayload] per frame.
/// - `end`: the sender will send no more bytes (half close).
/// - `reset`: the stream is aborted in both directions.
/// - `credit`: a 4-byte count of bytes the receiver has consumed.
///
/// Flow control is per stream: a sender may have at most
/// [kTunnelInitialWindow] unacknowledged bytes in flight, so one large
/// transfer cannot fill the shared channel ahead of other streams.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'constants.dart';

/// Data channel label for the tunnel. Created by the host only for clients
/// that announce [kFieldTunnel] in `connect`.
const String kTunnelChannelLabel = 'tunnel';

/// Field in the `connect` payload announcing tunnel support (protocol version).
const String kFieldTunnel = 'tunnel';

/// Tunnel protocol version a client announces in [kFieldTunnel].
const int kTunnelVersion = 1;

/// Largest payload in one `data` frame, sized like terminal frames so a
/// frame never exceeds the safe WebRTC message size.
const int kTunnelMaxPayload = kMaxTerminalFrameBytes - kTunnelHeaderBytes;

/// Frame header: type byte plus a 32-bit stream id.
const int kTunnelHeaderBytes = 5;

/// Bytes a sender may have in flight per stream before receiving credit.
const int kTunnelInitialWindow = 256 * 1024;

enum TunnelFrameType {
  open(1),
  data(2),
  end(3),
  reset(4),
  credit(5);

  const TunnelFrameType(this.code);
  final int code;

  static TunnelFrameType? fromCode(int code) {
    for (final type in values) {
      if (type.code == code) return type;
    }
    return null;
  }
}

/// One decoded tunnel frame.
class TunnelFrame {
  TunnelFrame(this.type, this.stream, [Uint8List? payload])
    : payload = payload ?? Uint8List(0);

  final TunnelFrameType type;
  final int stream;
  final Uint8List payload;

  Uint8List encode() {
    final out = Uint8List(kTunnelHeaderBytes + payload.length);
    out[0] = type.code;
    ByteData.sublistView(out).setUint32(1, stream);
    out.setRange(kTunnelHeaderBytes, out.length, payload);
    return out;
  }

  static TunnelFrame credit(int stream, int bytes) {
    final payload = Uint8List(4);
    ByteData.sublistView(payload).setUint32(0, bytes);
    return TunnelFrame(TunnelFrameType.credit, stream, payload);
  }

  /// Returns null for a frame that is too short or has an unknown type.
  static TunnelFrame? tryDecode(Uint8List bytes) {
    if (bytes.length < kTunnelHeaderBytes) return null;
    final type = TunnelFrameType.fromCode(bytes[0]);
    if (type == null) return null;
    final stream = ByteData.sublistView(bytes).getUint32(1);
    final payload = Uint8List.sublistView(bytes, kTunnelHeaderBytes);
    if (type == TunnelFrameType.credit && payload.length != 4) return null;
    return TunnelFrame(type, stream, payload);
  }

  int get creditBytes => ByteData.sublistView(payload).getUint32(0);
}

/// Both ends of the tunnel. The phone calls [open]; the host receives
/// streams through [onStream].
class TunnelMux {
  TunnelMux({
    required void Function(Uint8List frame) send,
    this.onStream,
    this.window = kTunnelInitialWindow,
  }) : _send = send;

  final void Function(Uint8List frame) _send;
  final void Function(TunnelStream stream)? onStream;
  final int window;
  final _streams = <int, TunnelStream>{};
  int _nextId = 1;
  bool _closed = false;

  int get openStreams => _streams.length;
  bool get isClosed => _closed;

  /// Opens a preview (empty payload) or a negotiated typed stream.
  TunnelStream open({Uint8List? payload}) {
    if (_closed) throw StateError('Tunnel is closed');
    if (payload != null && payload.length > kTunnelMaxPayload) {
      throw ArgumentError('Tunnel open payload too large');
    }
    // A long-lived stream may still own an ID when the counter wraps.
    if (_streams.length == 0xffffffff) throw StateError('No free stream IDs');
    int id;
    do {
      id = _nextId;
      _nextId = id == 0xffffffff ? 1 : id + 1;
    } while (_streams.containsKey(id));
    final stream = TunnelStream._(this, id);
    _streams[id] = stream;
    _write(TunnelFrame(TunnelFrameType.open, id, payload));
    return stream;
  }

  /// Feeds one message received on the channel.
  void handleMessage(Uint8List message) {
    if (_closed) return;
    final frame = TunnelFrame.tryDecode(message);
    if (frame == null) return;
    final existing = _streams[frame.stream];
    switch (frame.type) {
      case TunnelFrameType.open:
        if (existing != null ||
            onStream == null ||
            frame.stream == 0 ||
            frame.payload.length > kTunnelMaxPayload) {
          existing?._terminate();
          _write(TunnelFrame(TunnelFrameType.reset, frame.stream));
          return;
        }
        final stream = TunnelStream._(this, frame.stream, frame.payload);
        _streams[frame.stream] = stream;
        onStream!(stream);
      case TunnelFrameType.data:
        existing?._receive(frame.payload);
      case TunnelFrameType.end:
        if (frame.payload.isEmpty) {
          existing?._receiveEnd();
        } else {
          existing?.reset();
        }
      case TunnelFrameType.reset:
        existing?._terminate();
      case TunnelFrameType.credit:
        existing?._receiveCredit(frame.creditBytes);
    }
  }

  /// Aborts every stream, for example when the channel closes.
  void close() {
    if (_closed) return;
    _closed = true;
    for (final stream in _streams.values.toList()) {
      stream._terminate();
    }
    _streams.clear();
  }

  void _write(TunnelFrame frame) {
    if (_closed) return;
    try {
      _send(frame.encode());
    } catch (_) {
      // Never report a clean end after losing bytes to a failed channel.
      close();
    }
  }

  void _forget(TunnelStream stream) {
    if (identical(_streams[stream.id], stream)) _streams.remove(stream.id);
  }
}

/// One bidirectional byte stream inside the tunnel.
class TunnelStream {
  TunnelStream._(this._mux, this.id, [Uint8List? payload])
    : openPayload = payload == null
          ? Uint8List(0)
          : Uint8List.fromList(payload),
      _credit = _mux.window {
    _input = StreamController<Uint8List>(
      onListen: _deliver,
      onResume: _deliver,
      onCancel: () {
        if (!_inputDone) reset();
      },
    );
  }

  final TunnelMux _mux;
  final int id;

  /// The received open payload. Only an empty payload may go to the HTTP proxy.
  final Uint8List openPayload;

  late final StreamController<Uint8List> _input;
  final _incoming = Queue<Uint8List>();
  int _incomingBytes = 0;
  final _outgoing = Queue<Uint8List>();
  int _outgoingBytes = 0;
  int _credit;
  bool _peerEnded = false;
  bool _inputDone = false;
  bool _endQueued = false;
  bool _endSent = false;
  bool _terminated = false;
  final _done = Completer<void>();
  final _drained = <Completer<void>>[];

  /// Bytes from the peer. Pausing the subscription stops granting credit, so
  /// the peer stops sending.
  Stream<Uint8List> get input => _input.stream;

  /// Completes when the stream is finished in both directions or reset.
  Future<void> get done => _done.future;

  bool get isTerminated => _terminated;

  /// A half-close stops accepting writes even while input is still live.
  bool get canWrite => !_terminated && !_endQueued;

  /// Queues bytes for the peer. Returns a future that completes when the
  /// queue is short enough to accept more, for callers that pace themselves.
  Future<void> write(List<int> bytes) {
    if (!canWrite || bytes.isEmpty) return Future.value();
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    _outgoing.add(data);
    _outgoingBytes += data.length;
    _pump();
    return _whenWritable();
  }

  /// Sends every chunk of [source] in order, pausing it while the peer has
  /// not granted credit. Does not end the stream.
  Future<void> addStream(Stream<List<int>> source) async {
    await for (final chunk in source) {
      if (!canWrite) return;
      await write(chunk);
    }
  }

  /// Half-closes: no more bytes will be sent. Queued bytes are sent first.
  void end() {
    if (!canWrite) return;
    _endQueued = true;
    _pump();
  }

  /// Aborts the stream in both directions.
  void reset() {
    if (_done.isCompleted) return;
    _terminate();
    _mux._write(TunnelFrame(TunnelFrameType.reset, id));
  }

  Future<void> _whenWritable() {
    if (_outgoingBytes <= kTunnelMaxPayload * 4 || _terminated) {
      return Future.value();
    }
    final waiter = Completer<void>();
    _drained.add(waiter);
    return waiter.future;
  }

  void _pump() {
    while (!_terminated && _outgoing.isNotEmpty && _credit > 0) {
      final head = _outgoing.first;
      final size = math.min(math.min(head.length, kTunnelMaxPayload), _credit);
      final Uint8List piece;
      if (size == head.length) {
        piece = _outgoing.removeFirst();
      } else {
        piece = Uint8List.sublistView(head, 0, size);
        _outgoing
          ..removeFirst()
          ..addFirst(Uint8List.sublistView(head, size));
      }
      _outgoingBytes -= size;
      _credit -= size;
      _mux._write(TunnelFrame(TunnelFrameType.data, id, piece));
    }
    if (_outgoingBytes <= kTunnelMaxPayload * 4) {
      for (final waiter in _drained) {
        waiter.complete();
      }
      _drained.clear();
    }
    if (!_terminated && _endQueued && !_endSent && _outgoing.isEmpty) {
      _endSent = true;
      _mux._write(TunnelFrame(TunnelFrameType.end, id));
      _maybeFinish();
    }
  }

  void _receive(Uint8List payload) {
    if (_terminated) return;
    if (_peerEnded ||
        payload.isEmpty ||
        payload.length > kTunnelMaxPayload ||
        _incomingBytes + payload.length > _mux.window) {
      reset();
      return;
    }
    _incoming.add(Uint8List.fromList(payload));
    _incomingBytes += payload.length;
    _deliver();
  }

  void _receiveEnd() {
    if (_terminated) return;
    if (_peerEnded) return reset();
    _peerEnded = true;
    _deliver();
  }

  void _receiveCredit(int bytes) {
    if (_terminated) return;
    _credit = math.min(_credit + bytes, _mux.window);
    _pump();
  }

  void _deliver() {
    if (_inputDone || !_input.hasListener) return;
    var consumed = 0;
    while (_incoming.isNotEmpty && !_input.isPaused) {
      final chunk = _incoming.removeFirst();
      _incomingBytes -= chunk.length;
      consumed += chunk.length;
      _input.add(chunk);
    }
    if (consumed > 0 && !_terminated) {
      _mux._write(TunnelFrame.credit(id, consumed));
    }
    if (_peerEnded && _incoming.isEmpty) {
      _inputDone = true;
      unawaited(_input.close());
      _maybeFinish();
    }
  }

  void _maybeFinish() {
    if (_endSent && _inputDone) _finish();
  }

  void _terminate() {
    if (_terminated) return;
    _terminated = true;
    _outgoing.clear();
    _outgoingBytes = 0;
    _incoming.clear();
    for (final waiter in _drained) {
      waiter.complete();
    }
    _drained.clear();
    if (!_inputDone) {
      _inputDone = true;
      unawaited(_input.close());
    }
    _finish();
  }

  void _finish() {
    _mux._forget(this);
    if (!_done.isCompleted) _done.complete();
  }
}
