/// Controls macOS display wake, capture demand/recovery, and session idle deferral.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'log_service.dart';

class DisplayWakeService {
  DisplayWakeService._();
  static final shared = DisplayWakeService._();

  static const _channel = MethodChannel('app.afkdev.display_wake');

  /// Only macOS currently implements session-scoped idle-lock prevention.
  bool get supportsAutoLockPrevention =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// Defers idle-triggered sleep and locking without changing system settings.
  /// Does not unlock an already locked host or override manual/managed locks.
  Future<bool> setPreventAutoLock(bool enabled) async {
    if (!supportsAutoLockPrevention) return false;
    try {
      return await _channel.invokeMethod<bool>('setPreventAutoLock', enabled) ??
          false;
    } catch (error) {
      hlog(
        'Failed to set automatic lock prevention: $error',
        source: 'DisplayWakeService',
      );
      return false;
    }
  }

  /// Suspends shared video capture while preserving WebRTC tracks.
  /// System audio uses a minimal audio-only stream; switching streams may
  /// briefly interrupt samples. Other backends retain sender-only pauses.
  Future<bool> setVideoCapturePaused(bool paused) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return true;
    try {
      return await _channel.invokeMethod<bool>('setVideoCapturePaused', {
            'paused': paused,
          }) ??
          false;
    } catch (error) {
      hlog(
        'Failed to set video capture pause: $error',
        source: 'DisplayWakeService',
      );
      return false;
    }
  }

  /// Reconfigures SCK audio without replacing the negotiated audio/video tracks.
  Future<bool> setSystemAudioCaptureEnabled(bool enabled) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return true;
    try {
      return await _channel.invokeMethod<bool>('setSystemAudioCaptureEnabled', {
            'enabled': enabled,
          }) ??
          false;
    } catch (error) {
      hlog(
        'Failed to set system audio capture: $error',
        source: 'DisplayWakeService',
      );
      return false;
    }
  }

  /// Restart native capture beneath the existing WebRTC source and tracks.
  /// Non-macOS hosts do not use the ScreenCaptureKit recovery path.
  Future<bool> refreshVideoCapture() async {
    if (!Platform.isMacOS) return true;
    try {
      final result = await _channel.invokeMethod<bool>('refreshVideoCapture');
      hlog('Capture refresh queued: $result', source: 'DisplayWakeService');
      return result ?? false;
    } catch (e) {
      hlog('Failed to refresh capture: $e', source: 'DisplayWakeService');
      return false;
    }
  }

  /// Request display wake so screen capture can produce fresh frames.
  /// Returns true if successful, false otherwise.
  /// No-op on non-macOS platforms.
  Future<bool> wakeDisplay() async {
    if (!Platform.isMacOS) {
      return true; // No-op on other platforms
    }

    try {
      final result = await _channel.invokeMethod<bool>('wakeDisplay');
      hlog('Display wake result: $result', source: 'DisplayWakeService');
      return result ?? false;
    } catch (e) {
      hlog('Failed to wake display: $e', source: 'DisplayWakeService');
      return false;
    }
  }
}
