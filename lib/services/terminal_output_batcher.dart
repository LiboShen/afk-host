/// Coalesces native PTY reads and applies acknowledgement-based backpressure.
///
/// `flutter_pty` reads Unix PTYs in 1 KiB chunks. Without acknowledgement mode,
/// an output-heavy process can enqueue hundreds of thousands of isolate
/// messages before Flutter paints another frame. This batcher acknowledges
/// reads while building a bounded batch, then pauses the native reader until
/// that batch has been delivered after an event-loop yield.
library;

import 'dart:async';
import 'dart:typed_data';

/// Maximum PTY output parsed by the emulator in one synchronous call.
const int kTerminalOutputBatchBytes = 64 * 1024;

/// Small writes are coalesced for half a 60 Hz frame, keeping input echo below
/// perceptible latency while sharply reducing emulator writes during a flood.
const Duration kTerminalOutputFlushDelay = Duration(milliseconds: 8);

class TerminalOutputBatcher {
  TerminalOutputBatcher({
    required this.onFlush,
    required this.onReadAcknowledged,
    this.maxBatchBytes = kTerminalOutputBatchBytes,
    this.flushDelay = kTerminalOutputFlushDelay,
  }) : assert(maxBatchBytes > 0);

  final void Function(Uint8List data) onFlush;
  final void Function() onReadAcknowledged;
  final int maxBatchBytes;
  final Duration flushDelay;

  BytesBuilder _pending = BytesBuilder(copy: false);
  int _pendingBytes = 0;
  Timer? _flushTimer;
  bool _readerPaused = false;
  bool _disposed = false;

  int get pendingBytes => _pendingBytes;
  bool get readerPaused => _readerPaused;

  /// Accept one acknowledged-mode PTY read.
  ///
  /// Every call owes the native reader one acknowledgement. Reads below the
  /// batch limit are acknowledged immediately so they can coalesce. The read
  /// that reaches the limit remains unacknowledged until the queued flush has
  /// completed, bounding both native output and Dart isolate messages.
  void add(Uint8List data) {
    if (_disposed) return;

    if (data.isNotEmpty) {
      _pending.add(data);
      _pendingBytes += data.length;
    }

    if (_pendingBytes >= maxBatchBytes) {
      _readerPaused = true;
      _flushTimer?.cancel();
      // Always return to the event loop before parsing a full batch. This is
      // the point that lets pointer events and Flutter frames get scheduled.
      _flushTimer = Timer(Duration.zero, flushNow);
      return;
    }

    onReadAcknowledged();
    _flushTimer ??= Timer(flushDelay, flushNow);
  }

  /// Deliver all currently coalesced bytes as one emulator write.
  void flushNow() {
    if (_disposed) return;
    _flushTimer?.cancel();
    _flushTimer = null;

    if (_pendingBytes > 0) {
      final data = _pending.takeBytes();
      _pending = BytesBuilder(copy: false);
      _pendingBytes = 0;
      onFlush(data);
    }

    if (_readerPaused) {
      _readerPaused = false;
      onReadAcknowledged();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
    _pendingBytes = 0;

    // A paused native read thread owns flutter_pty's acknowledgement mutex.
    // Release it before the PTY is killed so the thread can observe EOF.
    if (_readerPaused) {
      _readerPaused = false;
      onReadAcknowledged();
    }
  }
}
