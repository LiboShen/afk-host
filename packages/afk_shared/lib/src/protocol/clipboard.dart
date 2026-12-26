/// Clipboard v1 control fields, bounded snapshots and typed PNG streams.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'tunnel.dart';

const kFieldClipboard = 'clipboard';
const kClipboardVersion = 1;
const kClipMaxTextBytes = 262144;
const kClipMaxPngBytes = 10000000;

const kClipCaps = 'clip_caps';
const kClipGet = 'clip_get';
const kClipItem = 'clip_item';
const kClipPut = 'clip_put';
const kClipOffer = 'clip_offer';
const kClipReady = 'clip_ready';
const kClipStaged = 'clip_staged';
const kClipCommit = 'clip_commit';
const kClipCancel = 'clip_cancel';
const kClipResult = 'clip_result';

/// Directions are from the client's perspective. PNG also needs a live tunnel.
class ClipCaps {
  const ClipCaps({
    this.put = const {'text', 'png'},
    this.get = const {'text', 'png'},
    this.maxTextBytes = kClipMaxTextBytes,
    this.maxPngBytes = kClipMaxPngBytes,
    this.pasteCurrent = false,
  });

  final Set<String> put;
  final Set<String> get;
  final int maxTextBytes;
  final int maxPngBytes;
  final bool pasteCurrent;

  Map<String, dynamic> toJson() => {
    'v': kClipboardVersion,
    'put': put.toList(),
    'get': get.toList(),
    'maxTextBytes': maxTextBytes,
    'maxPngBytes': maxPngBytes,
    'pasteCurrent': pasteCurrent,
  };

  static ClipCaps? tryParse(Map<String, dynamic> data) {
    final version = data['v'];
    final put = data['put'];
    final get = data['get'];
    final text = data['maxTextBytes'];
    final png = data['maxPngBytes'];
    final paste = data['pasteCurrent'];
    if (version is! int ||
        version != kClipboardVersion ||
        put is! List ||
        put.any((format) => format is! String) ||
        get is! List ||
        get.any((format) => format is! String) ||
        text is! int ||
        text <= 0 ||
        png is! int ||
        png <= 0 ||
        (paste != null && paste is! bool)) {
      return null;
    }
    const formats = {'text', 'png'};
    return ClipCaps(
      put: Set.unmodifiable(formats.where(put.contains)),
      get: Set.unmodifiable(formats.where(get.contains)),
      maxTextBytes: min(text, kClipMaxTextBytes),
      maxPngBytes: min(png, kClipMaxPngBytes),
      pasteCurrent: paste == true,
    );
  }
}

/// Only fixed reasons and measured sizes may cross the wire, never OS errors.
class ClipFailure implements Exception {
  const ClipFailure(
    this.status, {
    this.reason,
    this.metric,
    this.actual,
    this.limit,
    this.lowerBound = false,
  });

  final String status;
  final String? reason;
  final String? metric;
  final int? actual;
  final int? limit;
  final bool lowerBound;

  static ClipFailure fromJson(Map<String, dynamic> data) {
    if (data['status'] == 'unreadable') {
      final reason = data['reason'];
      return ClipFailure(
        'unreadable',
        reason: reason == 'private' || reason == 'unsupported' ? reason : null,
      );
    }
    if (data case {
      'status': 'too_large',
      'metric': String metric,
      'actual': int actual,
      'limit': int limit,
    }) {
      const metrics = {'textBytes', 'pngBytes', 'sourceBytes', 'sourcePixels'};
      if (metrics.contains(metric) && limit > 0 && actual > limit) {
        return ClipFailure(
          'too_large',
          metric: metric,
          actual: actual,
          limit: limit,
          lowerBound: data['lowerBound'] == true,
        );
      }
    }
    return const ClipFailure('failed');
  }

  Map<String, dynamic> toJson() {
    final safe = fromJson({
      'status': status,
      'reason': reason,
      'metric': metric,
      'actual': actual,
      'limit': limit,
      'lowerBound': lowerBound,
    });
    return {
      'status': safe.status,
      if (safe.reason != null) 'reason': safe.reason,
      if (safe.metric != null) 'metric': safe.metric,
      if (safe.actual != null) 'actual': safe.actual,
      if (safe.limit != null) 'limit': safe.limit,
      if (safe.lowerBound) 'lowerBound': true,
    };
  }
}

/// A transfer descriptor, not proof of the actual image size or dimensions.
class ClipPng {
  const ClipPng({
    required this.bytes,
    required this.width,
    required this.height,
  });

  final int bytes;
  final int width;
  final int height;

  bool get _valid =>
      bytes > 0 &&
      bytes <= kClipMaxPngBytes &&
      width > 0 &&
      width <= 4096 &&
      height > 0 &&
      height <= 4096 &&
      width * height <= 12000000;

  Map<String, dynamic> toJson() => {
    'bytes': bytes,
    'width': width,
    'height': height,
  };

  static ClipPng? tryParse(Object? raw) {
    if (raw case {
      'bytes': int bytes,
      'width': int width,
      'height': int height,
    }) {
      final png = ClipPng(bytes: bytes, width: width, height: height);
      if (png._valid) return png;
    }
    return null;
  }
}

/// One snapshot. The native adapter must also decode PNGs before use.
class ClipItem {
  const ClipItem.text(String value) : text = value, bytes = null, png = null;
  ClipItem.png(Uint8List data, int width, int height)
    : text = null,
      bytes = data,
      png = ClipPng(bytes: data.length, width: width, height: height);

  final String? text;
  final Uint8List? bytes;
  final ClipPng? png;
  String get format => text == null ? 'png' : 'text';

  void validate({
    int maxTextBytes = kClipMaxTextBytes,
    int maxPngBytes = kClipMaxPngBytes,
  }) {
    if (text case final value?) {
      const unsupported = ClipFailure('unreadable', reason: 'unsupported');
      if (value.isEmpty) throw unsupported;
      // Encoding directly would silently replace unpaired UTF-16 surrogates.
      var length = 0;
      for (final rune in value.runes) {
        if (rune == 0 || (rune >= 0xd800 && rune <= 0xdfff)) throw unsupported;
        length += switch (rune) {
          < 0x80 => 1,
          < 0x800 => 2,
          < 0x10000 => 3,
          _ => 4,
        };
      }
      _checkSize('textBytes', length, min(maxTextBytes, kClipMaxTextBytes));
    } else {
      _checkSize('pngBytes', bytes!.length, min(maxPngBytes, kClipMaxPngBytes));
      if (!png!._valid || !_matchesPng(bytes!, png!)) {
        throw const ClipFailure('failed');
      }
    }
  }
}

void _checkSize(String metric, int actual, int limit) {
  if (limit <= 0) throw const ClipFailure('failed');
  if (actual > limit) {
    throw ClipFailure(
      'too_large',
      metric: metric,
      actual: actual,
      limit: limit,
    );
  }
}

/// Bound the native decoder's input to one still PNG with matching IHDR.
/// Decoding compressed pixels is deliberately left to the platform.
bool _matchesPng(Uint8List bytes, ClipPng png) {
  final data = ByteData.sublistView(bytes);
  if (bytes.length < 33 ||
      data.getUint32(0) != 0x89504e47 ||
      data.getUint32(4) != 0x0d0a1a0a ||
      data.getUint32(8) != 13 ||
      data.getUint32(12) != 0x49484452 || // IHDR
      data.getUint32(16) != png.width ||
      data.getUint32(20) != png.height ||
      bytes[26] != 0 ||
      bytes[27] != 0 ||
      bytes[28] > 1) {
    return false;
  }
  // Reject impossible colour type / bit depth pairs before decoding scanlines.
  final depth = bytes[24];
  final validDepth = switch (bytes[25]) {
    0 => const {1, 2, 4, 8, 16}.contains(depth),
    3 => const {1, 2, 4, 8}.contains(depth),
    2 || 4 || 6 => depth == 8 || depth == 16,
    _ => false,
  };
  if (!validDepth) return false;
  var hasData = false;
  var offset = 33;
  while (offset + 12 <= bytes.length) {
    final size = data.getUint32(offset);
    final type = data.getUint32(offset + 4);
    offset += 12 + size; // length, type, contents, CRC
    switch (type) {
      case 0x49484452: // IHDR
      case 0x6163544c: // acTL
      case 0x6663544c: // fcTL
      case 0x66644154: // fdAT
        return false;
      case 0x49444154: // IDAT
        if (size > 0) hasData = true;
      case 0x49454e44: // IEND
        return hasData && size == 0 && offset == bytes.length;
    }
  }
  return false;
}

abstract interface class ClipBoardAdapter {
  Future<ClipItem> read();
  Future<void> write(ClipItem item);

  /// Decode without publishing, so a host can safely stage an upload.
  Future<void> validatePng(ClipItem item);
}

/// Common codec for the native item adapters. Flutter channel calls live in
/// each runner, so the shared protocol doesn't depend on a Flutter engine.
abstract class NativeClipboardAdapter implements ClipBoardAdapter {
  const NativeClipboardAdapter();

  Future<Object?> invoke(String method, [Map<String, Object>? arguments]);

  @override
  Future<ClipItem> read() async {
    final result = await invoke('read');
    return switch (result) {
      {'text': final String text} => ClipItem.text(text),
      {
        'png': final Uint8List bytes,
        'width': final int w,
        'height': final int h,
      } =>
        ClipItem.png(bytes, w, h),
      _ => throw const ClipFailure('unreadable'),
    };
  }

  Map<String, Object> _image(ClipItem item) => {
    'png': item.bytes!,
    'width': item.png!.width,
    'height': item.png!.height,
  };

  @override
  Future<void> validatePng(ClipItem item) async {
    await invoke('validatePng', _image(item));
  }

  @override
  Future<void> write(ClipItem item) async {
    await invoke(
      'write',
      item.text == null ? _image(item) : {'text': item.text!},
    );
  }
}

bool isClipToken(Object? token) =>
    token is String &&
    token.isNotEmpty &&
    token.length <= 64 &&
    token.codeUnits.every((c) => c >= 0x21 && c <= 0x7e);

/// Typed tunnel open. The host must still match and consume the reservation.
class ClipOpen {
  const ClipOpen(this.id, this.token);

  final int id;
  final String token;

  Uint8List encode() {
    if (id <= 0 || !isClipToken(token)) throw const ClipFailure('failed');
    return utf8.encode(
      jsonEncode({'kind': kFieldClipboard, 'id': id, 'token': token}),
    );
  }

  static ClipOpen? tryDecode(Uint8List payload) {
    if (payload.isEmpty || payload.length > kTunnelMaxPayload) return null;
    try {
      if (jsonDecode(utf8.decode(payload)) case {
        'kind': kFieldClipboard,
        'id': int id,
        'token': String token,
      } when id > 0 && isClipToken(token)) {
        return ClipOpen(id, token);
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}

/// Pace the sending half. The caller separately drains the empty return half.
Future<void> sendClipPng(
  TunnelStream stream,
  Uint8List bytes, {
  void Function(int transferred)? onProgress,
}) async {
  if (bytes.isEmpty || bytes.length > kClipMaxPngBytes) {
    throw const ClipFailure('failed');
  }
  for (var offset = 0; offset < bytes.length; offset += kTunnelMaxPayload) {
    final end = min(offset + kTunnelMaxPayload, bytes.length);
    await stream.write(Uint8List.sublistView(bytes, offset, end));
    if (!stream.canWrite) throw const ClipFailure('failed');
    onProgress?.call(end);
  }
  stream.end();
  if (stream.isTerminated) throw const ClipFailure('failed');
}

/// Require exact length and clean EOF; a reset also closes [TunnelStream.input].
Future<ClipItem> receiveClipPng(
  TunnelStream stream,
  ClipPng png, {
  void Function(int transferred)? onProgress,
}) async {
  const failed = ClipFailure('failed');
  if (!png._valid || stream.isTerminated) throw failed;
  final bytes = Uint8List(png.bytes);
  var offset = 0;
  await for (final chunk in stream.input) {
    if (stream.isTerminated || chunk.length > png.bytes - offset) throw failed;
    bytes.setAll(offset, chunk);
    offset += chunk.length;
    onProgress?.call(offset);
  }
  if (stream.isTerminated || offset != png.bytes) throw failed;
  return ClipItem.png(bytes, png.width, png.height)..validate();
}
