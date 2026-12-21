/// Tests per-client GUI ordering, including the unqueued async dispatch race.
library;

import 'dart:async';

import 'package:afk_host/services/client_input_queue.dart';
import 'package:flutter_test/flutter_test.dart';

// Matches RemoteSessionManager's common await for non-control messages.
Future<bool> _unhandledSessionControl() async => false;

class _GuiHandlers {
  final List<String> calls = [];
  Completer<bool>? windowResponse;
  Completer<bool>? pasteResponse;

  // Like WindowManagerService: unknown voice input returns false, but focus
  // starts its native side effect synchronously before completing its Future.
  Future<bool> handleWindow(String message) async {
    if (message == 'focus') {
      calls.add('focus');
      return true;
    }
    return windowResponse == null ? false : await windowResponse!.future;
  }

  Future<bool> handleInput(String message) async {
    calls.add('paste:start');
    final result = pasteResponse == null ? true : await pasteResponse!.future;
    calls.add('paste:done');
    return result;
  }
}

Future<void> _unorderedDispatch(String message, _GuiHandlers handlers) async {
  if (await _unhandledSessionControl()) return;
  if (await handlers.handleWindow(message)) return;
  await handlers.handleInput(message);
}

Future<void> _orderedDispatch(
  ClientInputQueue queue,
  String clientId,
  String message,
  _GuiHandlers handlers, {
  bool Function()? isCurrent,
}) async {
  if (await _unhandledSessionControl()) return;
  await queue.dispatch(
    clientId,
    isCurrent: isCurrent ?? () => true,
    handleWindow: () => handlers.handleWindow(message),
    handleInput: () => handlers.handleInput(message),
  );
}

void main() {
  test(
    'unqueued handlers let following focus start before voice paste',
    () async {
      final handlers = _GuiHandlers();

      // Receipt is ordered; the independently running handlers are not.
      await Future.wait([
        _unorderedDispatch('voice', handlers),
        _unorderedDispatch('focus', handlers),
      ]);

      expect(handlers.calls, ['focus', 'paste:start', 'paste:done']);
    },
  );

  test(
    'voice paste completes before following focus for the same client',
    () async {
      final queue = ClientInputQueue();
      final handlers = _GuiHandlers()..pasteResponse = Completer<bool>();
      final voice = _orderedDispatch(queue, 'a', 'voice', handlers);
      final focus = _orderedDispatch(queue, 'a', 'focus', handlers);

      await pumpEventQueue();
      expect(handlers.calls, ['paste:start']);
      expect(queue.pendingClientCount, 1);

      handlers.pasteResponse!.complete(true);
      await Future.wait([voice, focus]);
      expect(handlers.calls, ['paste:start', 'paste:done', 'focus']);
      expect(queue.pendingClientCount, 0);
    },
  );

  test('a blocked client does not delay another client', () async {
    final queue = ClientInputQueue();
    final first = _GuiHandlers()..pasteResponse = Completer<bool>();
    final second = _GuiHandlers();
    final voice = _orderedDispatch(queue, 'a', 'voice', first);
    final focus = _orderedDispatch(queue, 'a', 'focus', first);

    await _orderedDispatch(queue, 'b', 'focus', second);
    expect(first.calls, ['paste:start']);
    expect(second.calls, ['focus']);
    expect(queue.pendingClientCount, 1);

    first.pasteResponse!.complete(true);
    await Future.wait([voice, focus]);
    expect(queue.pendingClientCount, 0);
  });

  for (final replacement in [null, Object()]) {
    test(
      'queued commands are skipped when origin is ${replacement == null ? 'removed' : 'replaced'}',
      () async {
        final queue = ClientInputQueue();
        final origin = Object();
        Object? current = origin;
        final handlers = _GuiHandlers()..pasteResponse = Completer<bool>();
        bool isCurrent() => identical(current, origin);
        final voice = _orderedDispatch(
          queue,
          'a',
          'voice',
          handlers,
          isCurrent: isCurrent,
        );
        final pendingVoice = _orderedDispatch(
          queue,
          'a',
          'voice',
          handlers,
          isCurrent: isCurrent,
        );
        final pendingFocus = _orderedDispatch(
          queue,
          'a',
          'focus',
          handlers,
          isCurrent: isCurrent,
        );

        await pumpEventQueue();
        current = replacement;
        handlers.pasteResponse!.complete(true);
        await Future.wait([voice, pendingVoice, pendingFocus]);
        expect(handlers.calls, ['paste:start', 'paste:done']);
        expect(queue.pendingClientCount, 0);

        if (replacement != null) {
          // New-session work is accepted; none of the predecessor's pending
          // commands were replayed into this replacement.
          await _orderedDispatch(
            queue,
            'a',
            'focus',
            handlers,
            isCurrent: () => identical(current, replacement),
          );
          expect(handlers.calls, ['paste:start', 'paste:done', 'focus']);
        }
      },
    );
  }

  test('session is rechecked after an unknown window response', () async {
    final queue = ClientInputQueue();
    final origin = Object();
    Object? current = origin;
    final windowStarted = Completer<void>();
    final windowResponse = Completer<bool>();
    var inputCalled = false;
    final dispatch = queue.dispatch(
      'a',
      isCurrent: () => identical(current, origin),
      handleWindow: () {
        windowStarted.complete();
        return windowResponse.future;
      },
      handleInput: () async {
        inputCalled = true;
        return true;
      },
    );

    await windowStarted.future;
    current = Object();
    windowResponse.complete(false);
    await dispatch;
    expect(inputCalled, isFalse);
    expect(queue.pendingClientCount, 0);
  });

  test('origin is captured before the common control await', () async {
    final queue = ClientInputQueue();
    final handlers = _GuiHandlers();
    final origin = Object();
    Object? current = origin;
    final dispatch = _orderedDispatch(
      queue,
      'a',
      'voice',
      handlers,
      isCurrent: () => identical(current, origin),
    );
    current = Object();

    await dispatch;
    expect(handlers.calls, isEmpty);
    expect(queue.pendingClientCount, 0);
  });

  for (final failWindow in [true, false]) {
    test(
      '${failWindow ? 'window' : 'input'} errors do not poison following commands',
      () async {
        final queue = ClientInputQueue();
        final error = StateError('dispatch failed');
        final handlers = _GuiHandlers();
        final failed = queue.dispatch(
          'a',
          isCurrent: () => true,
          handleWindow: () async {
            if (failWindow) throw error;
            return false;
          },
          handleInput: () async => throw error,
        );
        final errorCheck = expectLater(failed, throwsA(same(error)));
        final following = _orderedDispatch(queue, 'a', 'focus', handlers);

        await Future.wait([errorCheck, following]);
        expect(handlers.calls, ['focus']);
        expect(queue.pendingClientCount, 0);
      },
    );
  }

  test(
    'completion of an older command keeps the newer tail registered',
    () async {
      final queue = ClientInputQueue();
      final first = _GuiHandlers()..pasteResponse = Completer<bool>();
      final second = _GuiHandlers()..pasteResponse = Completer<bool>();
      final firstDispatch = _orderedDispatch(queue, 'a', 'voice', first);
      final secondDispatch = _orderedDispatch(queue, 'a', 'voice', second);
      await pumpEventQueue();

      first.pasteResponse!.complete(true);
      await firstDispatch;
      await pumpEventQueue();
      expect(second.calls, ['paste:start']);
      expect(queue.pendingClientCount, 1);

      second.pasteResponse!.complete(true);
      await secondDispatch;
      expect(queue.pendingClientCount, 0);
    },
  );
}
