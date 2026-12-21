/// Manages remote window state while delegating platform work to a backend.
library;

import 'dart:async';
import 'dart:convert';

import 'package:afk_shared/afk_shared.dart';
import 'package:flutter/services.dart';

import 'backends/window_backend.dart';
import 'log_service.dart';

/// Discovers, broadcasts, and manipulates host windows.
class WindowManagerService {
  static final WindowManagerService shared = WindowManagerService();

  final WindowBackend _backend;

  WindowManagerService({WindowBackend? backend})
    : _backend = backend ?? WindowBackend.forCurrentPlatform();

  List<WindowInfo> _windows = [];
  String? _focusedWindowId;
  Timer? _discoveryTimer;

  /// Callback for sending data channel messages to clients.
  void Function(Map<String, dynamic>)? sendDataChannelMessage;

  List<WindowInfo> get windows => _windows;
  String? get focusedWindowId => _focusedWindowId;

  /// Start periodic window discovery.
  void startMonitoring() {
    if (!_backend.isSupported) {
      hlog(
        'Window management not supported on this platform',
        source: 'Window',
      );
      return;
    }

    hlog('Starting window monitoring', source: 'Window');
    _updateWindows();
    _discoveryTimer?.cancel();
    _discoveryTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _updateWindows(),
    );
  }

  /// Stop periodic window discovery.
  void stopMonitoring() {
    hlog('Stopping window monitoring', source: 'Window');
    _discoveryTimer?.cancel();
    _discoveryTimer = null;
  }

  /// Tell the backend which display is being streamed.
  Future<void> setStreamingDisplayId(String? displayId) async {
    if (!_backend.isSupported) return;

    try {
      await _backend.setStreamingDisplayId(displayId);
      if (displayId != null) {
        hlog('Set streaming display ID: $displayId', source: 'Window');
      }
    } on PlatformException catch (e) {
      hlog('setStreamingDisplayId failed: ${e.message}', source: 'Window');
    } catch (e) {
      hlog('setStreamingDisplayId failed: $e', source: 'Window');
    }
  }

  /// Broadcast the current window list to connected clients.
  void broadcastWindowList() {
    if (sendDataChannelMessage == null) {
      hlog('No data channel callback set', source: 'Window');
      return;
    }

    if (_windows.isEmpty) {
      hlog(
        'No windows cached, triggering discovery for new client',
        source: 'Window',
      );
      _discoverAndBroadcast();
      return;
    }

    _sendWindowList();
  }

  Future<WindowSnapshot?> _loadSnapshot() async {
    if (!_backend.isSupported) return null;

    try {
      return await _backend.getWindows();
    } on PlatformException catch (e) {
      hlog('getWindows failed: ${e.message}', source: 'Window');
    } catch (e) {
      hlog('getWindows failed: $e', source: 'Window');
    }
    return null;
  }

  Future<void> _discoverAndBroadcast() async {
    final snapshot = await _loadSnapshot();
    if (snapshot == null) return;

    _windows = snapshot.windows;
    _focusedWindowId = snapshot.focusedWindowId;
    if (_windows.isNotEmpty) _sendWindowList();
  }

  void _sendWindowList() async {
    final send = sendDataChannelMessage;
    if (send == null) return;

    final iconData = await _getFocusedWindowIcon();
    send({
      'type': kControlWindowList,
      'timestamp': DateTime.now().millisecondsSinceEpoch / 1000,
      'data': {
        'windows': _windows.map((window) => window.toMap()).toList(),
        if (_focusedWindowId != null) 'focusedWindowId': _focusedWindowId,
        if (iconData != null) 'focusedWindowIcon': iconData.base64Data,
      },
    });
  }

  /// Process an incoming data channel window message.
  Future<bool> processDataChannelMessage(String message) async {
    try {
      final json = jsonDecode(message) as Map<String, dynamic>;
      final type = json['type'] as String?;
      final data = json['data'] as Map<String, dynamic>? ?? {};

      switch (type) {
        case kControlWindowFocus:
          final windowId = data['windowId'] as String?;
          if (windowId == null) {
            hlog('window_focus missing windowId', source: 'Window');
            return false;
          }
          return _handleWindowFocus(windowId);

        case kControlWindowFit:
          final windowId = data['windowId'] as String?;
          final visibleRegion = data['visibleRegion'] as Map<String, dynamic>?;
          if (windowId == null || visibleRegion == null) {
            hlog('window_fit missing required fields', source: 'Window');
            return false;
          }
          return _handleWindowFit(windowId, visibleRegion);

        case kControlIconRequest:
          final hash = data['hash'] as String?;
          if (hash == null) {
            hlog('icon_request missing hash', source: 'Window');
            return false;
          }
          return _handleIconRequest(hash);

        default:
          return false;
      }
    } catch (e) {
      hlog('Failed to parse message: $e', source: 'Window');
      return false;
    }
  }

  Future<void> _updateWindows() async {
    final snapshot = await _loadSnapshot();
    if (snapshot == null) return;

    final changed = _hasWindowsChanged(
      snapshot.windows,
      snapshot.focusedWindowId,
    );
    _windows = snapshot.windows;
    _focusedWindowId = snapshot.focusedWindowId;
    if (changed) broadcastWindowList();
  }

  bool _hasWindowsChanged(List<WindowInfo> newWindows, String? newFocusedId) {
    if (_focusedWindowId != newFocusedId) return true;
    if (_windows.length != newWindows.length) return true;

    final oldIds = _windows.map((window) => window.id).toSet();
    final newIds = newWindows.map((window) => window.id).toSet();
    if (oldIds.difference(newIds).isNotEmpty ||
        newIds.difference(oldIds).isNotEmpty) {
      return true;
    }

    for (final newWindow in newWindows) {
      final oldWindow = _windows.firstWhere(
        (window) => window.id == newWindow.id,
        orElse: () => newWindow,
      );
      if (oldWindow.title != newWindow.title ||
          oldWindow.bounds != newWindow.bounds) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _handleWindowFocus(String windowId) async {
    hlog('Handling window focus request: $windowId', source: 'Window');
    final success = await focusWindow(windowId);

    sendDataChannelMessage?.call({
      'type': kControlWindowFocus,
      'timestamp': DateTime.now().millisecondsSinceEpoch / 1000,
      'data': {'windowId': windowId, 'success': success},
    });

    if (success) _focusedWindowId = windowId;
    return success;
  }

  Future<bool> _handleWindowFit(
    String windowId,
    Map<String, dynamic> visibleRegion,
  ) async {
    hlog('Handling window fit request: $windowId', source: 'Window');

    try {
      return setWindowBounds(
        windowId: windowId,
        x: (visibleRegion['x'] as num).toDouble(),
        y: (visibleRegion['y'] as num).toDouble(),
        width: (visibleRegion['width'] as num).toDouble(),
        height: (visibleRegion['height'] as num).toDouble(),
      );
    } catch (e) {
      hlog('setWindowBounds failed: $e', source: 'Window');
      return false;
    }
  }

  Future<bool> _handleIconRequest(String hash) async {
    hlog('Handling icon request: $hash', source: 'Window');
    final window = _findWindowByIconHash(hash);
    if (window == null) return false;

    final iconData = await _loadWindowIcon(window.id, iconHash: hash);
    if (iconData == null) return false;

    sendDataChannelMessage?.call({
      'type': kControlIconData,
      'timestamp': DateTime.now().millisecondsSinceEpoch / 1000,
      'data': {'hash': hash, 'data': iconData.base64Data},
    });
    return true;
  }

  Future<WindowIconData?> _getFocusedWindowIcon() async {
    final focusedId = _focusedWindowId;
    if (focusedId == null) return null;

    final window = _findWindow(focusedId);
    return _loadWindowIcon(focusedId, iconHash: window?.iconHash);
  }

  WindowInfo? _findWindow(String windowId) {
    for (final window in _windows) {
      if (window.id == windowId) return window;
    }
    return null;
  }

  WindowInfo? _findWindowByIconHash(String hash) {
    for (final window in _windows) {
      if (window.iconHash == hash) return window;
    }
    return null;
  }

  Future<WindowIconData?> _loadWindowIcon(
    String windowId, {
    String? iconHash,
  }) async {
    if (!_backend.isSupported) return null;

    try {
      return await _backend.getWindowIcon(
        windowId: windowId,
        iconHash: iconHash,
      );
    } on PlatformException catch (e) {
      hlog('getWindowIcon failed: ${e.message}', source: 'Window');
    } catch (e) {
      hlog('getWindowIcon failed: $e', source: 'Window');
    }
    return null;
  }

  /// Get all windows directly from the selected backend.
  Future<List<WindowInfo>> getWindows() async {
    final snapshot = await _loadSnapshot();
    return snapshot?.windows ?? [];
  }

  /// Focus a specific window.
  Future<bool> focusWindow(String windowId) async {
    if (!_backend.isSupported) return false;

    try {
      return await _backend.focusWindow(windowId);
    } on PlatformException catch (e) {
      hlog('focusWindow failed: ${e.message}', source: 'Window');
    } catch (e) {
      hlog('focusWindow failed: $e', source: 'Window');
    }
    return false;
  }

  /// Set normalized window bounds relative to the streaming display.
  Future<bool> setWindowBounds({
    required String windowId,
    required double x,
    required double y,
    required double width,
    required double height,
  }) async {
    if (!_backend.isSupported) return false;

    try {
      return await _backend.setWindowBounds(
        windowId: windowId,
        x: x,
        y: y,
        width: width,
        height: height,
      );
    } on PlatformException catch (e) {
      hlog('setWindowBounds failed: ${e.message}', source: 'Window');
    } catch (e) {
      hlog('setWindowBounds failed: $e', source: 'Window');
    }
    return false;
  }

  /// Get icon data for a window.
  Future<WindowIconData?> getWindowIcon(String windowId) {
    final window = _findWindow(windowId);
    return _loadWindowIcon(windowId, iconHash: window?.iconHash);
  }
}
