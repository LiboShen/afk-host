/// Installs the PNG decoder used by Kitty graphics in host terminals.
///
/// Kitty applications may retransmit the same image whenever their TUI is
/// redrawn. Decoding a desktop-sized PNG with `package:image` takes roughly a
/// tenth of a second and libghostty's decoder callback is synchronous, so
/// repeated decodes directly stall Flutter's UI isolate. This bounded LRU
/// reuses decoded RGBA pixels while preserving full inline-image support.
library;

import 'dart:collection';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:libghostty/libghostty.dart';

/// Extra decoded-image memory retained beyond libghostty's own image store.
const int kTerminalDecodedImageCacheBytes = 48 * 1024 * 1024;

class TerminalImageDecoder {
  TerminalImageDecoder({this.maxCacheBytes = kTerminalDecodedImageCacheBytes});

  static final TerminalImageDecoder shared = TerminalImageDecoder();

  final int maxCacheBytes;
  final LinkedHashMap<_PngKey, DecodedImage> _cache = LinkedHashMap();
  int _cacheBytes = 0;
  bool _installed = false;

  int get cacheBytes => _cacheBytes;
  int get cacheEntries => _cache.length;

  /// Replace flterm's default decoder after its first controller installs it.
  void install() {
    if (_installed) return;
    _installed = true;
    LibGhostty.setPngDecoder(decode);
  }

  /// Decode PNG bytes, reusing pixels from recent identical transmissions.
  DecodedImage? decode(Uint8List bytes) {
    final key = _PngKey(bytes);
    final cached = _cache.remove(key);
    if (cached != null) {
      // Remove/reinsert to make this entry most recently used.
      _cache[key] = cached;
      return cached;
    }

    final decoded = img.decodePng(bytes);
    if (decoded == null) return null;
    final rgbaImage = decoded.convert(format: img.Format.uint8, numChannels: 4);
    final rgba = Uint8List.fromList(rgbaImage.toUint8List());
    final result = (
      width: rgbaImage.width,
      height: rgbaImage.height,
      rgba: rgba,
    );

    if (maxCacheBytes > 0 && rgba.length <= maxCacheBytes) {
      while (_cache.isNotEmpty && _cacheBytes + rgba.length > maxCacheBytes) {
        final oldestKey = _cache.keys.first;
        final oldest = _cache.remove(oldestKey)!;
        _cacheBytes -= oldest.rgba.length;
      }
      _cache[key] = result;
      _cacheBytes += rgba.length;
    }

    return result;
  }

  void clear() {
    _cache.clear();
    _cacheBytes = 0;
  }
}

/// Cheap sampled hash plus exact equality. A cryptographic digest of a 650 KiB
/// screenshot takes several milliseconds on the UI isolate; sampling narrows
/// the LRU lookup and the full comparison keeps collisions correct.
class _PngKey {
  _PngKey(this.bytes) : _hash = _sampledHash(bytes);

  final Uint8List bytes;
  final int _hash;

  @override
  int get hashCode => _hash;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _PngKey ||
        _hash != other._hash ||
        bytes.length != other.bytes.length) {
      return false;
    }
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] != other.bytes[i]) return false;
    }
    return true;
  }

  static int _sampledHash(Uint8List bytes) {
    var hash = 0x1fffffff & bytes.length;
    if (bytes.isEmpty) return hash;
    final stride = bytes.length < 64 ? 1 : bytes.length ~/ 64;
    for (var i = 0; i < bytes.length; i += stride) {
      hash = 0x1fffffff & ((hash * 31) ^ bytes[i]);
    }
    return 0x1fffffff & ((hash * 31) ^ bytes.last);
  }
}
