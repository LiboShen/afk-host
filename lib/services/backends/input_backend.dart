/// Defines host input injection backends and selects the platform implementation.
library;

import 'dart:io';

import 'package:flutter/services.dart';

import '../linux/linux_input_handler.dart';
import '../linux/linux_platform_helper.dart';
import '../log_service.dart';

/// Platform boundary for mouse, keyboard, and clipboard input injection.
abstract interface class InputBackend {
  Future<bool> mouseMove({required double x, required double y});

  Future<bool> mouseDown({
    required double x,
    required double y,
    required int button,
  });

  Future<bool> mouseUp({
    required double x,
    required double y,
    required int button,
  });

  Future<bool> doubleClick({required double x, required double y});

  Future<bool> scroll({
    required double x,
    required double y,
    required double deltaX,
    required double deltaY,
  });

  Future<bool> keyDown({required int keyCode});

  Future<bool> keyUp({required int keyCode});

  Future<bool> keyPress({required int keyCode, String? character});

  Future<bool> pasteText(String text);

  /// Post the platform shortcut without reading or replacing the clipboard.
  Future<bool> pasteCurrent();

  /// Select the input implementation once for the current desktop session.
  factory InputBackend.forCurrentPlatform() {
    if (Platform.isLinux && !isX11Session()) {
      return WaylandInputBackend();
    }
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      return MethodChannelInputBackend();
    }
    return UnsupportedInputBackend();
  }
}

/// Input backend shared by native macOS, Windows, and X11 method channels.
class MethodChannelInputBackend implements InputBackend {
  static const _defaultChannel = MethodChannel('app.afkdev.input_injection');

  final MethodChannel _channel;

  MethodChannelInputBackend({MethodChannel? channel})
    : _channel = channel ?? _defaultChannel;

  Future<bool> _invoke(String method, [Map<String, dynamic>? arguments]) async {
    try {
      final result = await _channel.invokeMethod<bool>(method, arguments);
      return result ?? false;
    } on PlatformException catch (e) {
      hlog('$method failed: ${e.message}', source: 'Input');
      return false;
    }
  }

  @override
  Future<bool> mouseMove({required double x, required double y}) =>
      _invoke('mouseMove', {'x': x, 'y': y});

  @override
  Future<bool> mouseDown({
    required double x,
    required double y,
    required int button,
  }) => _invoke('mouseDown', {'x': x, 'y': y, 'button': button});

  @override
  Future<bool> mouseUp({
    required double x,
    required double y,
    required int button,
  }) => _invoke('mouseUp', {'x': x, 'y': y, 'button': button});

  @override
  Future<bool> doubleClick({required double x, required double y}) =>
      _invoke('doubleClick', {'x': x, 'y': y});

  @override
  Future<bool> scroll({
    required double x,
    required double y,
    required double deltaX,
    required double deltaY,
  }) => _invoke('scroll', {'x': x, 'y': y, 'deltaX': deltaX, 'deltaY': deltaY});

  @override
  Future<bool> keyDown({required int keyCode}) =>
      _invoke('keyDown', {'keyCode': keyCode});

  @override
  Future<bool> keyUp({required int keyCode}) =>
      _invoke('keyUp', {'keyCode': keyCode});

  @override
  Future<bool> keyPress({required int keyCode, String? character}) =>
      _invoke('keyPress', {'keyCode': keyCode, 'character': ?character});

  @override
  Future<bool> pasteText(String text) => _invoke('pasteText', {'text': text});

  @override
  Future<bool> pasteCurrent() async =>
      Platform.isMacOS && await _invoke('pasteCurrent');
}

/// Input backend for Wayland's xdg-desktop-portal session.
class WaylandInputBackend implements InputBackend {
  final LinuxInputHandler _handler;

  WaylandInputBackend({LinuxInputHandler? handler})
    : _handler = handler ?? LinuxInputHandler.shared;

  @override
  Future<bool> mouseMove({required double x, required double y}) =>
      _handler.mouseMove(x: x, y: y);

  @override
  Future<bool> mouseDown({
    required double x,
    required double y,
    required int button,
  }) => _handler.mouseDown(x: x, y: y, button: button);

  @override
  Future<bool> mouseUp({
    required double x,
    required double y,
    required int button,
  }) => _handler.mouseUp(x: x, y: y, button: button);

  @override
  Future<bool> doubleClick({required double x, required double y}) =>
      _handler.doubleClick(x: x, y: y);

  @override
  Future<bool> scroll({
    required double x,
    required double y,
    required double deltaX,
    required double deltaY,
  }) => _handler.scroll(x: x, y: y, deltaX: deltaX, deltaY: deltaY);

  @override
  Future<bool> keyDown({required int keyCode}) =>
      _handler.keyDown(keyCode: keyCode);

  @override
  Future<bool> keyUp({required int keyCode}) =>
      _handler.keyUp(keyCode: keyCode);

  @override
  Future<bool> keyPress({required int keyCode, String? character}) =>
      _handler.keyPress(keyCode: keyCode, character: character);

  @override
  Future<bool> pasteText(String text) => _handler.pasteText(text);

  @override
  Future<bool> pasteCurrent() async => false;
}

/// Input backend used on unsupported host platforms.
class UnsupportedInputBackend implements InputBackend {
  Future<bool> _unsupported() async {
    hlog('Input injection not supported on this platform', source: 'Input');
    return false;
  }

  @override
  Future<bool> mouseMove({required double x, required double y}) =>
      _unsupported();

  @override
  Future<bool> mouseDown({
    required double x,
    required double y,
    required int button,
  }) => _unsupported();

  @override
  Future<bool> mouseUp({
    required double x,
    required double y,
    required int button,
  }) => _unsupported();

  @override
  Future<bool> doubleClick({required double x, required double y}) =>
      _unsupported();

  @override
  Future<bool> scroll({
    required double x,
    required double y,
    required double deltaX,
    required double deltaY,
  }) => _unsupported();

  @override
  Future<bool> keyDown({required int keyCode}) => _unsupported();

  @override
  Future<bool> keyUp({required int keyCode}) => _unsupported();

  @override
  Future<bool> keyPress({required int keyCode, String? character}) =>
      _unsupported();

  @override
  Future<bool> pasteText(String text) => _unsupported();

  @override
  Future<bool> pasteCurrent() => _unsupported();
}
