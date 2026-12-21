/// Defines host window backends and selects the platform implementation.
library;

import 'dart:io';

import 'package:flutter/services.dart';

import '../../models/window_info.dart';
import '../linux/linux_platform_helper.dart';
import '../linux/x11_window_manager.dart';
import '../log_service.dart';

/// One platform snapshot of visible windows and current focus.
class WindowSnapshot {
  final List<WindowInfo> windows;
  final String? focusedWindowId;

  const WindowSnapshot({required this.windows, this.focusedWindowId});
}

/// Platform boundary for discovering and manipulating desktop windows.
abstract interface class WindowBackend {
  bool get isSupported;

  Future<WindowSnapshot> getWindows();

  Future<void> setStreamingDisplayId(String? displayId);

  Future<bool> focusWindow(String windowId);

  Future<bool> setWindowBounds({
    required String windowId,
    required double x,
    required double y,
    required double width,
    required double height,
  });

  Future<WindowIconData?> getWindowIcon({
    required String windowId,
    String? iconHash,
  });

  /// Select the window implementation once for the current desktop session.
  factory WindowBackend.forCurrentPlatform() {
    if (Platform.isLinux && isX11Session()) {
      return X11WindowBackend();
    }
    if (Platform.isMacOS || Platform.isWindows) {
      return MethodChannelWindowBackend();
    }
    return UnsupportedWindowBackend();
  }
}

/// Window backend shared by native macOS and Windows method channels.
class MethodChannelWindowBackend implements WindowBackend {
  static const _defaultChannel = MethodChannel('app.afkdev.window_manager');

  final MethodChannel _channel;

  MethodChannelWindowBackend({MethodChannel? channel})
    : _channel = channel ?? _defaultChannel;

  @override
  bool get isSupported => true;

  @override
  Future<WindowSnapshot> getWindows() async {
    final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
      'getWindows',
    );
    if (result == null) {
      return const WindowSnapshot(windows: []);
    }

    final rawWindows = result['windows'] as List<dynamic>? ?? [];
    return WindowSnapshot(
      windows: rawWindows
          .map((window) => WindowInfo.fromMap(window as Map<dynamic, dynamic>))
          .toList(),
      focusedWindowId: result['focusedWindowId'] as String?,
    );
  }

  @override
  Future<void> setStreamingDisplayId(String? displayId) async {
    if (displayId == null) {
      hlog('Clearing streaming display ID', source: 'Window');
      return;
    }

    final nativeDisplayId = int.tryParse(displayId);
    if (nativeDisplayId == null) {
      hlog('Invalid display ID format: $displayId', source: 'Window');
      return;
    }

    await _channel.invokeMethod<void>('setStreamingDisplayId', {
      'displayId': nativeDisplayId,
    });
  }

  @override
  Future<bool> focusWindow(String windowId) async {
    final result = await _channel.invokeMethod<bool>('focusWindow', {
      'id': windowId,
    });
    return result ?? false;
  }

  @override
  Future<bool> setWindowBounds({
    required String windowId,
    required double x,
    required double y,
    required double width,
    required double height,
  }) async {
    final result = await _channel.invokeMethod<bool>('setWindowBounds', {
      'id': windowId,
      'x': x,
      'y': y,
      'width': width,
      'height': height,
    });
    return result ?? false;
  }

  @override
  Future<WindowIconData?> getWindowIcon({
    required String windowId,
    String? iconHash,
  }) async {
    final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
      'getWindowIcon',
      {'id': windowId},
    );
    return result == null ? null : WindowIconData.fromMap(result);
  }
}

/// Window backend for Linux X11 sessions.
class X11WindowBackend implements WindowBackend {
  final X11WindowManager _manager;

  X11WindowBackend({X11WindowManager? manager})
    : _manager = manager ?? X11WindowManager.shared;

  @override
  bool get isSupported => true;

  @override
  Future<WindowSnapshot> getWindows() async {
    final result = await _manager.getWindowsAsWindowInfo();
    return WindowSnapshot(
      windows: result.windows,
      focusedWindowId: result.focusedWindowId,
    );
  }

  @override
  Future<void> setStreamingDisplayId(String? displayId) async {
    if (displayId != null) {
      hlog('Set streaming display ID (X11): $displayId', source: 'Window');
    }
  }

  @override
  Future<bool> focusWindow(String windowId) => _manager.focusWindow(windowId);

  @override
  Future<bool> setWindowBounds({
    required String windowId,
    required double x,
    required double y,
    required double width,
    required double height,
  }) => _manager.setWindowBounds(
    windowId: windowId,
    normX: x,
    normY: y,
    normWidth: width,
    normHeight: height,
  );

  @override
  Future<WindowIconData?> getWindowIcon({
    required String windowId,
    String? iconHash,
  }) async {
    final icon = _manager.getIconByHash(iconHash ?? '');
    if (icon == null) return null;
    return WindowIconData(hash: icon.hash, base64Data: icon.base64Data);
  }
}

/// Window backend used where desktop window management is unavailable.
class UnsupportedWindowBackend implements WindowBackend {
  @override
  bool get isSupported => false;

  @override
  Future<WindowSnapshot> getWindows() async =>
      const WindowSnapshot(windows: []);

  @override
  Future<void> setStreamingDisplayId(String? displayId) async {}

  @override
  Future<bool> focusWindow(String windowId) async => false;

  @override
  Future<bool> setWindowBounds({
    required String windowId,
    required double x,
    required double y,
    required double width,
    required double height,
  }) async => false;

  @override
  Future<WindowIconData?> getWindowIcon({
    required String windowId,
    String? iconHash,
  }) async => null;
}
