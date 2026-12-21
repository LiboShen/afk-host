/// Defines host permission backends and selects the platform implementation.
library;

import 'dart:io';

import 'package:flutter/services.dart';

/// Platform boundary for screen-recording and accessibility permissions.
abstract interface class PermissionsBackend {
  Future<bool> checkScreenRecording();

  Future<void> requestScreenRecording();

  Future<bool> checkAccessibility();

  Future<void> requestAccessibility();

  Future<Map<String, bool>> checkAll();

  /// Select the permissions implementation once for the current host platform.
  factory PermissionsBackend.forCurrentPlatform() {
    if (Platform.isMacOS) return MethodChannelPermissionsBackend();
    return GrantedPermissionsBackend();
  }
}

/// macOS permission backend backed by the native permissions method channel.
class MethodChannelPermissionsBackend implements PermissionsBackend {
  static const _defaultChannel = MethodChannel('app.afkdev.permissions');

  final MethodChannel _channel;

  MethodChannelPermissionsBackend({MethodChannel? channel})
    : _channel = channel ?? _defaultChannel;

  @override
  Future<bool> checkScreenRecording() async {
    final result = await _channel.invokeMethod<bool>('checkScreenRecording');
    return result ?? false;
  }

  @override
  Future<void> requestScreenRecording() =>
      _channel.invokeMethod<void>('requestScreenRecording');

  @override
  Future<bool> checkAccessibility() async {
    final result = await _channel.invokeMethod<bool>('checkAccessibility');
    return result ?? false;
  }

  @override
  Future<void> requestAccessibility() =>
      _channel.invokeMethod<void>('requestAccessibility');

  @override
  Future<Map<String, bool>> checkAll() async {
    final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
      'checkAll',
    );
    if (result == null) {
      return const {'screenRecording': false, 'accessibility': false};
    }
    return {
      'screenRecording': result['screenRecording'] as bool? ?? false,
      'accessibility': result['accessibility'] as bool? ?? false,
    };
  }
}

/// Permission backend for platforms without explicit host permission prompts.
class GrantedPermissionsBackend implements PermissionsBackend {
  static const _granted = {'screenRecording': true, 'accessibility': true};

  @override
  Future<bool> checkScreenRecording() async => true;

  @override
  Future<void> requestScreenRecording() async {}

  @override
  Future<bool> checkAccessibility() async => true;

  @override
  Future<void> requestAccessibility() async {}

  @override
  Future<Map<String, bool>> checkAll() async => _granted;
}
