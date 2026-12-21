/// Chunked data channel for reliable large message transfer over WebRTC.
///
/// This is an RTC adapter that wraps the transport-agnostic [MessageReassembler]
/// and [splitIntoChunks] from `afk_shared`. Large messages are automatically
/// split into UTF-8 byte-aware chunks and reassembled transparently.
///
/// Wire format: Each chunk is a JSON envelope:
/// - msgId: Short UUID identifying the complete message
/// - index: 0-based chunk index
/// - total: Total number of chunks
/// - payload: Chunk data (portion of original message)
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:uuid/uuid.dart';

import 'package:afk_shared/afk_shared.dart';

import 'log_service.dart';

/// Callback for receiving complete messages.
typedef OnMessageCallback = void Function(String message);

/// Chunked data channel that handles automatic message chunking and reassembly.
///
/// Usage:
/// ```dart
/// final channel = ChunkedDataChannel(rtcDataChannel);
/// channel.onMessage = (message) => handleCompleteMessage(message);
/// channel.send(largeJsonString);  // Automatically chunked if needed
/// ```
class ChunkedDataChannel {
  final RTCDataChannel _channel;
  final _uuid = const Uuid();
  final MessageReassembler _reassembler;
  Timer? _cleanupTimer;

  /// Callback for receiving complete messages.
  OnMessageCallback? onMessage;

  /// Callback when channel state changes.
  void Function(RTCDataChannelState)? onStateChange;

  ChunkedDataChannel(this._channel)
    : _reassembler = MessageReassembler(
        onLog: (message) => hlog(message, source: 'Reassembler'),
      ) {
    _setupHandlers();
    _startCleanupTimer();
  }

  /// Get the underlying channel state.
  RTCDataChannelState? get state => _channel.state;

  /// Get the channel's buffered amount.
  int? get bufferedAmount => _channel.bufferedAmount;

  /// Check if the channel is open and ready to send.
  bool get isOpen => _channel.state == RTCDataChannelState.RTCDataChannelOpen;

  /// Send a message, automatically chunking if necessary.
  ///
  /// Small messages (≤kChunkSize) are sent as a single chunk.
  /// Large messages are split into multiple UTF-8 byte-aware chunks.
  void send(String message) {
    if (!isOpen) {
      hlog('Data channel not open, dropping message', source: 'ChunkedDC');
      return;
    }

    final msgId = _uuid.v4().substring(0, 8); // Short ID is sufficient

    if (!needsChunking(message)) {
      // Small message - single chunk (optimized path)
      _sendChunk(msgId: msgId, index: 0, total: 1, payload: message);
    } else {
      // Large message - split into chunks using shared UTF-8 byte-aware codec.
      try {
        final chunks = splitIntoChunks(message);
        hlog(
          'Chunking message: ${_formatBytes(utf8.encode(message).length)} → ${chunks.length} chunks',
          source: 'ChunkedDC',
        );
        for (var i = 0; i < chunks.length; i++) {
          _sendChunk(
            msgId: msgId,
            index: i,
            total: chunks.length,
            payload: chunks[i],
          );
        }
      } on ChunkLimitExceeded catch (e) {
        hlog('Failed to send message: $e', source: 'ChunkedDC');
      }
    }
  }

  /// Close the channel and clean up resources.
  void close() {
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _reassembler.clear();
    _channel.close();
  }

  /// Clean up resources without closing the underlying channel.
  void dispose() {
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _reassembler.clear();
  }

  void _setupHandlers() {
    _channel.onDataChannelState = (state) {
      hlog('Data channel state: $state', source: 'ChunkedDC');
      if (state == RTCDataChannelState.RTCDataChannelClosed) {
        _reassembler.clear();
      }
      onStateChange?.call(state);
    };

    _channel.onMessage = (message) {
      if (message.type != MessageType.text) {
        hlog('Ignoring non-text message', source: 'ChunkedDC');
        return;
      }

      try {
        final completeMessage = _reassembler.processChunkJson(message.text);
        if (completeMessage != null) {
          onMessage?.call(completeMessage);
        }
      } catch (e) {
        hlog('Failed to process chunk: $e', source: 'ChunkedDC');
      }
    };
  }

  void _startCleanupTimer() {
    _cleanupTimer = Timer.periodic(kCleanupInterval, (_) {
      final cleaned = _reassembler.cleanupStale();
      if (cleaned > 0) {
        hlog(
          'Cleaned up $cleaned stale incomplete messages',
          source: 'ChunkedDC',
        );
      }
    });
  }

  void _sendChunk({
    required String msgId,
    required int index,
    required int total,
    required String payload,
  }) {
    final envelope = jsonEncode(
      buildChunkEnvelope(
        msgId: msgId,
        index: index,
        total: total,
        payload: payload,
      ),
    );
    _channel.send(RTCDataChannelMessage(envelope));
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
