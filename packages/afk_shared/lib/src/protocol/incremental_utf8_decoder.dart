/// Stateful UTF-8 decoding for byte streams split at arbitrary boundaries.
library;

import 'dart:convert';

/// Incrementally decodes UTF-8 without treating each input chunk as a complete
/// string.
///
/// A decoder instance represents one ordered byte stream. Incomplete code
/// points are retained until later [add] calls provide the remaining bytes.
/// Calling [close] flushes any final incomplete sequence according to
/// [allowMalformed].
final class IncrementalUtf8Decoder {
  late final ByteConversionSink _byteSink;
  bool _isClosed = false;

  IncrementalUtf8Decoder({
    required void Function(String text) onText,
    bool allowMalformed = false,
  }) {
    _byteSink = Utf8Decoder(
      allowMalformed: allowMalformed,
    ).startChunkedConversion(_CallbackStringSink(onText));
  }

  /// Adds the next ordered byte chunk.
  void add(List<int> bytes) {
    if (_isClosed) {
      throw StateError('Cannot add bytes after the decoder is closed');
    }
    _byteSink.add(bytes);
  }

  /// Finishes the stream and flushes any incomplete trailing sequence.
  void close() {
    if (_isClosed) return;
    _isClosed = true;
    _byteSink.close();
  }
}

class _CallbackStringSink implements Sink<String> {
  final void Function(String text) _onText;

  _CallbackStringSink(this._onText);

  @override
  void add(String text) {
    if (text.isNotEmpty) _onText(text);
  }

  @override
  void close() {}
}
