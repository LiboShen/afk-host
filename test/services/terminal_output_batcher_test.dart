/// Verifies PTY output batching, ordering, and acknowledgement backpressure.
library;

import 'dart:typed_data';

import 'package:afk_host/services/terminal_output_batcher.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('coalesces small reads without changing byte order', () {
    fakeAsync((async) {
      final flushed = <Uint8List>[];
      var acknowledgements = 0;
      final batcher = TerminalOutputBatcher(
        maxBatchBytes: 16,
        flushDelay: const Duration(milliseconds: 2),
        onFlush: flushed.add,
        onReadAcknowledged: () => acknowledgements++,
      );

      batcher.add(Uint8List.fromList([1, 2]));
      batcher.add(Uint8List.fromList([3, 4]));

      expect(acknowledgements, 2);
      expect(flushed, isEmpty);

      async.elapse(const Duration(milliseconds: 2));

      expect(flushed, hasLength(1));
      expect(flushed.single, [1, 2, 3, 4]);
      expect(batcher.pendingBytes, 0);
    });
  });

  test('pauses the read that fills a batch until after a yielded flush', () {
    fakeAsync((async) {
      final flushed = <Uint8List>[];
      var acknowledgements = 0;
      final batcher = TerminalOutputBatcher(
        maxBatchBytes: 4,
        onFlush: flushed.add,
        onReadAcknowledged: () => acknowledgements++,
      );

      batcher.add(Uint8List.fromList([1, 2]));
      batcher.add(Uint8List.fromList([3, 4]));

      expect(acknowledgements, 1);
      expect(batcher.readerPaused, isTrue);
      expect(flushed, isEmpty);

      async.elapse(Duration.zero);

      expect(flushed.single, [1, 2, 3, 4]);
      expect(acknowledgements, 2);
      expect(batcher.readerPaused, isFalse);
    });
  });

  test('dispose releases a paused native reader and drops pending bytes', () {
    fakeAsync((async) {
      final flushed = <Uint8List>[];
      var acknowledgements = 0;
      final batcher = TerminalOutputBatcher(
        maxBatchBytes: 2,
        onFlush: flushed.add,
        onReadAcknowledged: () => acknowledgements++,
      );

      batcher.add(Uint8List.fromList([1, 2]));
      expect(batcher.readerPaused, isTrue);

      batcher.dispose();
      async.elapse(Duration.zero);

      expect(acknowledgements, 1);
      expect(flushed, isEmpty);
      expect(batcher.pendingBytes, 0);
    });
  });
}
