/// Orders GUI dispatch per client without blocking other clients or controls.
library;

import 'dart:async';

class ClientInputQueue {
  final Map<String, Future<void>> _tails = {};

  /// Number of clients with GUI dispatch still pending.
  int get pendingClientCount => _tails.length;

  /// Runs window handling before input, dropping work from a stale session.
  /// The caller captures session identity at receipt in [isCurrent]. This is
  /// dispatch ordering, not a desktop focus lock or a delivery acknowledgement.
  Future<void> dispatch(
    String clientId, {
    required bool Function() isCurrent,
    required Future<bool> Function() handleWindow,
    required Future<bool> Function() handleInput,
  }) {
    final previous = _tails[clientId] ?? Future<void>.value();
    late final Future<void> tail;
    final result = previous
        .then((_) async {
          if (!isCurrent()) return;
          if (await handleWindow()) return;
          // Even an unknown window message yields; a disconnect/reconnect may
          // have replaced the originating session before input can be injected.
          if (!isCurrent()) return;
          await handleInput();
        })
        .whenComplete(() {
          if (identical(_tails[clientId], tail)) {
            _tails.remove(clientId);
          }
        });

    // Report errors to the caller, but keep a successful tail so a failed
    // dispatch never poisons this client's later commands.
    tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _tails[clientId] = tail;
    return result;
  }
}
