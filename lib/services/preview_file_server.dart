/// Answers file-preview requests from one preview's folder, read-only.
///
/// A request path is decoded once, joined to the root, and resolved through
/// symbolic links; it is served only if the result is still inside the root.
/// No directory listings. Responses carry validators so a reload is a cheap
/// `304`, and range requests work so video can seek.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

const _textTypes = {
  'md', 'markdown', 'txt', 'log', 'json', 'yaml', 'yml', 'toml', 'csv', //
  'ts', 'tsx', 'jsx', 'py', 'rb', 'go', 'rs', 'swift', 'kt', 'java', 'c',
  'h', 'cc', 'cpp', 'hpp', 'sh', 'zsh', 'dart', 'sql', 'diff', 'patch',
  'ini', 'conf', 'env', 'lock', 'xml',
};

const _mimeTypes = {
  'html': 'text/html; charset=utf-8',
  'htm': 'text/html; charset=utf-8',
  'css': 'text/css; charset=utf-8',
  'js': 'text/javascript; charset=utf-8',
  'mjs': 'text/javascript; charset=utf-8',
  'svg': 'image/svg+xml',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'avif': 'image/avif',
  'ico': 'image/x-icon',
  'bmp': 'image/bmp',
  'heic': 'image/heic',
  'pdf': 'application/pdf',
  'mp4': 'video/mp4',
  'm4v': 'video/mp4',
  'mov': 'video/quicktime',
  'webm': 'video/webm',
  'mp3': 'audio/mpeg',
  'm4a': 'audio/mp4',
  'wav': 'audio/wav',
  'ogg': 'audio/ogg',
  'woff': 'font/woff',
  'woff2': 'font/woff2',
  'ttf': 'font/ttf',
  'otf': 'font/otf',
  'wasm': 'application/wasm',
};

/// `Content-Type` for a file name.
String previewContentType(String path) {
  final ext = p.extension(path).toLowerCase().replaceFirst('.', '');
  if (_textTypes.contains(ext)) return 'text/plain; charset=utf-8';
  return _mimeTypes[ext] ?? 'application/octet-stream';
}

/// The file [requestPath] names inside [root], or null if it does not exist,
/// is not a regular file, or resolves outside [root]. [root] must already be
/// a real path.
File? resolvePreviewFile(String root, List<String> segments) {
  if (segments.any((s) => s == '..' || s.contains('/') || s.contains('\\'))) {
    return null;
  }
  var path = p.joinAll([root, ...segments.where((s) => s.isNotEmpty)]);
  if (FileSystemEntity.typeSync(path) == FileSystemEntityType.directory) {
    path = p.join(path, 'index.html');
  }
  final String real;
  try {
    real = File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return null;
  }
  if (!p.isWithin(root, real)) return null;
  if (FileSystemEntity.typeSync(real, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  return File(real);
}

/// Serves [request] from [root], the real path of the preview's folder.
Future<void> servePreviewFile(HttpRequest request, String root) async {
  final response = request.response;
  response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
  if (request.method != 'GET' && request.method != 'HEAD') {
    response.statusCode = HttpStatus.methodNotAllowed;
    response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
    await response.close();
    return;
  }
  final file = resolvePreviewFile(root, request.uri.pathSegments);
  if (file == null) {
    response.statusCode = HttpStatus.notFound;
    response.headers.contentType = ContentType.text;
    response.write('Not found');
    await response.close();
    return;
  }
  final FileStat stat;
  try {
    stat = file.statSync();
  } on FileSystemException {
    response.statusCode = HttpStatus.notFound;
    await response.close();
    return;
  }
  final size = stat.size;
  final modified = stat.modified;
  final etag =
      '"${modified.microsecondsSinceEpoch.toRadixString(36)}-'
      '${size.toRadixString(36)}"';
  final headers = response.headers
    ..set(HttpHeaders.contentTypeHeader, previewContentType(file.path))
    ..set(HttpHeaders.etagHeader, etag)
    ..set(HttpHeaders.lastModifiedHeader, HttpDate.format(modified))
    ..set(HttpHeaders.acceptRangesHeader, 'bytes');

  final ifNoneMatch = request.headers.value(HttpHeaders.ifNoneMatchHeader);
  if (ifNoneMatch != null &&
      ifNoneMatch.split(',').any((t) => t.trim() == etag)) {
    response.statusCode = HttpStatus.notModified;
    await response.close();
    return;
  }

  var start = 0;
  var end = size - 1;
  final range = request.headers.value(HttpHeaders.rangeHeader);
  final match = range == null
      ? null
      : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
  if (match != null && size > 0) {
    final a = match.group(1)!;
    final b = match.group(2)!;
    if (a.isEmpty && b.isNotEmpty) {
      start = size - int.parse(b).clamp(0, size);
    } else if (a.isNotEmpty) {
      start = int.parse(a);
      if (b.isNotEmpty) end = int.parse(b).clamp(0, size - 1);
    }
    if (start > end || start >= size) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size');
      await response.close();
      return;
    }
    response.statusCode = HttpStatus.partialContent;
    headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$size');
  }
  final length = size == 0 ? 0 : end - start + 1;
  headers.contentLength = length;
  if (request.method == 'HEAD' || length == 0) {
    await response.close();
    return;
  }
  await response.addStream(file.openRead(start, end + 1));
  await response.close();
}
