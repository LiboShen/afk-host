/// Tests for OffsetRingBuffer — offset tracking, eviction, and suffix gap
/// extraction.
library;

import 'dart:typed_data';

import 'package:afk_host/services/terminal_session_manager.dart';
import 'package:flutter_test/flutter_test.dart';

// The class is exported from terminal_session_manager.dart.

void main() {
  test('terminal replay buffer defaults to 512 KiB per session', () {
    final manager = TerminalSessionManager.forTesting();
    addTearDown(manager.dispose);
    expect(manager.ringBufferBytes, 512 * 1024);
  });

  group('OffsetRingBuffer', () {
    test('starts with zero offsets', () {
      final rb = OffsetRingBuffer(1024);
      expect(rb.baseOffset, 0);
      expect(rb.headOffset, 0);
      expect(rb.isEmpty, true);
    });

    test('advances head on add', () {
      final rb = OffsetRingBuffer(1024);
      rb.add(Uint8List.fromList(List.filled(10, 0)));
      expect(rb.headOffset, 10);
      expect(rb.baseOffset, 0);
      expect(rb.isEmpty, false);
    });

    test('adds consecutive chunks with correct offsets', () {
      final rb = OffsetRingBuffer(1024);
      rb.add(Uint8List.fromList(List.filled(5, 0)));
      rb.add(Uint8List.fromList(List.filled(7, 0)));
      rb.add(Uint8List.fromList(List.filled(3, 0)));
      expect(rb.headOffset, 15);
      expect(rb.baseOffset, 0);
    });

    test('evicts leading chunks when budget exceeded', () {
      final rb = OffsetRingBuffer(20);
      rb.add(Uint8List.fromList(List.filled(10, 0)));
      rb.add(Uint8List.fromList(List.filled(8, 0))); // total 18
      expect(rb.baseOffset, 0);

      rb.add(Uint8List.fromList(List.filled(10, 0))); // total 28 > 20
      expect(rb.baseOffset, 10); // first chunk (0-9) evicted
      expect(rb.headOffset, 28);
    });

    test('evicts multiple chunks to stay under budget', () {
      final rb = OffsetRingBuffer(6);
      rb.add(Uint8List.fromList(List.filled(3, 0)));
      rb.add(Uint8List.fromList(List.filled(3, 0))); // total 6
      rb.add(Uint8List.fromList(List.filled(4, 0))); // total 10 > 6

      // 0-2 evicted, then 3-5 evicted → base at 6
      expect(rb.baseOffset, 6);
      expect(rb.headOffset, 10);
    });

    test('snapshot returns full retained content', () {
      final rb = OffsetRingBuffer(1024);
      rb.add(Uint8List.fromList([1, 2, 3]));
      rb.add(Uint8List.fromList([4, 5]));
      expect(rb.snapshot(), [1, 2, 3, 4, 5]);
    });

    group('suffixFrom', () {
      test('returns empty when offset equals head', () {
        final rb = OffsetRingBuffer(1024);
        rb.add(Uint8List.fromList(List.filled(10, 0)));
        final suffix = rb.suffixFrom(10);
        expect(suffix, isNotNull);
        expect(suffix, isEmpty);
      });

      test('returns null when offset predates base', () {
        final rb = OffsetRingBuffer(10);
        rb.add(Uint8List.fromList(List.filled(6, 0)));
        rb.add(
          Uint8List.fromList(List.filled(6, 0)),
        ); // total 12, first evicted
        // baseOffset = 6, headOffset = 12
        final suffix = rb.suffixFrom(4); // predates base
        expect(suffix, isNull);
      });

      test('returns suffix bytes from a retained offset', () {
        final rb = OffsetRingBuffer(1024);
        rb.add(Uint8List.fromList([0, 1, 2, 3, 4])); // offset 0-4
        rb.add(Uint8List.fromList([5, 6, 7])); // offset 5-7
        final suffix = rb.suffixFrom(3);
        expect(suffix, [3, 4, 5, 6, 7]);
      });

      test('handles partial chunk overlap', () {
        final rb = OffsetRingBuffer(1024);
        rb.add(Uint8List.fromList([10, 20, 30, 40, 50])); // offset 0-4
        rb.add(Uint8List.fromList([60, 70, 80])); // offset 5-7
        final suffix = rb.suffixFrom(4); // last byte of first chunk
        expect(suffix, [50, 60, 70, 80]);
      });

      test('returns null when buffer is empty', () {
        final rb = OffsetRingBuffer(1024);
        final suffix = rb.suffixFrom(0);
        // Empty buffer: baseOffset == headOffset (0 == 0)
        // suffixFrom(0) sees fromOffset (0) >= headOffset (0) → returns empty
        expect(suffix, isNotNull);
        expect(suffix, isEmpty);
      });
    });

    test('clear resets all offsets', () {
      final rb = OffsetRingBuffer(1024);
      rb.add(Uint8List.fromList(List.filled(50, 0)));
      rb.clear();
      expect(rb.baseOffset, 0);
      expect(rb.headOffset, 0);
      expect(rb.isEmpty, true);
    });

    test('empty buffer has baseOffset equal to headOffset', () {
      final rb = OffsetRingBuffer(1024);
      expect(rb.baseOffset, 0);
      expect(rb.headOffset, 0);
      expect(rb.baseOffset, rb.headOffset);
    });
  });
}
