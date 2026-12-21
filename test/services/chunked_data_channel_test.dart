/// Tests for [ChunkedDataChannel] RTC adapter and [MessageReassembler].
///
/// The chunk codec itself (UTF-8 byte splitting, limits) is tested in the
/// `afk_shared` package. These tests verify the adapter integration and
/// reassembler behavior.
library;

import 'package:afk_shared/afk_shared.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MessageReassembler', () {
    late MessageReassembler reassembler;

    setUp(() {
      reassembler = MessageReassembler();
    });

    tearDown(() {
      reassembler.clear();
    });

    group('single chunk messages', () {
      test('returns payload immediately for total=1', () {
        final result = reassembler.processChunk({
          'msgId': 'test1',
          'index': 0,
          'total': 1,
          'payload': 'hello world',
        });

        expect(result, equals('hello world'));
        expect(reassembler.pendingCount, equals(0));
      });

      test('handles empty payload', () {
        final result = reassembler.processChunk({
          'msgId': 'test2',
          'index': 0,
          'total': 1,
          'payload': '',
        });

        expect(result, equals(''));
      });

      test('handles large single-chunk payload', () {
        final largePayload = 'x' * 10000;
        final result = reassembler.processChunk({
          'msgId': 'test3',
          'index': 0,
          'total': 1,
          'payload': largePayload,
        });

        expect(result, equals(largePayload));
      });
    });

    group('multi-chunk messages', () {
      test('reassembles chunks in order', () {
        // First chunk
        var result = reassembler.processChunk({
          'msgId': 'multi1',
          'index': 0,
          'total': 3,
          'payload': 'hello',
        });
        expect(result, isNull);
        expect(reassembler.pendingCount, equals(1));

        // Second chunk
        result = reassembler.processChunk({
          'msgId': 'multi1',
          'index': 1,
          'total': 3,
          'payload': ' ',
        });
        expect(result, isNull);

        // Third chunk - completes the message
        result = reassembler.processChunk({
          'msgId': 'multi1',
          'index': 2,
          'total': 3,
          'payload': 'world',
        });
        expect(result, equals('hello world'));
        expect(reassembler.pendingCount, equals(0));
      });

      test('reassembles chunks out of order', () {
        // Send chunks 2, 0, 1
        var result = reassembler.processChunk({
          'msgId': 'ooo1',
          'index': 2,
          'total': 3,
          'payload': 'C',
        });
        expect(result, isNull);

        result = reassembler.processChunk({
          'msgId': 'ooo1',
          'index': 0,
          'total': 3,
          'payload': 'A',
        });
        expect(result, isNull);

        result = reassembler.processChunk({
          'msgId': 'ooo1',
          'index': 1,
          'total': 3,
          'payload': 'B',
        });
        expect(result, equals('ABC'));
      });

      test('handles duplicate chunks idempotently', () {
        reassembler.processChunk({
          'msgId': 'dup1',
          'index': 0,
          'total': 2,
          'payload': 'first',
        });

        // Send duplicate of chunk 0
        reassembler.processChunk({
          'msgId': 'dup1',
          'index': 0,
          'total': 2,
          'payload': 'first',
        });

        // Complete with chunk 1
        final result = reassembler.processChunk({
          'msgId': 'dup1',
          'index': 1,
          'total': 2,
          'payload': 'second',
        });

        expect(result, equals('firstsecond'));
      });

      test('handles multiple concurrent messages', () {
        // Interleave chunks from two different messages
        reassembler.processChunk({
          'msgId': 'msg1',
          'index': 0,
          'total': 2,
          'payload': 'A1',
        });

        reassembler.processChunk({
          'msgId': 'msg2',
          'index': 0,
          'total': 2,
          'payload': 'B1',
        });

        expect(reassembler.pendingCount, equals(2));

        // Complete msg2 first
        var result = reassembler.processChunk({
          'msgId': 'msg2',
          'index': 1,
          'total': 2,
          'payload': 'B2',
        });
        expect(result, equals('B1B2'));
        expect(reassembler.pendingCount, equals(1));

        // Complete msg1
        result = reassembler.processChunk({
          'msgId': 'msg1',
          'index': 1,
          'total': 2,
          'payload': 'A2',
        });
        expect(result, equals('A1A2'));
        expect(reassembler.pendingCount, equals(0));
      });
    });

    group('cleanup', () {
      test('clear removes all pending messages', () {
        reassembler.processChunk({
          'msgId': 'clear1',
          'index': 0,
          'total': 3,
          'payload': 'part1',
        });

        reassembler.processChunk({
          'msgId': 'clear2',
          'index': 0,
          'total': 2,
          'payload': 'part1',
        });

        expect(reassembler.pendingCount, equals(2));
        reassembler.clear();
        expect(reassembler.pendingCount, equals(0));
      });

      test('cleanupStale does not remove recent messages', () {
        reassembler.processChunk({
          'msgId': 'stale1',
          'index': 0,
          'total': 2,
          'payload': 'incomplete',
        });

        final cleaned = reassembler.cleanupStale();
        expect(cleaned, equals(0));
        expect(reassembler.pendingCount, equals(1));
      });
    });
  });

  group('Round-trip integration', () {
    test('chunked message round-trips correctly', () {
      final reassembler = MessageReassembler();
      final original =
          'This is a test message that will be chunked and reassembled.';

      // Use the shared UTF-8 byte-aware codec
      final chunks = splitIntoChunks(original);
      const msgId = 'roundtrip1';

      String? result;
      for (var i = 0; i < chunks.length; i++) {
        result = reassembler.processChunk({
          'msgId': msgId,
          'index': i,
          'total': chunks.length,
          'payload': chunks[i],
        });
      }

      expect(result, equals(original));
    });

    test('large JSON message round-trips correctly', () {
      final reassembler = MessageReassembler();

      // Simulate a large control message
      final original =
          '''
{
  "type": "terminal_list",
  "seq": 42,
  "timestamp": 1234567890.123,
  "data": {
    "sessions": {
      "sessionId": "abc-123",
      "content": "${List.generate(1000, (i) => 'Line $i of content. ').join()}"
    }
  }
}
''';

      final chunks = splitIntoChunks(original);
      const msgId = 'json1';

      String? result;
      for (var i = 0; i < chunks.length; i++) {
        result = reassembler.processChunk({
          'msgId': msgId,
          'index': i,
          'total': chunks.length,
          'payload': chunks[i],
        });
      }

      expect(result, equals(original));
    });

    test('chunked CJK message round-trips correctly', () {
      final reassembler = MessageReassembler();
      final original = '文' * 5000;

      final chunks = splitIntoChunks(original);
      const msgId = 'cjk1';

      String? result;
      for (var i = 0; i < chunks.length; i++) {
        result = reassembler.processChunk({
          'msgId': msgId,
          'index': i,
          'total': chunks.length,
          'payload': chunks[i],
        });
      }

      expect(result, equals(original));
    });
  });
}
