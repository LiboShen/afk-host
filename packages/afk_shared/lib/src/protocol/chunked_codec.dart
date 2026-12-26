/// Transport-agnostic chunked message codec.
///
/// Splits large messages into fixed-size chunks (UTF-8 byte aware) and
/// reassembles them. The caller is responsible for sending chunks over
/// whatever transport they choose (RTC data channel, WebSocket, etc.).
///
/// Wire format (JSON envelope):
/// ```json
/// {"msgId": "a1b2c3d4", "index": 0, "total": 3, "payload": "..."}
/// ```
///
/// The codec is stateless between messages; use [MessageReassembler] for
/// out-of-order/retry-tolerant reassembly at the receiving side.
library;

import 'dart:convert';

import 'constants.dart';
import 'protocol_log.dart';

/// A chunk envelope failed schema validation (wrong types, bad ranges).
///
/// Distinct from [ChunkLimitExceeded]: this means the envelope is malformed,
/// not merely too large.
class InvalidChunkEnvelope implements Exception {
  final String reason;
  InvalidChunkEnvelope(this.reason);
  @override
  String toString() => 'InvalidChunkEnvelope: $reason';
}

/// Payload too large after applying per-message limits.
class ChunkLimitExceeded implements Exception {
  final String reason;
  ChunkLimitExceeded(this.reason);
  @override
  String toString() => 'ChunkLimitExceeded: $reason';
}

/// A validated chunk envelope.
///
/// Construct via [ChunkEnvelope.parse] (decoded map) or
/// [ChunkEnvelope.parseJson] (raw JSON string). Both validate every field
/// before any allocation happens at the reassembly layer.
class ChunkEnvelope {
  final String msgId;
  final int index;
  final int total;
  final String payload;

  /// UTF-8 byte length of [payload], computed once at parse time.
  final int payloadBytes;

  ChunkEnvelope._({
    required this.msgId,
    required this.index,
    required this.total,
    required this.payload,
    required this.payloadBytes,
  });

  /// Parse and validate a decoded chunk envelope map.
  ///
  /// [maxPayloadBytes] defaults to [kMaxChunkPayloadBytes], the legacy-safe
  /// ceiling. Receivers that have negotiated strict chunking may pass
  /// [kChunkSize] instead.
  ///
  /// Throws [InvalidChunkEnvelope] for malformed envelopes and
  /// [ChunkLimitExceeded] for limit breaches.
  factory ChunkEnvelope.parse(
    Map<String, dynamic> json, {
    int maxPayloadBytes = kMaxChunkPayloadBytes,
  }) {
    final msgId = json['msgId'];
    final index = json['index'];
    final total = json['total'];
    final payload = json['payload'];

    if (msgId is! String ||
        index is! int ||
        total is! int ||
        payload is! String) {
      throw InvalidChunkEnvelope('Missing or mistyped envelope fields');
    }
    if (msgId.isEmpty || msgId.length > kMaxMsgIdLength) {
      throw InvalidChunkEnvelope(
        'msgId length must be 1..$kMaxMsgIdLength (got ${msgId.length})',
      );
    }
    if (total < 1) {
      throw InvalidChunkEnvelope('total must be >= 1 (got $total)');
    }
    if (total > kMaxChunksPerMessage) {
      throw ChunkLimitExceeded(
        'Envelope claims $total chunks (max $kMaxChunksPerMessage)',
      );
    }
    if (index < 0 || index >= total) {
      throw InvalidChunkEnvelope('index $index out of range for total $total');
    }

    final payloadBytes = utf8.encode(payload).length;
    if (payloadBytes > maxPayloadBytes) {
      throw ChunkLimitExceeded(
        'Chunk payload $payloadBytes bytes exceeds limit $maxPayloadBytes',
      );
    }

    return ChunkEnvelope._(
      msgId: msgId,
      index: index,
      total: total,
      payload: payload,
      payloadBytes: payloadBytes,
    );
  }

  /// Decode a JSON string and parse it as a chunk envelope.
  ///
  /// Throws [InvalidChunkEnvelope] for non-JSON input, non-object JSON, or
  /// malformed envelopes, and [ChunkLimitExceeded] for limit breaches.
  factory ChunkEnvelope.parseJson(
    String json, {
    int maxPayloadBytes = kMaxChunkPayloadBytes,
  }) {
    Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      // FormatException includes a source excerpt, potentially clipboard data.
      throw InvalidChunkEnvelope('Not valid JSON');
    }
    if (decoded is! Map<String, dynamic>) {
      throw InvalidChunkEnvelope('Chunk envelope is not a JSON object');
    }
    return ChunkEnvelope.parse(decoded, maxPayloadBytes: maxPayloadBytes);
  }

  Map<String, dynamic> toJson() => buildChunkEnvelope(
    msgId: msgId,
    index: index,
    total: total,
    payload: payload,
  );
}

/// Split [message] into a list of chunk payload strings.
///
/// Count UTF-8 bytes after escaping the payload inside the JSON envelope.
/// Substring boundaries preserve a U+FEFF at the start of a chunk, which a
/// fresh UTF-8 decode would otherwise discard as a byte-order mark.
///
/// Throws [ChunkLimitExceeded] if the chunk count would exceed
/// [kMaxChunksPerMessage].
List<String> splitIntoChunks(String message) {
  if (message.isEmpty) return [''];

  final chunks = <String>[];
  var offset = 0;
  while (offset < message.length) {
    if (chunks.length == kMaxChunksPerMessage) {
      throw ChunkLimitExceeded('Message exceeds $kMaxChunksPerMessage chunks');
    }
    final end = _chunkEnd(message, offset);
    chunks.add(message.substring(offset, end));
    offset = end;
  }
  return chunks;
}

int _chunkEnd(String message, int offset) {
  final runes = RuneIterator.at(message, offset);
  var remaining = kChunkSize;
  while (runes.moveNext()) {
    remaining -= switch (runes.current) {
      < 0x20 => 6, // At most \uXXXX.
      0x22 || 0x5c => 2, // Double quote or backslash.
      < 0x80 => 1,
      < 0x800 => 2,
      < 0x10000 => 3,
      _ => 4,
    };
    if (remaining < 0) return runes.rawIndex;
  }
  return message.length;
}

/// Reassemble chunk payloads in order.
///
/// This is a simple join — only use when chunks are known to be received
/// in order (e.g., reliable ordered channel). For unordered delivery, use
/// [MessageReassembler].
String reassembleChunks(List<String> chunks) {
  return chunks.join();
}

/// Build a single chunk envelope map.
Map<String, dynamic> buildChunkEnvelope({
  required String msgId,
  required int index,
  required int total,
  required String payload,
}) {
  return {'msgId': msgId, 'index': index, 'total': total, 'payload': payload};
}

/// Determine whether [message] needs chunking.
bool needsChunking(String message) {
  if (message.length <= kChunkSize ~/ 6) return false;
  return message.length > kChunkSize || _chunkEnd(message, 0) < message.length;
}

/// Internal bookkeeping for one in-flight message assembly.
class _PendingMessage {
  final int total;
  final List<String?> chunks;
  final DateTime startedAt;
  int receivedCount = 0;
  int receivedBytes = 0;

  _PendingMessage(this.total, this.startedAt)
    : chunks = List.filled(total, null);
}

/// Reassembles chunked messages with support for out-of-order arrival
/// and duplicate chunks (idempotent).
///
/// All envelopes are validated before any allocation: malformed envelopes
/// throw [InvalidChunkEnvelope], limit breaches throw [ChunkLimitExceeded].
/// Duplicate chunks return `null` without double-counting bytes.
///
/// Automatically cleans up incomplete messages after [kAssemblyTimeout].
class MessageReassembler {
  /// Optional app-owned destination for protocol diagnostics.
  final ProtocolLogSink? onLog;

  final DateTime Function() _now;
  final Map<String, _PendingMessage> _pending = {};
  int _totalPendingBytes = 0;

  MessageReassembler({this.onLog, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  /// Process a decoded chunk envelope map.
  ///
  /// Returns the complete message string when all chunks have arrived,
  /// or `null` if more chunks are expected (or the chunk was a duplicate).
  String? processChunk(Map<String, dynamic> envelopeJson) {
    return processEnvelope(ChunkEnvelope.parse(envelopeJson));
  }

  /// Decode and process a raw JSON chunk envelope string.
  String? processChunkJson(String json) {
    return processEnvelope(ChunkEnvelope.parseJson(json));
  }

  /// Process an already-validated [ChunkEnvelope].
  String? processEnvelope(ChunkEnvelope envelope) {
    // Fast path: single-chunk message (vast majority of messages).
    if (envelope.total == 1) {
      return envelope.payload;
    }

    final pending = _pending[envelope.msgId];

    if (pending != null) {
      // An existing assembly must agree on the declared chunk count.
      if (pending.total != envelope.total) {
        throw InvalidChunkEnvelope(
          'msgId ${envelope.msgId}: total changed from '
          '${pending.total} to ${envelope.total}',
        );
      }
      // Duplicate chunk (retry): ignore without double-counting.
      if (pending.chunks[envelope.index] != null) {
        return null;
      }
    } else {
      if (_pending.length >= kMaxPendingMessages) {
        throw ChunkLimitExceeded(
          'Too many pending messages (${_pending.length} >= $kMaxPendingMessages)',
        );
      }
    }

    final newMessageBytes =
        (pending?.receivedBytes ?? 0) + envelope.payloadBytes;
    if (newMessageBytes > kMaxMessageBytes) {
      throw ChunkLimitExceeded(
        'Message ${envelope.msgId} would reach $newMessageBytes bytes '
        '(max $kMaxMessageBytes)',
      );
    }
    if (_totalPendingBytes + envelope.payloadBytes > kMaxPendingBytes) {
      throw ChunkLimitExceeded(
        'Total pending bytes would reach '
        '${_totalPendingBytes + envelope.payloadBytes} (max $kMaxPendingBytes)',
      );
    }

    final assembly = pending ?? _PendingMessage(envelope.total, _now());
    if (pending == null) {
      _pending[envelope.msgId] = assembly;
    }
    assembly.chunks[envelope.index] = envelope.payload;
    assembly.receivedCount++;
    assembly.receivedBytes += envelope.payloadBytes;
    _totalPendingBytes += envelope.payloadBytes;

    if (assembly.receivedCount == assembly.total) {
      final complete = assembly.chunks.join();
      _remove(envelope.msgId);
      return complete;
    }

    return null;
  }

  /// Remove stale incomplete messages.
  /// Returns the number of cleaned-up message assemblies.
  int cleanupStale() {
    final now = _now();
    final stale = _pending.entries
        .where((e) => now.difference(e.value.startedAt) > kAssemblyTimeout)
        .toList();

    for (final entry in stale) {
      onLog?.call(
        'Discarding incomplete message ${entry.key} '
        '(${entry.value.receivedCount}/${entry.value.total} chunks)',
      );
      _remove(entry.key);
    }

    return stale.length;
  }

  /// Clear all pending assemblies.
  void clear() {
    _pending.clear();
    _totalPendingBytes = 0;
  }

  /// Number of messages currently being assembled.
  int get pendingCount => _pending.length;

  /// Total bytes currently buffered across all pending messages.
  int get pendingBytes => _totalPendingBytes;

  void _remove(String msgId) {
    final pending = _pending.remove(msgId);
    if (pending != null) {
      _totalPendingBytes -= pending.receivedBytes;
    }
  }
}
