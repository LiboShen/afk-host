/// Tests the preview proxy over a tunnel: CONNECT routing, file previews
/// limited to their folder, loopback piping, and refusals.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:afk_host/services/preview_proxy.dart';
import 'package:afk_host/services/preview_registry.dart';
import 'package:afk_shared/afk_shared.dart';
import 'package:flutter_test/flutter_test.dart';

/// A phone-side mux wired to a host mux served by [proxy].
TunnelMux connect(PreviewProxy proxy) {
  late TunnelMux phone;
  final host = TunnelMux(
    send: (f) => scheduleMicrotask(() => phone.handleMessage(f)),
    onStream: proxy.handle,
  );
  phone = TunnelMux(
    send: (f) => scheduleMicrotask(() => host.handleMessage(f)),
  );
  return phone;
}

/// Sends [request] on a new stream and returns everything received.
Future<String> exchange(TunnelMux phone, String request) async {
  final stream = phone.open();
  unawaited(stream.write(utf8.encode(request)));
  final bytes = await stream.input
      .expand((c) => c)
      .toList()
      .timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          stream.reset();
          return <int>[];
        },
      );
  return latin1.decode(bytes);
}

/// Like [exchange], but closes the stream after the first full response.
Future<String> fetch(TunnelMux phone, String connectTo, String get) async {
  final stream = phone.open();
  unawaited(
    stream.write(
      utf8.encode(
        'CONNECT $connectTo HTTP/1.1\r\nHost: $connectTo\r\n\r\n$get',
      ),
    ),
  );
  final out = BytesBuilder();
  final done = Completer<String>();
  late StreamSubscription<Uint8List> sub;
  sub = stream.input.listen(
    (chunk) {
      out.add(chunk);
      final text = latin1.decode(out.toBytes());
      final responses = text.split('\r\n\r\n');
      // Connection established, then one response head (+ body by length).
      if (responses.length >= 3) {
        final head = responses[1];
        final match = RegExp(
          r'content-length: (\d+)',
          caseSensitive: false,
        ).firstMatch(head);
        final want = match == null ? 0 : int.parse(match.group(1)!);
        final body = responses.sublist(2).join('\r\n\r\n');
        if (body.length >= want && !done.isCompleted) {
          done.complete(text);
          stream.reset();
          unawaited(sub.cancel());
        }
      }
    },
    onDone: () {
      if (!done.isCompleted) done.complete(latin1.decode(out.toBytes()));
    },
  );
  return done.future.timeout(const Duration(seconds: 5));
}

void main() {
  late Directory tmp;
  late PreviewRegistry registry;
  late PreviewProxy proxy;
  late TunnelMux phone;
  late PreviewEntry entry;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('afk_preview_');
    final root = Directory('${tmp.path}/site')..createSync();
    File('${root.path}/index.html').writeAsStringSync('<h1>hi</h1>');
    File('${root.path}/notes.md').writeAsStringSync('# notes');
    File(
      '${root.path}/clip.mp4',
    ).writeAsBytesSync(List.generate(100, (i) => i));
    Directory('${root.path}/sub').createSync();
    File('${root.path}/sub/index.html').writeAsStringSync('sub');
    File('${tmp.path}/secret.txt').writeAsStringSync('secret');
    Link('${root.path}/escape').createSync('${tmp.path}/secret.txt');
    Link('${root.path}/inner').createSync('${root.path}/notes.md');
    registry = PreviewRegistry();
    entry = await registry.open('${root.path}/index.html');
    proxy = PreviewProxy(registry: registry);
    phone = connect(proxy);
  });

  tearDown(() async {
    phone.close();
    await proxy.close();
    tmp.deleteSync(recursive: true);
  });

  String host() => '${entry.id}.afk.localhost:80';
  String get(String path, [String extra = '']) =>
      'GET $path HTTP/1.1\r\nHost: ${entry.id}.afk.localhost\r\n$extra\r\n';

  test('serves a file preview with validators', () async {
    final r = await fetch(phone, host(), get('/index.html'));
    expect(r, startsWith('HTTP/1.1 200 Connection Established'));
    expect(r, contains('HTTP/1.1 200 OK'));
    expect(r.toLowerCase(), contains('content-type: text/html'));
    expect(r.toLowerCase(), contains('etag: "'));
    expect(r.toLowerCase(), contains('cache-control: no-cache'));
    expect(r.toLowerCase(), isNot(contains('x-frame-options')));
    expect(r, endsWith('<h1>hi</h1>'));
  });

  test('a matching ETag returns 304', () async {
    final first = await fetch(phone, host(), get('/index.html'));
    final etag = RegExp(
      r'etag: ("[^"]+")',
      caseSensitive: false,
    ).firstMatch(first)!.group(1);
    final r = await fetch(
      phone,
      host(),
      get('/index.html', 'If-None-Match: $etag\r\n'),
    );
    expect(r, contains('HTTP/1.1 304 Not Modified'));
  });

  test(
    'text-like files are plain text; directories serve index.html',
    () async {
      expect(
        (await fetch(phone, host(), get('/notes.md'))).toLowerCase(),
        contains('content-type: text/plain'),
      );
      expect(await fetch(phone, host(), get('/sub/')), endsWith('sub'));
    },
  );

  test('range requests', () async {
    final r = await fetch(
      phone,
      host(),
      get('/clip.mp4', 'Range: bytes=10-19\r\n'),
    );
    expect(r, contains('HTTP/1.1 206 Partial Content'));
    expect(r.toLowerCase(), contains('content-range: bytes 10-19/100'));
    expect(r.toLowerCase(), contains('content-length: 10'));
    final bad = await fetch(
      phone,
      host(),
      get('/clip.mp4', 'Range: bytes=200-\r\n'),
    );
    expect(bad, contains('416'));
  });

  test('never reads outside the preview folder', () async {
    for (final path in [
      '/../secret.txt',
      '/%2e%2e/secret.txt',
      '/..%2fsecret.txt',
      '/escape',
      '/sub/../../secret.txt',
    ]) {
      final r = await fetch(phone, host(), get(path));
      expect(r, isNot(contains('secret\r')), reason: path);
      expect(r, isNot(endsWith('secret')), reason: path);
      expect(r, contains('404'), reason: path);
    }
    // A link that stays inside is fine.
    expect(await fetch(phone, host(), get('/inner')), endsWith('# notes'));
  });

  test('read-only', () async {
    final r = await fetch(
      phone,
      host(),
      'POST /index.html HTTP/1.1\r\nHost: ${entry.id}.afk.localhost\r\nContent-Length: 0\r\n\r\n',
    );
    expect(r, contains('405'));
  });

  test('an unknown or closed preview id is refused', () async {
    expect(
      await exchange(phone, 'CONNECT p99.afk.localhost:80 HTTP/1.1\r\n\r\n'),
      contains('404'),
    );
    registry.close(entry.id);
    expect(
      await exchange(phone, 'CONNECT ${host()} HTTP/1.1\r\n\r\n'),
      contains('404'),
    );
  });

  test('a URL preview id does not serve files', () async {
    final url = await registry.open('http://localhost:5173/');
    expect(
      await exchange(
        phone,
        'CONNECT ${url.id}.afk.localhost:80 HTTP/1.1\r\n\r\n',
      ),
      contains('404'),
    );
  });

  test('pipes to a loopback port', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      req.response.write('dev ${req.uri.path}');
      req.response.close();
    });
    final p = PreviewProxy(
      registry: registry,
      dial: (port) => Socket.connect(InternetAddress.loopbackIPv4, port),
    );
    final m = connect(p);
    final r = await fetch(
      m,
      'localhost:${server.port}',
      'GET /app HTTP/1.1\r\nHost: localhost:${server.port}\r\n\r\n',
    );
    expect(r, contains('dev /app'));
    m.close();
    await server.close(force: true);
  });

  test('WebKit video pattern: a 2-byte probe, then the whole file', () async {
    final probe = await fetch(
      phone,
      host(),
      get('/clip.mp4', 'Range: bytes=0-1\r\n'),
    );
    expect(probe.toLowerCase(), contains('content-range: bytes 0-1/100'));
    expect(probe.toLowerCase(), contains('content-length: 2'));
    final whole = await fetch(
      phone,
      host(),
      get('/clip.mp4', 'Range: bytes=0-99\r\n'),
    );
    expect(whole, contains('206 Partial Content'));
    expect(whole.toLowerCase(), contains('content-length: 100'));
    final body = whole.split('\r\n\r\n').last;
    expect(body.length, 100);
  });

  test(
    'the default dialer reaches a server bound to IPv6 loopback only',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv6, 0);
      server.listen((req) {
        req.response.write('v6');
        req.response.close();
      });
      final p = PreviewProxy(registry: registry);
      final m = connect(p);
      final r = await fetch(
        m,
        'lh.afk.localhost:${server.port}',
        'GET / HTTP/1.1\r\nHost: lh.afk.localhost:${server.port}\r\n\r\n',
      );
      expect(r, contains('v6'));
      m.close();
      await server.close(force: true);
    },
  );

  test(
    'the default dialer reaches a server bound to IPv4 loopback only',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        req.response.write('v4');
        req.response.close();
      });
      final p = PreviewProxy(registry: registry);
      final m = connect(p);
      final r = await fetch(
        m,
        'lh.afk.localhost:${server.port}',
        'GET / HTTP/1.1\r\nHost: lh.afk.localhost:${server.port}\r\n\r\n',
      );
      expect(r, contains('v4'));
      m.close();
      await server.close(force: true);
    },
  );

  test('refuses non-loopback hosts, non-CONNECT and closed ports', () async {
    expect(
      await exchange(phone, 'CONNECT example.com:443 HTTP/1.1\r\n\r\n'),
      contains('403'),
    );
    expect(
      await exchange(phone, 'CONNECT 10.0.0.1:80 HTTP/1.1\r\n\r\n'),
      contains('403'),
    );
    expect(
      await exchange(phone, 'GET http://localhost/ HTTP/1.1\r\n\r\n'),
      contains('405'),
    );
    final p = PreviewProxy(
      registry: registry,
      dial: (_) => Future.error(const SocketException('refused')),
    );
    final m = connect(p);
    expect(
      await exchange(m, 'CONNECT localhost:1 HTTP/1.1\r\n\r\n'),
      contains('502'),
    );
    m.close();
  });
}
