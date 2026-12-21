/// Checks OSC 52 in host terminals: writes reach the host clipboard, reads
/// are never answered, and empty, oversized or non-clipboard writes are
/// refused.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:afk_host/services/terminal_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> copied;
  late TerminalSession session;
  late List<int> replies;

  setUp(() {
    copied = [];
    TerminalSession.clipboardWriter = copied.add;
    session = TerminalSession(id: 'clip');
    replies = [];
    session.controller.onOutput = replies.addAll;
  });

  tearDown(() => session.dispose());

  void emit(String bytes) =>
      session.controller.write(Uint8List.fromList(utf8.encode(bytes)));

  String osc52(String target, String text) =>
      '\x1b]52;$target;${base64.encode(utf8.encode(text))}\x07';

  test('an OSC 52 write reaches the host clipboard', () {
    emit(osc52('c', 'hello from the agent ✓'));
    expect(copied, ['hello from the agent ✓']);
    emit('\x1b]52;c;${base64.encode(utf8.encode('st-terminated'))}\x1b\\');
    expect(copied.last, 'st-terminated');
  });

  test('the default target is the clipboard', () {
    emit(osc52('', 'default target'));
    expect(copied, ['default target']);
  });

  test('a read request is never answered', () {
    emit(osc52('c', 'secret'));
    replies.clear();
    emit('\x1b]52;c;?\x07');
    expect(replies, isEmpty);
  });

  test('empty writes do not clear the clipboard', () {
    emit('\x1b]52;c;\x07');
    expect(copied, isEmpty);
  });

  test('primary and selection targets are ignored', () {
    emit(osc52('p', 'primary'));
    emit(osc52('s', 'selection'));
    expect(copied, isEmpty);
  });

  test('oversized writes are refused', () {
    emit(osc52('c', 'x' * (TerminalSession.maxClipboardBytes + 1)));
    expect(copied, isEmpty);
  });
}
