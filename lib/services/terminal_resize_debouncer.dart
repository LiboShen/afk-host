/// Coalesces rapid terminal resize requests, firing only the trailing edge
/// after a quiet period. Protects the PTY from resize storms caused by
/// keyboard animations, AnimatedSize transitions, window resizing, and
/// continuous drags.
///
/// - [debounce]: trailing-edge quiet period before flush (default 150 ms).
/// - [maxDelay]: hard upper bound — a continuous drag cannot postpone the
///   PTY resize beyond this (default 500 ms).
/// - Identical (cols, rows) to the last-sent dimensions are suppressed.
/// - [flushNow] sends pending dimensions immediately (attach / session
///   activation).
/// - [dispose] cancels timers and drops pending state safely.
library;

import 'dart:async';

class ResizeDebouncer {
  final Duration debounce;
  final Duration maxDelay;
  final void Function(int cols, int rows) _onFlush;

  Timer? _debounceTimer;
  Timer? _maxTimer;

  int? _pendingCols;
  int? _pendingRows;

  int _lastSentCols = -1;
  int _lastSentRows = -1;

  bool _disposed = false;

  ResizeDebouncer({
    required void Function(int cols, int rows) onFlush,
    this.debounce = const Duration(milliseconds: 150),
    this.maxDelay = const Duration(milliseconds: 500),
  }) : _onFlush = onFlush;

  /// Current pending dimensions, or null if nothing is waiting.
  (int cols, int rows)? get pending =>
      _pendingCols != null ? (_pendingCols!, _pendingRows!) : null;

  /// Enqueue a resize. Identical dimensions to the last-sent value are
  /// suppressed. The flush fires after [debounce] of quiet, bounded by
  /// [maxDelay] from the first enqueue in a burst.
  void enqueue(int cols, int rows) {
    if (_disposed) return;

    // Suppress identical repeats — the PTY already has these dimensions.
    if (cols == _lastSentCols && rows == _lastSentRows) return;
    // Suppress duplicate enqueues within the same burst.
    if (cols == _pendingCols && rows == _pendingRows) return;

    _pendingCols = cols;
    _pendingRows = rows;

    // Restart the debounce clock on every new value.
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, _flush);

    // Start the max-delay clock only once per burst.
    _maxTimer ??= Timer(maxDelay, _flush);
  }

  /// Send the pending dimensions immediately, resetting all timers.
  void flushNow() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _maxTimer?.cancel();
    _maxTimer = null;
    _flush();
  }

  void _flush() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _maxTimer?.cancel();
    _maxTimer = null;

    final cols = _pendingCols;
    final rows = _pendingRows;
    if (cols == null || rows == null) return;

    _pendingCols = null;
    _pendingRows = null;
    _lastSentCols = cols;
    _lastSentRows = rows;

    _onFlush(cols, rows);
  }

  /// Cancel pending timers and drop state. Safe to call multiple times.
  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _maxTimer?.cancel();
    _maxTimer = null;
    _pendingCols = null;
    _pendingRows = null;
  }
}
