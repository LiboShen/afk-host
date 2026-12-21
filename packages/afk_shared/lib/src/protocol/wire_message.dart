/// Generic `{"type": ..., "data": {...}}` wire message codec.
///
/// Most data channel and signaling payload messages share this envelope
/// shape. This codec centralizes encode/decode so dispatchers no longer
/// hand-roll `jsonDecode` + cast chains, and unknown message types are
/// preserved for forward-compatible dispatch by the caller.
library;

import 'dart:convert';

import 'message_types.dart';

/// A decoded wire message: a [type] string plus a [data] object.
///
/// Unknown types are returned as-is; the dispatcher decides whether to
/// handle or ignore them.
class WireMessage {
  final String type;
  final Map<String, dynamic> data;

  const WireMessage(this.type, [this.data = const {}]);

  /// Whether this message's type starts with [prefix]
  /// (e.g. `'terminal_'`).
  bool typeStartsWith(String prefix) => type.startsWith(prefix);

  Map<String, dynamic> toJson() => {kFieldType: type, kFieldData: data};

  String encode() => WireMessageCodec.encode(type, data);

  @override
  String toString() => 'WireMessage($type)';
}

/// Encodes and decodes [WireMessage] envelopes.
abstract final class WireMessageCodec {
  /// Encode [type] and [data] as a JSON wire message string.
  static String encode(String type, [Map<String, dynamic> data = const {}]) {
    return jsonEncode({kFieldType: type, kFieldData: data});
  }

  /// Decode a JSON string into a [WireMessage].
  ///
  /// Returns `null` for input that is not a wire message: non-JSON input,
  /// non-object JSON, a missing/empty `type` field, or a `data` field that
  /// is present but not an object. A missing `data` field decodes as an
  /// empty map.
  static WireMessage? tryDecode(String json) {
    Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;

    final type = decoded[kFieldType];
    if (type is! String || type.isEmpty) return null;

    final data = decoded[kFieldData];
    if (data == null) return WireMessage(type);
    if (data is! Map<String, dynamic>) return null;

    return WireMessage(type, data);
  }
}
