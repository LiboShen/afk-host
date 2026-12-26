/// Tests service routing through injected input, window, and permission backends.
library;

import 'dart:convert';

import 'package:afk_host/models/window_info.dart';
import 'package:afk_host/services/backends/input_backend.dart';
import 'package:afk_host/services/backends/permissions_backend.dart';
import 'package:afk_host/services/backends/window_backend.dart';
import 'package:afk_host/services/input_service.dart';
import 'package:afk_host/services/permissions_service.dart';
import 'package:afk_host/services/window_manager_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeInputBackend implements InputBackend {
  final List<String> calls = [];

  Future<bool> _record(String call) async {
    calls.add(call);
    return true;
  }

  @override
  Future<bool> mouseMove({required double x, required double y}) =>
      _record('move:$x:$y');

  @override
  Future<bool> mouseDown({
    required double x,
    required double y,
    required int button,
  }) => _record('down:$x:$y:$button');

  @override
  Future<bool> mouseUp({
    required double x,
    required double y,
    required int button,
  }) => _record('up:$x:$y:$button');

  @override
  Future<bool> doubleClick({required double x, required double y}) =>
      _record('double:$x:$y');

  @override
  Future<bool> scroll({
    required double x,
    required double y,
    required double deltaX,
    required double deltaY,
  }) => _record('scroll:$x:$y:$deltaX:$deltaY');

  @override
  Future<bool> keyDown({required int keyCode}) => _record('keyDown:$keyCode');

  @override
  Future<bool> keyUp({required int keyCode}) => _record('keyUp:$keyCode');

  @override
  Future<bool> keyPress({required int keyCode, String? character}) =>
      _record('keyPress:$keyCode:$character');

  @override
  Future<bool> pasteText(String text) => _record('paste:$text');

  @override
  Future<bool> pasteCurrent() => _record('pasteCurrent');
}

class _FakeWindowBackend implements WindowBackend {
  final WindowSnapshot snapshot;
  final List<String> focusedWindows = [];
  int getWindowsCalls = 0;
  ({String id, double x, double y, double width, double height})? lastBounds;

  _FakeWindowBackend(this.snapshot);

  @override
  bool get isSupported => true;

  @override
  Future<WindowSnapshot> getWindows() async {
    getWindowsCalls++;
    return snapshot;
  }

  @override
  Future<void> setStreamingDisplayId(String? displayId) async {}

  @override
  Future<bool> focusWindow(String windowId) async {
    focusedWindows.add(windowId);
    return true;
  }

  @override
  Future<bool> setWindowBounds({
    required String windowId,
    required double x,
    required double y,
    required double width,
    required double height,
  }) async {
    lastBounds = (id: windowId, x: x, y: y, width: width, height: height);
    return true;
  }

  @override
  Future<WindowIconData?> getWindowIcon({
    required String windowId,
    String? iconHash,
  }) async => WindowIconData(hash: iconHash ?? 'hash', base64Data: 'icon');
}

class _FakePermissionsBackend implements PermissionsBackend {
  int accessibilityRequests = 0;
  int screenRecordingRequests = 0;

  @override
  Future<bool> checkScreenRecording() async => true;

  @override
  Future<void> requestScreenRecording() async {
    screenRecordingRequests++;
  }

  @override
  Future<bool> checkAccessibility() async => false;

  @override
  Future<void> requestAccessibility() async {
    accessibilityRequests++;
  }

  @override
  Future<Map<String, bool>> checkAll() async => const {
    'screenRecording': true,
    'accessibility': false,
  };
}

void main() {
  test(
    'paste_current posts only a shortcut and rejects unexpected content',
    () async {
      final backend = _FakeInputBackend();
      final service = InputService(backend: backend);
      expect(
        await service.processInputEvent(type: 'paste_current', data: {}),
        isTrue,
      );
      expect(
        await service.processInputEvent(
          type: 'paste_current',
          data: {'text': 'rejected'},
        ),
        isFalse,
      );
      expect(backend.calls, ['pasteCurrent']);
    },
  );

  test('InputService routes parsed messages to its injected backend', () async {
    final backend = _FakeInputBackend();
    final service = InputService(backend: backend);

    final handled = await service.processDataChannelMessage(
      jsonEncode({
        'type': 'cursor_scroll',
        'data': {'x': 0.25, 'y': 0.5, 'deltaX': 1, 'deltaY': -2},
      }),
    );
    await service.keyPress(keyCode: 65, character: 'A');
    await service.pasteText('hello');

    expect(handled, isTrue);
    expect(backend.calls, [
      'scroll:0.25:0.5:1.0:-2.0',
      'keyPress:65:A',
      'paste:hello',
    ]);
  });

  test(
    'WindowManagerService reuses one backend window snapshot path',
    () async {
      const window = WindowInfo(
        id: '42',
        title: 'Editor',
        appName: 'Code',
        bounds: WindowBounds(x: 0, y: 0, width: 1, height: 1),
        iconHash: 'icon-hash',
      );
      final backend = _FakeWindowBackend(
        const WindowSnapshot(windows: [window], focusedWindowId: '42'),
      );
      final service = WindowManagerService(backend: backend);

      final windows = await service.getWindows();

      expect(windows, [window]);
      expect(backend.getWindowsCalls, 1);
    },
  );

  test(
    'WindowManagerService routes focus and bounds through its backend',
    () async {
      final backend = _FakeWindowBackend(const WindowSnapshot(windows: []));
      final service = WindowManagerService(backend: backend);
      final responses = <Map<String, dynamic>>[];
      service.sendDataChannelMessage = responses.add;

      final focused = await service.processDataChannelMessage(
        jsonEncode({
          'type': 'window_focus',
          'data': {'windowId': '42'},
        }),
      );
      final fitted = await service.processDataChannelMessage(
        jsonEncode({
          'type': 'window_fit',
          'data': {
            'windowId': '42',
            'visibleRegion': {'x': 0.1, 'y': 0.2, 'width': 0.7, 'height': 0.8},
          },
        }),
      );

      expect(focused, isTrue);
      expect(fitted, isTrue);
      expect(backend.focusedWindows, ['42']);
      expect(backend.lastBounds?.id, '42');
      expect(responses.single['data'], {'windowId': '42', 'success': true});
    },
  );

  test('PermissionsService delegates all permission ownership', () async {
    final backend = _FakePermissionsBackend();
    final service = PermissionsService(backend: backend);

    expect(await service.checkScreenRecording(), isTrue);
    expect(await service.checkAccessibility(), isFalse);
    expect(await service.hasAllPermissions(), isFalse);
    await service.requestScreenRecording();
    await service.requestAccessibility();

    expect(backend.screenRecordingRequests, 1);
    expect(backend.accessibilityRequests, 1);
  });
}
