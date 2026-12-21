/// Verifies bounded reuse of decoded Kitty PNG image pixels.
library;

import 'dart:typed_data';

import 'package:afk_host/services/terminal_image_decoder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

Uint8List _png(int red) {
  final image = img.Image(width: 1, height: 1)
    ..setPixelRgba(0, 0, red, 0, 0, 255);
  return Uint8List.fromList(img.encodePng(image));
}

void main() {
  test('reuses RGBA pixels for an identical PNG transmission', () {
    final decoder = TerminalImageDecoder(maxCacheBytes: 16);
    final png = _png(255);

    final first = decoder.decode(png)!;
    final second = decoder.decode(png)!;

    expect(identical(second.rgba, first.rgba), isTrue);
    expect(decoder.cacheEntries, 1);
    expect(decoder.cacheBytes, 4);
  });

  test('evicts least-recently-used pixels within the byte budget', () {
    final decoder = TerminalImageDecoder(maxCacheBytes: 4);
    final firstPng = _png(255);
    final secondPng = _png(128);
    final first = decoder.decode(firstPng)!;

    decoder.decode(secondPng);
    final decodedAgain = decoder.decode(firstPng)!;

    expect(identical(decodedAgain.rgba, first.rgba), isFalse);
    expect(decoder.cacheEntries, 1);
    expect(decoder.cacheBytes, 4);
  });
}
