/// The host's list of open previews, shared by every connected phone.
///
/// Like terminal sessions, the list lives as long as the host app: a phone
/// that restarts gets it back on reconnect, and a host restart clears it.
/// An entry is a loopback URL or a file; a file entry's id names the only
/// folder its preview may read (see `preview_file_server.dart`).
library;

import 'dart:io';

import 'package:afk_shared/afk_shared.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// Thrown by [PreviewRegistry.open] with one of the `kPreviewError*` codes.
class PreviewOpenException implements Exception {
  const PreviewOpenException(this.code, this.message);
  final String code;
  final String message;

  @override
  String toString() => message;
}

/// Where to resolve a relative path from: the shell's reported working
/// directory, else the shell process's actual one, else home.
typedef WorkingDirectoryLookup = Future<String?> Function(int? sid);

class PreviewRegistry extends ChangeNotifier {
  PreviewRegistry({WorkingDirectoryLookup? workingDirectory})
    : _workingDirectory = workingDirectory ?? ((_) async => null);

  static final shared = PreviewRegistry();

  WorkingDirectoryLookup _workingDirectory;
  final _entries = <PreviewEntry>[];
  int _nextId = 1;

  /// Set once by the session manager, which knows the terminal sessions.
  set workingDirectory(WorkingDirectoryLookup lookup) =>
      _workingDirectory = lookup;

  List<PreviewEntry> get entries => List.unmodifiable(_entries);

  PreviewEntry? entry(String id) =>
      _entries.where((e) => e.id == id).firstOrNull;

  /// The folder a file preview may read, or null if [id] is not a file entry.
  String? fileRoot(String id) {
    final e = entry(id);
    return e == null || e.kind != PreviewKind.file ? null : p.dirname(e.target);
  }

  /// Adds [target] (a loopback URL, `file:` URL or path) and returns its
  /// entry, or the existing entry for the same URL or file.
  Future<PreviewEntry> open(String target, {int? sid}) async {
    final kind = classifyLinkTarget(target);
    switch (kind) {
      case LinkTargetKind.loopback:
        final uri = normalizeLoopbackUrl(Uri.parse(target.trim()))!;
        final url = uri.toString();
        return _existing(PreviewKind.url, url) ??
            _add(
              PreviewKind.url,
              url,
              previewLoopbackUrl(uri).toString(),
              _urlTitle(uri),
            );
      case LinkTargetKind.file:
        final path = await _resolveFile(target.trim(), sid);
        final name = p.basename(path);
        return _existing(PreviewKind.file, path) ??
            _add(PreviewKind.file, path, null, name);
      case LinkTargetKind.external:
      case LinkTargetKind.unsupported:
        throw const PreviewOpenException(
          kPreviewErrorUnsupported,
          'Only local links can be previewed',
        );
    }
  }

  bool close(String id) {
    final before = _entries.length;
    _entries.removeWhere((e) => e.id == id);
    if (_entries.length == before) return false;
    notifyListeners();
    return true;
  }

  /// Clears every entry, for tests.
  @visibleForTesting
  void reset() {
    _entries.clear();
    _nextId = 1;
    notifyListeners();
  }

  PreviewEntry? _existing(PreviewKind kind, String target) =>
      _entries.where((e) => e.kind == kind && e.target == target).firstOrNull;

  PreviewEntry _add(
    PreviewKind kind,
    String target,
    String? url,
    String title,
  ) {
    final id = 'p${_nextId++}';
    final entry = PreviewEntry(
      id: id,
      kind: kind,
      target: target,
      url: url ?? fileUrl(id, p.basename(target)),
      title: title,
    );
    _entries.add(entry);
    notifyListeners();
    return entry;
  }

  /// `http://<id>.afk.localhost/<name>` for a file entry.
  static String fileUrl(String id, String name) => Uri(
    scheme: 'http',
    host: '$id.$kPreviewFileDomain',
    pathSegments: [name],
  ).toString();

  static String _urlTitle(Uri uri) {
    final port = uri.hasPort ? ':${uri.port}' : '';
    final path = uri.path == '/' || uri.path.isEmpty ? '' : uri.path;
    return '${uri.host}$port$path';
  }

  Future<String> _resolveFile(String target, int? sid) async {
    var path = target;
    final uri = Uri.tryParse(target);
    if (uri != null && uri.scheme == 'file') {
      path = uri.toFilePath();
    } else if (path == '~' || path.startsWith('~/')) {
      path = p.join(_home, path.substring(path.length == 1 ? 1 : 2));
    }
    if (p.isRelative(path)) {
      final base = await _workingDirectory(sid) ?? _home;
      path = p.join(base, path);
    }
    path = p.normalize(path);
    var type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.directory) {
      final index = p.join(path, 'index.html');
      if (FileSystemEntity.typeSync(index) == FileSystemEntityType.file) {
        path = index;
        type = FileSystemEntityType.file;
      }
    }
    if (type != FileSystemEntityType.file) {
      throw PreviewOpenException(
        kPreviewErrorNotFound,
        'Not found: ${p.basename(path)}',
      );
    }
    return File(path).resolveSymbolicLinksSync();
  }

  static String get _home =>
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      Directory.current.path;
}
