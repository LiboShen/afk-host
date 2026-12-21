/// Verifies host network monitoring has a single, awaitable lifecycle.
library;

import 'dart:async';

import 'package:afk_host/services/network_monitor_service.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'start is idempotent and stop cancels the connectivity listener',
    () async {
      final connectivity = _FakeConnectivity();
      final monitor = NetworkMonitorService(connectivity: connectivity);

      monitor.startMonitoring();
      monitor.startMonitoring();
      expect(connectivity.listenCount, 1);
      expect(connectivity.hasListener, isTrue);

      await monitor.stopMonitoring();
      expect(connectivity.hasListener, isFalse);
      expect(connectivity.cancelCount, 1);

      await connectivity.close();
    },
  );
}

class _FakeConnectivity extends Fake implements Connectivity {
  late final StreamController<List<ConnectivityResult>> _changes =
      StreamController<List<ConnectivityResult>>.broadcast(
        onListen: () => listenCount++,
        onCancel: () => cancelCount++,
      );

  int listenCount = 0;
  int cancelCount = 0;
  bool get hasListener => _changes.hasListener;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => [
    ConnectivityResult.wifi,
  ];

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => _changes.stream;

  Future<void> close() => _changes.close();
}
