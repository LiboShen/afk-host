/// App host service for communicating with the native macOS menu bar.
/// Receives commands from native (showPairing, showSettings, and the window
/// close/quit questions) and sends state updates (connection status, paired
/// device count, running terminal sessions) to native.
///
/// Other platforms implement only the part of this channel their shell has a
/// use for: the Linux runner asks the window-close question and nothing else,
/// so every call that addresses a menu bar stays macOS-only.
library;

import 'dart:io';

import 'package:flutter/services.dart';

import 'host_lifecycle.dart';

typedef VoidCallback = void Function();
typedef AsyncCallback = Future<void> Function();

/// Answers a native lifecycle question: may the window hide, may the app quit.
typedef ConfirmCallback = Future<bool> Function();

/// Service for bridging between Flutter and native menu bar UI.
class AppHostService {
  static const _channel = MethodChannel('app.afkdev.app_host');

  static final AppHostService shared = AppHostService._();

  AppHostService._() {
    _setupMethodChannel();
  }

  VoidCallback? onShowPairing;
  VoidCallback? onShowSettings;
  VoidCallback? onShowTerminal;
  AsyncCallback? onQuit;

  /// Asked before the window hides. Answering false keeps it open.
  ConfirmCallback? onConfirmWindowClose;

  /// Asked before shutdown starts. Answering false cancels the quit; nothing
  /// has been torn down at that point.
  ConfirmCallback? onConfirmQuit;

  void _setupMethodChannel() {
    if (!nativeShellAsksLifecycleQuestions()) return;

    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'showPairing':
          onShowPairing?.call();
          break;
        case 'showSettings':
          onShowSettings?.call();
          break;
        case 'showTerminal':
          onShowTerminal?.call();
          break;
        case 'confirmWindowClose':
          // No handler means nothing is running that a close could surprise
          // anyone about, so let the window hide as it always did.
          return await onConfirmWindowClose?.call() ?? true;
        case 'confirmQuit':
          return await onConfirmQuit?.call() ?? true;
        case 'quit':
          await onQuit?.call();
          break;
      }
      return null;
    });
  }

  /// Update the native menu bar with current state
  Future<void> updateState({
    required bool isConnectedToServer,
    required bool isStreaming,
    required int connectedClientCount,
    required int pairedDeviceCount,
    List<String>? pairedDeviceNames,
    required String statusMessage,
    String? errorMessage,
  }) async {
    if (!Platform.isMacOS) return;

    try {
      await _channel.invokeMethod('updateState', {
        'isConnectedToServer': isConnectedToServer,
        'isStreaming': isStreaming,
        'connectedClientCount': connectedClientCount,
        'pairedDeviceCount': pairedDeviceCount,
        'pairedDeviceNames': pairedDeviceNames ?? [],
        'statusMessage': statusMessage,
        'errorMessage': errorMessage ?? '',
      });
    } on PlatformException {
      // Native side may not be ready yet
    } on MissingPluginException {
      // Native plugin not registered yet
    }
  }

  /// Tell the menu bar how many terminal sessions are running.
  Future<void> updateTerminalSessionCount(int count) async {
    if (!Platform.isMacOS) return;

    try {
      await _channel.invokeMethod('updateTerminalSessionCount', {
        'count': count,
      });
    } on PlatformException {
      // Native side may not be ready yet
    } on MissingPluginException {
      // Native plugin not registered yet
    }
  }

  /// Bring the window up to ask the user something. Quit reaches this from the
  /// status item, where there may be no window on screen to ask in.
  Future<void> showWindowForPrompt() async {
    if (!Platform.isMacOS) return;

    try {
      await _channel.invokeMethod('showWindowForPrompt');
    } on PlatformException {
      // Ignore
    } on MissingPluginException {
      // Ignore
    }
  }

  /// Put the window back the way [showWindowForPrompt] found it, so a
  /// cancelled prompt leaves nothing behind.
  Future<void> restoreWindowAfterPrompt() async {
    if (!Platform.isMacOS) return;

    try {
      await _channel.invokeMethod('restoreWindowAfterPrompt');
    } on PlatformException {
      // Ignore
    } on MissingPluginException {
      // Ignore
    }
  }

  /// Notify native that pairing completed successfully
  Future<void> notifyPairingComplete({required String deviceName}) async {
    if (!Platform.isMacOS) return;

    try {
      await _channel.invokeMethod('notifyPairingComplete', {
        'deviceName': deviceName,
      });
    } on PlatformException {
      // Ignore
    } on MissingPluginException {
      // Ignore
    }
  }

  /// Show the main Flutter window (for onboarding)
  Future<void> showMainWindow() async {
    if (!Platform.isMacOS) return;

    try {
      await _channel.invokeMethod('showMainWindow');
    } on PlatformException {
      // Ignore
    } on MissingPluginException {
      // Ignore
    }
  }

  /// Hide the main Flutter window
  Future<void> hideMainWindow() async {
    if (!Platform.isMacOS) return;

    try {
      await _channel.invokeMethod('hideMainWindow');
    } on PlatformException {
      // Ignore
    } on MissingPluginException {
      // Ignore
    }
  }
}
