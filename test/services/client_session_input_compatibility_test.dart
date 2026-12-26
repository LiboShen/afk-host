/// Pins GUI input compatibility for clients that mistake terminal for input.
library;

import 'dart:convert';

import 'package:afk_host/services/backends/input_backend.dart';
import 'package:afk_host/services/client_session.dart';
import 'package:afk_host/services/input_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

class _RecordingDelegate implements ClientSessionDelegate {
  final List<(String, String)> controls = [];
  final List<(String, Uint8List)> terminalFrames = [];

  @override
  void onSessionDataChannelMessage(String deviceId, String message) {
    controls.add((deviceId, message));
  }

  @override
  void onSessionTerminalChannelMessage(String deviceId, Uint8List data) {
    terminalFrames.add((deviceId, data));
  }

  @override
  void noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test.afk.input_compatibility');
  late List<MethodCall> injected;
  late _RecordingDelegate delegate;
  late ClientSession session;
  late InputService input;

  setUp(() {
    injected = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          injected.add(call);
          return true;
        });
    delegate = _RecordingDelegate();
    session = ClientSession(
      deviceId: 'released-client',
      generation: 1,
      delegate: delegate,
    );
    input = InputService(backend: MethodChannelInputBackend(channel: channel));
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  final cases = <(String, Map<String, dynamic>, String)>[
    (
      'cursor_button',
      {'x': 0.25, 'y': 0.5, 'button': 'left', 'action': 'down'},
      'mouseDown',
    ),
    (
      'cursor_button',
      {'x': 0.25, 'y': 0.5, 'button': 'left', 'action': 'up'},
      'mouseUp',
    ),
    ('cursor_move', {'x': 0.25, 'y': 0.5}, 'mouseMove'),
    (
      'cursor_scroll',
      {'x': 0.25, 'y': 0.5, 'deltaX': 1, 'deltaY': -2},
      'scroll',
    ),
    ('key_input', {'keyCode': 65, 'type': 'down'}, 'keyDown'),
    ('key_input', {'keyCode': 65, 'type': 'up'}, 'keyUp'),
    (
      'key_input',
      {'keyCode': 65, 'type': 'press', 'character': 'A'},
      'keyPress',
    ),
    ('clipboard_paste', {'text': 'hello'}, 'pasteText'),
    ('input_touch', {'x': 0.25, 'y': 0.5, 'type': 'down'}, 'mouseDown'),
    (
      'input_scroll',
      {'x': 0.25, 'y': 0.5, 'deltaX': 1, 'deltaY': -2},
      'scroll',
    ),
  ];

  for (final (type, data, nativeMethod) in cases) {
    test(
      'terminal text $type reaches $nativeMethod via input dispatch',
      () async {
        final text = jsonEncode({
          'type': type,
          'timestamp': 123.0,
          'data': data,
        });
        session.handleTerminalDataChannelMessage(RTCDataChannelMessage(text));

        expect(delegate.controls, [('released-client', text)]);
        expect(delegate.terminalFrames, isEmpty);
        expect(
          await input.processDataChannelMessage(delegate.controls.single.$2),
          isTrue,
        );
        expect(injected.single.method, nativeMethod);
      },
    );
  }

  test('terminal probe text is never injected into a PTY or GUI', () {
    session.handleTerminalDataChannelMessage(
      RTCDataChannelMessage('afk-rtt:123'),
    );
    expect(delegate.controls, isEmpty);
    expect(delegate.terminalFrames, isEmpty);
  });

  test('binary terminal frames are never routed to GUI input', () {
    final frame = Uint8List.fromList([1, 65, 13]);
    session.handleTerminalDataChannelMessage(
      RTCDataChannelMessage.fromBinary(frame),
    );

    expect(delegate.controls, isEmpty);
    expect(delegate.terminalFrames.single.$1, 'released-client');
    expect(delegate.terminalFrames.single.$2, frame);
    expect(injected, isEmpty);
  });

  test('malformed terminal text still goes through input validation', () async {
    session.handleTerminalDataChannelMessage(RTCDataChannelMessage('not json'));

    expect(
      await input.processDataChannelMessage(delegate.controls.single.$2),
      isFalse,
    );
    expect(injected, isEmpty);
    expect(delegate.terminalFrames, isEmpty);
  });
}
