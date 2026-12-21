/// Tests terminal-native OSC progress and prompt markers as a bounded,
/// arbitrarily chunked byte stream.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:afk_host/services/terminal_turn_status_parser.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _bytes(String value) => Uint8List.fromList(utf8.encode(value));

void main() {
  late List<TerminalTurnState> changes;
  late TerminalTurnStatusParser parser;

  setUp(() {
    changes = <TerminalTurnState>[];
    parser = TerminalTurnStatusParser(onStateChanged: changes.add);
  });

  group('OSC 9;4', () {
    test('maps clear to waiting and every active state to running', () {
      expect(parser.state, TerminalTurnState.unknown);

      parser.add(_bytes('\x1b]9;4;3\x07'));
      expect(parser.state, TerminalTurnState.running);

      // Keepalives do not emit duplicate changes.
      parser.add(_bytes('\x1b]9;4;3\x07'));
      expect(changes, [TerminalTurnState.running]);

      parser.add(_bytes('\x1b]9;4;0\x07'));
      expect(parser.state, TerminalTurnState.waiting);

      for (final active in [1, 2, 3, 4]) {
        parser.add(_bytes('\x1b]9;4;$active;50\x1b\\'));
        expect(parser.state, TerminalTurnState.running);
        parser.add(_bytes('\x1b]9;4;0;0\x1b\\'));
        expect(parser.state, TerminalTurnState.waiting);
      }
    });

    test('accepts Claude Code trailing separators without a percentage', () {
      parser.add(_bytes('\x1b]9;4;3;\x07'));
      expect(parser.state, TerminalTurnState.running);

      parser.add(_bytes('\x1b]9;4;0;\x07'));
      expect(parser.state, TerminalTurnState.waiting);
      expect(changes, [TerminalTurnState.running, TerminalTurnState.waiting]);
    });

    test('accepts C1 OSC and ST bytes', () {
      parser.add(Uint8List.fromList([0x9d, ...ascii.encode('9;4;3'), 0x9c]));

      expect(parser.state, TerminalTurnState.running);
    });

    test('handles every split point in a sequence', () {
      final sequence = _bytes('\x1b]9;4;0;100\x1b\\');
      for (var split = 0; split <= sequence.length; split++) {
        final observed = <TerminalTurnState>[];
        final splitParser = TerminalTurnStatusParser(
          onStateChanged: observed.add,
        );

        splitParser.add(Uint8List.sublistView(sequence, 0, split));
        splitParser.add(Uint8List.sublistView(sequence, split));

        expect(
          splitParser.state,
          TerminalTurnState.waiting,
          reason: 'failed with split at byte $split',
        );
        expect(observed, [TerminalTurnState.waiting]);
      }
    });
  });

  group('OSC 133', () {
    test('maps prompt boundaries to waiting and execution to running', () {
      parser.add(_bytes('\x1b]133;A\x07'));
      expect(parser.state, TerminalTurnState.waiting);

      parser.add(_bytes('\x1b]133;B\x07'));
      expect(parser.state, TerminalTurnState.waiting);

      parser.add(_bytes('\x1b]133;C\x07'));
      expect(parser.state, TerminalTurnState.running);

      parser.add(_bytes('\x1b]133;D;17\x07'));
      expect(parser.state, TerminalTurnState.waiting);
    });

    test('OSC 9;4 overrides navigation markers until shell command end', () {
      parser.add(_bytes('\x1b]9;4;3\x07'));
      expect(parser.state, TerminalTurnState.running);

      parser.add(_bytes('\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07'));
      expect(parser.state, TerminalTurnState.running);
      expect(changes, [TerminalTurnState.running]);

      parser.add(_bytes('\x1b]9;4;0\x07'));
      parser.add(_bytes('\x1b]133;C\x07'));
      expect(parser.state, TerminalTurnState.waiting);

      parser.add(_bytes('\x1b]133;D;0\x07\x1b]133;C\x07'));
      expect(parser.state, TerminalTurnState.running);
    });
  });

  group('stream robustness', () {
    test('handles multiple sequences and ordinary bytes in one chunk', () {
      parser.add(
        _bytes('hello\x1b]2;title\x07\x1b]133;A\x07world\x1b]133;C\x07'),
      );

      expect(changes, [TerminalTurnState.waiting, TerminalTurnState.running]);
    });

    test('ignores unrelated and malformed OSC commands', () {
      parser.add(_bytes('\x1b]0;title\x07'));
      parser.add(_bytes('\x1b]7;file:///tmp\x07'));
      parser.add(_bytes('\x1b]8;;https://afkdev.app\x07'));
      parser.add(_bytes('\x1b]9;notification\x07'));
      parser.add(_bytes('\x1b]9;4;9\x07'));
      parser.add(_bytes('\x1b]9;4;3;not-a-number\x07'));
      parser.add(_bytes('\x1b]133;Z\x07'));

      expect(parser.state, TerminalTurnState.unknown);
      expect(changes, isEmpty);
    });

    test('discards overlong OSC and recovers at its terminator', () {
      parser.add(_bytes('\x1b]9;4;${'3' * 100}\x07'));
      expect(parser.state, TerminalTurnState.unknown);

      parser.add(_bytes('\x1b]133;A\x07'));
      expect(parser.state, TerminalTurnState.waiting);
    });

    test('retains an incomplete sequence for the next chunk', () {
      parser.add(_bytes('\x1b]9;4;'));
      expect(parser.state, TerminalTurnState.unknown);

      parser.add(_bytes('3\x07'));
      expect(parser.state, TerminalTurnState.running);
    });
  });
}
