/// Parses remote input messages and delegates injection to an input backend.
library;

import 'dart:convert';

import 'package:afk_shared/afk_shared.dart';

import 'backends/input_backend.dart';
import 'log_service.dart';

/// Service that validates and routes mouse, keyboard, and clipboard input.
class InputService {
  static final InputService shared = InputService();

  final InputBackend _backend;

  InputService({InputBackend? backend})
    : _backend = backend ?? InputBackend.forCurrentPlatform();

  /// Process an incoming data channel message containing an input event.
  Future<bool> processDataChannelMessage(String message) async {
    try {
      final json = jsonDecode(message) as Map<String, dynamic>;
      final type = json['type'] as String?;
      final data = json['data'] as Map<String, dynamic>? ?? {};

      if (type == null) {
        hlog('Message missing type field', source: 'Input');
        return false;
      }

      return await processInputEvent(type: type, data: data);
    } catch (e) {
      hlog('Failed to parse message: $e', source: 'Input');
      return false;
    }
  }

  /// Process a validated input event type and payload.
  Future<bool> processInputEvent({
    required String type,
    required Map<String, dynamic> data,
  }) async {
    switch (type) {
      case kInputCursorButton:
        final x = (data['x'] as num?)?.toDouble();
        final y = (data['y'] as num?)?.toDouble();
        final button = data['button'] as String?;
        final action = data['action'] as String?;
        if (x == null || y == null || button == null || action == null) {
          hlog('Invalid cursor_button data format', source: 'Input');
          return false;
        }
        return processCursorButton(x: x, y: y, button: button, action: action);

      case kInputCursorMove:
        final x = (data['x'] as num?)?.toDouble();
        final y = (data['y'] as num?)?.toDouble();
        if (x == null || y == null) {
          hlog('Invalid cursor_move data format', source: 'Input');
          return false;
        }
        return mouseMove(x: x, y: y);

      case kInputCursorScroll:
        final x = (data['x'] as num?)?.toDouble();
        final y = (data['y'] as num?)?.toDouble();
        final deltaX = (data['deltaX'] as num?)?.toDouble();
        final deltaY = (data['deltaY'] as num?)?.toDouble();
        if (x == null || y == null || deltaX == null || deltaY == null) {
          hlog('Invalid cursor_scroll data format', source: 'Input');
          return false;
        }
        return scroll(x: x, y: y, deltaX: deltaX, deltaY: deltaY);

      case kInputKey:
        final keyCode = data['keyCode'] as int?;
        final keyType = data['type'] as String?;
        final character = data['character'] as String?;
        if (keyCode == null || keyType == null) {
          hlog('Invalid key_input data format', source: 'Input');
          return false;
        }
        return processKeyInput(
          keyCode: keyCode,
          type: keyType,
          character: character,
        );

      case kInputVoice:
        final text = data['text'] as String?;
        if (text == null || text.isEmpty) {
          hlog('Invalid voice_input data format', source: 'Input');
          return false;
        }
        return pasteText(text);

      case kInputPasteCurrent:
        if (data.isNotEmpty) return false;
        return _backend.pasteCurrent();

      case kInputClipboardPaste:
        final text = data['text'] as String?;
        if (text == null || text.isEmpty) {
          hlog('Invalid clipboard_paste data format', source: 'Input');
          return false;
        }
        return pasteText(text);

      // Legacy message types retained for backwards compatibility.
      case kInputTouch:
        final x = (data['x'] as num?)?.toDouble();
        final y = (data['y'] as num?)?.toDouble();
        final touchType = data['type'] as String?;
        if (x == null || y == null || touchType == null) {
          hlog('Invalid input_touch data format', source: 'Input');
          return false;
        }
        return processTouchInput(x: x, y: y, type: touchType);

      case kInputScroll:
        final x = (data['x'] as num?)?.toDouble();
        final y = (data['y'] as num?)?.toDouble();
        final deltaX = (data['deltaX'] as num?)?.toDouble();
        final deltaY = (data['deltaY'] as num?)?.toDouble();
        if (x == null || y == null || deltaX == null || deltaY == null) {
          hlog('Invalid input_scroll data format', source: 'Input');
          return false;
        }
        return scroll(x: x, y: y, deltaX: deltaX, deltaY: deltaY);

      default:
        hlog('Unknown input event type: $type', source: 'Input');
        return false;
    }
  }

  /// Process a cursor button message.
  Future<bool> processCursorButton({
    required double x,
    required double y,
    required String button,
    required String action,
  }) async {
    switch (button) {
      case 'left':
        switch (action) {
          case 'down':
            return mouseDown(x: x, y: y, button: 0);
          case 'up':
            return mouseUp(x: x, y: y, button: 0);
          case 'double_click':
            return doubleClick(x: x, y: y);
          default:
            hlog('Unknown left button action: $action', source: 'Input');
            return false;
        }
      case 'right':
        switch (action) {
          case 'down':
            return mouseDown(x: x, y: y, button: 1);
          case 'up':
            return mouseUp(x: x, y: y, button: 1);
          default:
            hlog('Unknown right button action: $action', source: 'Input');
            return false;
        }
      default:
        hlog('Unknown button: $button', source: 'Input');
        return false;
    }
  }

  /// Process the legacy touch input format.
  Future<bool> processTouchInput({
    required double x,
    required double y,
    required String type,
  }) async {
    switch (type) {
      case 'down':
        return mouseDown(x: x, y: y, button: 0);
      case 'up':
        return mouseUp(x: x, y: y, button: 0);
      case 'move':
        return mouseMove(x: x, y: y);
      case 'double_click':
        return doubleClick(x: x, y: y);
      case 'right_down':
        return mouseDown(x: x, y: y, button: 1);
      case 'right_up':
        return mouseUp(x: x, y: y, button: 1);
      default:
        hlog('Unknown touch type: $type', source: 'Input');
        return false;
    }
  }

  /// Process key input with an X11 keysym code.
  Future<bool> processKeyInput({
    required int keyCode,
    required String type,
    String? character,
  }) async {
    switch (type) {
      case 'down':
        return keyDown(keyCode: keyCode);
      case 'up':
        return keyUp(keyCode: keyCode);
      case 'press':
        return keyPress(keyCode: keyCode, character: character);
      default:
        hlog('Unknown key type: $type', source: 'Input');
        return false;
    }
  }

  Future<bool> mouseMove({required double x, required double y}) =>
      _backend.mouseMove(x: x, y: y);

  Future<bool> mouseDown({
    required double x,
    required double y,
    required int button,
  }) => _backend.mouseDown(x: x, y: y, button: button);

  Future<bool> mouseUp({
    required double x,
    required double y,
    required int button,
  }) => _backend.mouseUp(x: x, y: y, button: button);

  Future<bool> doubleClick({required double x, required double y}) =>
      _backend.doubleClick(x: x, y: y);

  Future<bool> scroll({
    required double x,
    required double y,
    required double deltaX,
    required double deltaY,
  }) => _backend.scroll(x: x, y: y, deltaX: deltaX, deltaY: deltaY);

  Future<bool> keyDown({required int keyCode}) =>
      _backend.keyDown(keyCode: keyCode);

  Future<bool> keyUp({required int keyCode}) =>
      _backend.keyUp(keyCode: keyCode);

  Future<bool> keyPress({required int keyCode, String? character}) =>
      _backend.keyPress(keyCode: keyCode, character: character);

  Future<bool> pasteText(String text) => _backend.pasteText(text);
}
