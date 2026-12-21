/// Monitors network connectivity and notifies when network becomes available.
/// Used by RemoteSessionManager to trigger immediate reconnection after outages.
library;

import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';

import 'log_service.dart';

/// Network lifecycle used by the remote-session composition root.
abstract interface class NetworkMonitor {
  void Function()? get onNetworkBecameAvailable;
  set onNetworkBecameAvailable(void Function()? callback);

  void Function()? get onNetworkBecameUnavailable;
  set onNetworkBecameUnavailable(void Function()? callback);

  void startMonitoring();
  Future<void> stopMonitoring();
}

class NetworkMonitorService implements NetworkMonitor {
  static final NetworkMonitorService shared = NetworkMonitorService();

  final Connectivity _connectivity;
  StreamSubscription<List<ConnectivityResult>>? _subscription;
  bool _wasConnected = true; // Assume connected initially
  Set<ConnectivityResult> _previousResults = {};
  bool _monitoringDisabled = false;
  bool _isMonitoring = false;
  int _monitoringGeneration = 0;

  NetworkMonitorService({Connectivity? connectivity})
    : _connectivity = connectivity ?? Connectivity();

  /// Called when network transitions from unavailable to available,
  /// or when network route changes while staying connected (e.g., VPN toggle).
  @override
  void Function()? onNetworkBecameAvailable;

  /// Called when network becomes unavailable
  @override
  void Function()? onNetworkBecameUnavailable;

  /// Start monitoring network connectivity changes
  @override
  void startMonitoring() {
    if (_isMonitoring) return;
    _isMonitoring = true;
    final generation = ++_monitoringGeneration;

    // On Linux, connectivity_plus uses D-Bus/NetworkManager which may not be
    // available in containers or headless environments.
    if (Platform.isLinux && !_isDbusAvailable()) {
      hlog(
        'D-Bus not available, assuming connected (container mode)',
        source: 'NetworkMonitor',
      );
      _wasConnected = true;
      _monitoringDisabled = true;
      hlog('Started monitoring', source: 'NetworkMonitor');
      return;
    }

    _checkInitialState(generation);
    _startListening(generation);
    hlog('Started monitoring', source: 'NetworkMonitor');
  }

  /// Check if D-Bus system bus is available (Linux only)
  bool _isDbusAvailable() {
    try {
      final socket = File('/var/run/dbus/system_bus_socket');
      return socket.existsSync();
    } catch (_) {
      return false;
    }
  }

  void _checkInitialState(int generation) {
    _connectivity
        .checkConnectivity()
        .then((results) {
          if (!_isCurrentGeneration(generation)) return;
          _wasConnected = _isConnected(results);
          _previousResults = results.toSet();
          hlog(
            'Initial network state: ${_wasConnected ? "connected" : "disconnected"}',
            source: 'NetworkMonitor',
          );
        })
        .catchError((e) {
          if (!_isCurrentGeneration(generation)) return;
          // D-Bus not available (e.g., Docker container without system bus)
          // Assume connected and disable monitoring
          if (Platform.isLinux) {
            hlog(
              'D-Bus not available, assuming connected (headless mode)',
              source: 'NetworkMonitor',
            );
            _wasConnected = true;
            _monitoringDisabled = true;
          } else {
            hlog('Failed to check connectivity: $e', source: 'NetworkMonitor');
          }
        });
  }

  void _startListening(int generation) {
    try {
      _subscription = _connectivity.onConnectivityChanged.listen(
        (results) {
          if (!_isCurrentGeneration(generation)) return;
          final isConnected = _isConnected(results);
          final currentResults = results.toSet();

          hlog(
            'Network changed: $results (connected: $isConnected)',
            source: 'NetworkMonitor',
          );

          // Detect transition from disconnected to connected
          if (!_wasConnected && isConnected) {
            hlog('Network became available', source: 'NetworkMonitor');
            onNetworkBecameAvailable?.call();
          }

          // Detect transition from connected to disconnected
          if (_wasConnected && !isConnected) {
            hlog('Network became unavailable', source: 'NetworkMonitor');
            onNetworkBecameUnavailable?.call();
          }

          // Detect route change while staying connected (e.g., VPN toggle).
          // Existing connections may be stale, so trigger disconnect + reconnect.
          if (_wasConnected &&
              isConnected &&
              !_setEquals(currentResults, _previousResults)) {
            hlog(
              'Network route changed, triggering reconnect',
              source: 'NetworkMonitor',
            );
            onNetworkBecameUnavailable?.call();
            onNetworkBecameAvailable?.call();
          }

          _wasConnected = isConnected;
          _previousResults = currentResults;
        },
        onError: (e) {
          if (!_isCurrentGeneration(generation)) return;
          // D-Bus errors on Linux - disable monitoring gracefully
          if (Platform.isLinux && !_monitoringDisabled) {
            hlog(
              'D-Bus error, disabling network monitoring (headless mode)',
              source: 'NetworkMonitor',
            );
            _monitoringDisabled = true;
            final subscription = _subscription;
            _subscription = null;
            unawaited(subscription?.cancel());
          }
        },
      );
    } catch (e) {
      // Synchronous errors during subscription setup
      if (Platform.isLinux) {
        hlog(
          'Failed to start network monitoring, assuming connected',
          source: 'NetworkMonitor',
        );
        _monitoringDisabled = true;
      }
    }
  }

  /// Compare two sets for equality
  bool _setEquals(Set<ConnectivityResult> a, Set<ConnectivityResult> b) {
    return a.length == b.length && a.containsAll(b);
  }

  bool _isCurrentGeneration(int generation) {
    return _isMonitoring && generation == _monitoringGeneration;
  }

  /// Stop monitoring network connectivity.
  @override
  Future<void> stopMonitoring() async {
    _isMonitoring = false;
    _monitoringGeneration++;
    _monitoringDisabled = false;
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
    hlog('Stopped monitoring', source: 'NetworkMonitor');
  }

  /// Check if any of the connectivity results indicate network access
  bool _isConnected(List<ConnectivityResult> results) {
    return results.any((r) => r != ConnectivityResult.none);
  }
}
