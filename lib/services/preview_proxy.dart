/// HTTP proxy at the host end of the `tunnel` channel.
///
/// Each tunnel stream is one connection from the phone's preview web view.
/// It starts with a `CONNECT host:port` request (WebKit sends every proxied
/// request that way, plain `http` included). The proxy accepts only the
/// host's loopback and file-preview host names:
///
/// - `<id>.afk.localhost`: answered in process by an [HttpServer] reading the
///   preview's folder. No port is opened.
/// - any other loopback name: dialed as `localhost:<port>` and piped.
///
/// The phone's listener has already checked the web view's credential, and a
/// stream only exists on a paired phone's peer connection.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:afk_shared/afk_shared.dart';

import 'log_service.dart';
import 'preview_file_server.dart';
import 'preview_registry.dart';

const _maxHeadBytes = 16 * 1024;

/// Dials a loopback port. Replaceable in tests.
typedef LoopbackDialer = Future<Socket> Function(int port);

class PreviewProxy {
  PreviewProxy({PreviewRegistry? registry, LoopbackDialer? dial})
    : _registry = registry ?? PreviewRegistry.shared,
      _dial = dial ?? _dialLocalhost;

  final PreviewRegistry _registry;
  final LoopbackDialer _dial;
  _VirtualServerSocket? _files;
  HttpServer? _fileServer;

  /// Tries IPv4 then IPv6 loopback, since a dev server may bind only one.
  static Future<Socket> _dialLocalhost(int port) async {
    Object? lastError;
    for (final address in [
      InternetAddress.loopbackIPv4,
      InternetAddress.loopbackIPv6,
    ]) {
      try {
        return await Socket.connect(
          address,
          port,
          timeout: const Duration(seconds: 3),
        );
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? SocketException('Cannot reach port $port');
  }

  /// Serves one stream until either side closes it.
  void handle(TunnelStream stream) => unawaited(_handle(stream));

  Future<void> close() async {
    await _fileServer?.close(force: true);
    _fileServer = null;
    _files = null;
  }

  Future<void> _handle(TunnelStream stream) async {
    final reader = _HeadReader(stream.input);
    final head = await reader.readHead();
    if (head == null) {
      stream.reset();
      return;
    }
    final request = _parseConnect(head);
    if (request == null) {
      _reject(stream, 405, 'Only CONNECT is supported');
      await reader.cancel();
      return;
    }
    final (host, port) = request;
    hlog('Tunnel stream ${stream.id}: CONNECT $host:$port', source: 'Preview');
    final previewId = previewIdForHost(host);
    if (previewId != null) {
      if (_registry.fileRoot(previewId) == null) {
        _reject(stream, 404, 'Unknown preview');
        await reader.cancel();
        return;
      }
      _accept(stream);
      _fileSocket().add(_TunnelSocket(stream, reader.rest));
      return;
    }
    if (!isLoopbackHost(host) || port <= 0 || port > 65535) {
      _reject(stream, 403, 'Only the host loopback is reachable');
      await reader.cancel();
      return;
    }
    final Socket socket;
    try {
      socket = await _dial(port);
    } catch (e) {
      hlog(
        'Tunnel stream ${stream.id}: dial $port failed: $e',
        source: 'Preview',
      );
      _reject(stream, 502, 'Nothing is listening on port $port');
      await reader.cancel();
      return;
    }
    _accept(stream);
    _pipe(stream, reader.rest, socket);
  }

  void _pipe(TunnelStream stream, Stream<Uint8List> fromPhone, Socket socket) {
    var phoneDone = false;
    var hostDone = false;
    void finish() {
      if (phoneDone && hostDone) socket.destroy();
    }

    unawaited(
      socket
          .addStream(fromPhone)
          .then((_) => socket.flush())
          .then((_) {
            phoneDone = true;
            // Half-close so the server sees the request end.
            unawaited(socket.close().catchError((_) {}));
            finish();
          })
          .catchError((Object _) {
            stream.reset();
            socket.destroy();
          }),
    );
    unawaited(
      stream
          .addStream(socket)
          .then((_) {
            hostDone = true;
            stream.end();
            finish();
          })
          .catchError((Object _) {
            stream.reset();
            socket.destroy();
          }),
    );
    unawaited(
      stream.done.then((_) {
        if (stream.isTerminated) socket.destroy();
      }),
    );
  }

  _VirtualServerSocket _fileSocket() {
    final existing = _files;
    if (existing != null) return existing;
    final socket = _VirtualServerSocket();
    _files = socket;
    final server = HttpServer.listenOn(socket)
      ..defaultResponseHeaders.remove('x-frame-options', 'SAMEORIGIN')
      ..idleTimeout = const Duration(seconds: 30);
    _fileServer = server;
    server.listen((request) async {
      try {
        final id = previewIdForHost(request.headers.host ?? '');
        final root = id == null ? null : _registry.fileRoot(id);
        if (root == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        await servePreviewFile(request, root);
      } catch (e) {
        // The web view often cancels a media request once it has enough.
        if (e is! HttpException && e is! SocketException) {
          hlog('File preview error: $e', source: 'Preview');
        }
        try {
          await request.response.close();
        } catch (_) {}
      }
    });
    return socket;
  }

  static void _accept(TunnelStream stream) => unawaited(
    stream.write(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n')),
  );

  static void _reject(TunnelStream stream, int status, String reason) {
    final body = utf8.encode(reason);
    unawaited(
      stream.write(
        ascii.encode(
          'HTTP/1.1 $status $reason\r\n'
          'Content-Type: text/plain\r\n'
          'Content-Length: ${body.length}\r\n'
          'Connection: close\r\n\r\n',
        ),
      ),
    );
    unawaited(stream.write(body));
    stream.end();
  }

  /// `(host, port)` of a `CONNECT host:port HTTP/1.x` head, else null.
  static (String, int)? _parseConnect(String head) {
    final line = head.split('\r\n').first.split(' ');
    if (line.length != 3 || line[0] != 'CONNECT') return null;
    final authority = line[1];
    final colon = authority.lastIndexOf(':');
    if (colon <= 0) return null;
    final port = int.tryParse(authority.substring(colon + 1));
    if (port == null) return null;
    return (authority.substring(0, colon), port);
  }
}

/// Reads an HTTP head from a byte stream, then hands over the rest.
class _HeadReader {
  _HeadReader(Stream<Uint8List> source) {
    _sub = source.listen(
      _onData,
      onDone: _onDone,
      onError: (_) => _onDone(),
      cancelOnError: true,
    );
  }

  late final StreamSubscription<Uint8List> _sub;
  final _buffer = BytesBuilder(copy: false);
  final _head = Completer<String?>();
  final _rest = StreamController<Uint8List>();
  bool _inHead = true;

  /// Bytes after the head, including any that arrived with it.
  Stream<Uint8List> get rest => _rest.stream;

  Future<String?> readHead() => _head.future;

  Future<void> cancel() async {
    await _sub.cancel();
    await _rest.close();
  }

  void _onData(Uint8List chunk) {
    if (!_inHead) {
      _rest.add(chunk);
      return;
    }
    _buffer.add(chunk);
    final bytes = _buffer.toBytes();
    final end = _indexOfHeadEnd(bytes);
    if (end < 0) {
      if (bytes.length > _maxHeadBytes) {
        _inHead = false;
        _head.complete(null);
        unawaited(_sub.cancel());
      }
      return;
    }
    _inHead = false;
    _buffer.clear();
    _rest.onPause = _sub.pause;
    _rest.onResume = _sub.resume;
    _rest.onCancel = _sub.cancel;
    if (end < bytes.length) _rest.add(Uint8List.sublistView(bytes, end));
    _head.complete(latin1.decode(Uint8List.sublistView(bytes, 0, end)));
  }

  void _onDone() {
    if (!_head.isCompleted) _head.complete(null);
    unawaited(_rest.close());
  }

  static int _indexOfHeadEnd(Uint8List b) {
    for (var i = 3; i < b.length; i++) {
      if (b[i] == 10 && b[i - 1] == 13 && b[i - 2] == 10 && b[i - 3] == 13) {
        return i + 1;
      }
    }
    return -1;
  }
}

/// A [ServerSocket] fed by hand, so [HttpServer] can run over tunnel streams.
class _VirtualServerSocket extends Stream<Socket> implements ServerSocket {
  final _sockets = StreamController<Socket>();

  void add(Socket socket) => _sockets.add(socket);

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _sockets.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 0;

  @override
  Future<ServerSocket> close() async {
    await _sockets.close();
    return this;
  }
}

/// A [Socket] whose bytes travel over one tunnel stream.
class _TunnelSocket extends Stream<Uint8List> implements Socket {
  _TunnelSocket(this._stream, this._input);

  final TunnelStream _stream;
  final Stream<Uint8List> _input;
  Future<void> _pending = Future.value();

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _input.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) {
    _pending = _pending.then((_) => _stream.write(data));
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await _pending;
    await _stream.addStream(stream);
  }

  @override
  Future<void> flush() => _pending;

  @override
  Future<void> close() async {
    await _pending;
    _stream.end();
  }

  @override
  void destroy() => _stream.reset();

  @override
  Future<void> get done => _stream.done;

  @override
  void write(Object? object) => add(encoding.encode('$object'));

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void addError(Object error, [StackTrace? stackTrace]) => destroy();

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get port => 0;

  @override
  int get remotePort => 0;

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  Uint8List getRawOption(RawSocketOption option) => Uint8List(0);

  @override
  void setRawOption(RawSocketOption option) {}
}
