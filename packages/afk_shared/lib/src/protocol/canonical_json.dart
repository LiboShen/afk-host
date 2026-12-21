/// Canonical JSON serializer for deterministic message signing.
///
/// Uses sorted map keys at every nesting level, producing byte-identical
/// output for the same logical object. The Go signaling server must match
/// this ordering for cross-platform signature verification.
///
/// Wire contracts must treat the JSON object as opaque; only the canonical
/// string is signed, never a re-serialization.
library;

import 'dart:convert';

/// Serialize [value] to canonical JSON with recursively sorted keys.
///
/// - Map keys are sorted lexicographically.
/// - Lists preserve element order.
/// - Primitives (null, bool, num, String) are encoded by [jsonEncode].
String canonicalJsonEncode(dynamic value) {
  return jsonEncode(_sortValue(value));
}

/// Recursively sort map keys in [value].
dynamic _sortValue(dynamic value) {
  if (value is Map) {
    final entries = value.entries.toList()
      ..sort((a, b) => a.key.toString().compareTo(b.key.toString()));
    final sorted = <String, dynamic>{};
    for (final entry in entries) {
      sorted[entry.key.toString()] = _sortValue(entry.value);
    }
    return sorted;
  } else if (value is List) {
    return value.map(_sortValue).toList();
  }
  return value;
}
