/// Tests the host preview list: target resolution, de-duplication, ids,
/// and the list pushed to phones by [PreviewControl].
library;

import 'dart:convert';
import 'dart:io';

import 'package:afk_host/services/preview_control.dart';
import 'package:afk_host/services/preview_registry.dart';
import 'package:afk_shared/afk_shared.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  late String root;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('afk_registry_');
    root = tmp.resolveSymbolicLinksSync();
    Directory('$root/demo').createSync();
    File('$root/demo/index.html').writeAsStringSync('x');
    File('$root/demo/a b.png').writeAsStringSync('x');
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('resolves absolute, file: and relative paths to one entry', () async {
    final registry = PreviewRegistry(workingDirectory: (_) async => root);
    final a = await registry.open('$root/demo/index.html');
    final b = await registry.open(Uri.file('$root/demo/index.html').toString());
    final c = await registry.open('demo/index.html');
    final d = await registry.open('./demo');
    expect([b.id, c.id, d.id], everyElement(a.id));
    expect(a.kind, PreviewKind.file);
    expect(a.url, 'http://${a.id}.afk.localhost/index.html');
    expect(registry.fileRoot(a.id), p.join(root, 'demo'));
    expect(registry.entries, hasLength(1));
  });

  test('file names are URL-encoded', () async {
    final registry = PreviewRegistry();
    final e = await registry.open('$root/demo/a b.png');
    expect(e.url, endsWith('/a%20b.png'));
    expect(e.title, 'a b.png');
  });

  test('loopback URLs are normalized and de-duplicated', () async {
    final registry = PreviewRegistry();
    final a = await registry.open('http://0.0.0.0:5173/');
    final b = await registry.open('http://127.0.0.1:5173/');
    expect(b.id, a.id);
    expect(a.target, 'http://localhost:5173/');
    expect(a.url, 'http://lh.afk.localhost:5173/');
    expect(a.title, 'localhost:5173');
    expect(registry.fileRoot(a.id), isNull);
  });

  test('refuses missing files and public URLs', () async {
    final registry = PreviewRegistry();
    expect(
      () => registry.open('$root/nope.html'),
      throwsA(
        isA<PreviewOpenException>().having(
          (e) => e.code,
          'code',
          kPreviewErrorNotFound,
        ),
      ),
    );
    expect(
      () => registry.open('https://example.com'),
      throwsA(
        isA<PreviewOpenException>().having(
          (e) => e.code,
          'code',
          kPreviewErrorUnsupported,
        ),
      ),
    );
  });

  test('ids are never reused after close', () async {
    final registry = PreviewRegistry();
    final a = await registry.open('http://localhost:1/');
    expect(registry.close(a.id), isTrue);
    expect(registry.close(a.id), isFalse);
    final b = await registry.open('http://localhost:1/');
    expect(b.id, isNot(a.id));
  });

  test('PreviewControl replies and pushes list changes', () async {
    final registry = PreviewRegistry();
    final sent = <Map<String, dynamic>>[];
    final control = PreviewControl(
      deviceId: 'phone',
      registry: registry,
      send: (m) => sent.add(jsonDecode(m) as Map<String, dynamic>),
    );
    control.handle({
      'type': kPreviewOpen,
      'data': {'reqId': 7, 'target': 'http://localhost:3000/'},
    });
    await Future<void>.delayed(Duration.zero);
    final reply = sent.firstWhere((m) => m['type'] == kPreviewOpen);
    expect(reply['data']['reqId'], 7);
    expect(reply['data']['ok'], isTrue);
    final id = reply['data']['entry']['id'] as String;
    expect(sent.where((m) => m['type'] == kPreviewList), isNotEmpty);

    sent.clear();
    control.handle({
      'type': kPreviewClose,
      'data': {'id': id},
    });
    expect(sent.single['type'], kPreviewList);
    expect(sent.single['data']['entries'], isEmpty);

    sent.clear();
    control.handle({
      'type': kPreviewOpen,
      'data': {'reqId': 8, 'target': '$root/missing'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(sent.single['data']['ok'], isFalse);
    expect(sent.single['data']['error'], kPreviewErrorNotFound);

    control.dispose();
    sent.clear();
    await registry.open('http://localhost:4000/');
    expect(sent, isEmpty);
    expect(control.handle({'type': 'terminal_list'}), isFalse);
  });
}
