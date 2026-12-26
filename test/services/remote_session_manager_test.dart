/// Tests remote-client coordination around an injected shared capture service.
library;

import 'dart:async';
import 'dart:convert';

import 'package:afk_host/services/client_session.dart';
import 'package:afk_host/services/crypto_service.dart';
import 'package:afk_host/services/device_storage.dart';
import 'package:afk_host/services/display_wake_service.dart';
import 'package:afk_host/services/network_monitor_service.dart';
import 'package:afk_host/services/remote_session_manager.dart';
import 'package:afk_host/services/screen_capture_service.dart';
import 'package:afk_host/services/signaling_service.dart';
import 'package:afk_shared/afk_shared.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_private_key_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Completer<SharedScreenCapture?> captureCompleter;
  late _RecordingScreenCapture screenCapture;
  late _RecordingSignalingService signalingService;
  late _RecordingNetworkMonitor networkMonitor;
  late Map<String, _RecordingClientSession> sessions;
  late RemoteSessionManager manager;
  late _Board board;
  late int wakeCount;
  late Future<bool> Function() wakeDisplay;
  late int refreshCount;
  late List<CaptureDemand> demands;
  late Future<bool> Function(CaptureDemand) setCaptureDemand;
  late ValueNotifier<bool> preventAutoLockEnabled;
  late List<bool> autoLockRequests;
  late Future<bool> Function(bool) setPreventAutoLock;

  RemoteSessionManager createManager({
    Duration setupTimeout = const Duration(seconds: 30),
  }) {
    return RemoteSessionManager.forTesting(
      signalingService: signalingService,
      clipboardBoard: board,
      networkMonitor: networkMonitor,
      screenCapture: screenCapture,
      setupTimeout: setupTimeout,
      preventAutoLockEnabled: preventAutoLockEnabled,
      setPreventAutoLock: (enabled) {
        autoLockRequests.add(enabled);
        return setPreventAutoLock(enabled);
      },
      wakeDisplay: () {
        wakeCount++;
        return wakeDisplay();
      },
      setCaptureDemand: (demand) {
        demands.add(demand);
        return setCaptureDemand(demand);
      },
      refreshVideoCapture: () async {
        refreshCount++;
        return true;
      },
      clientSessionFactory:
          ({
            required String deviceId,
            required int generation,
            required ClientSessionDelegate delegate,
            List<Map<String, dynamic>> clientIceServers = const [],
            bool tunnelEnabled = false,
          }) {
            final session = _RecordingClientSession(
              deviceId: deviceId,
              generation: generation,
              delegate: delegate,
              clientIceServers: clientIceServers,
              tunnelEnabled: tunnelEnabled,
            );
            sessions[deviceId] = session;
            return session;
          },
    );
  }

  /// Replaces the default manager with one using a short setup deadline.
  Future<void> useSetupTimeout(Duration setupTimeout) async {
    final previous = manager;
    manager = createManager(setupTimeout: setupTimeout);
    previous.dispose();
  }

  void completeCapture() {
    captureCompleter.complete(
      SharedScreenCapture(
        mediaStream: _FakeMediaStream(),
        videoTrack: _FakeMediaStreamTrack(),
      ),
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DeviceStorage.shared.initialize(
      privateKeyStore: FakePrivateKeyStore(),
    );
    final privateKey = Uint8List(32);
    await DeviceStorage.shared.storeKeyPair(
      privateKey,
      await CryptoService.publicKeyBase64ForSeed(privateKey),
    );
    await DeviceStorage.shared.addPairedClient(
      PairedClient(deviceId: 'device-a', publicKey: 'public-key-a'),
    );
    await DeviceStorage.shared.addPairedClient(
      PairedClient(deviceId: 'device-b', publicKey: 'public-key-b'),
    );

    captureCompleter = Completer<SharedScreenCapture?>();
    screenCapture = _RecordingScreenCapture(captureCompleter);
    signalingService = _RecordingSignalingService();
    networkMonitor = _RecordingNetworkMonitor();
    sessions = {};
    wakeCount = 0;
    wakeDisplay = () async => true;
    refreshCount = 0;
    demands = [];
    setCaptureDemand = (_) async => true;
    preventAutoLockEnabled = ValueNotifier(false);
    autoLockRequests = [];
    setPreventAutoLock = (_) async => true;
    board = _Board();
    manager = createManager();
  });

  tearDown(() async {
    if (!captureCompleter.isCompleted) captureCompleter.complete(null);
    await manager.shutdown();
    manager.dispose();
    preventAutoLockEnabled.dispose();
  });

  Future<_RecordingClientSession> connectClient(String deviceId) async {
    if (!captureCompleter.isCompleted) {
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
    }
    await manager.onConnectRequest(deviceId, {});
    return sessions[deviceId]!;
  }

  Future<_RecordingClientSession> connectedClient(String deviceId) async {
    final session = await connectClient(deviceId);
    session.setConnectionState(
      RTCPeerConnectionState.RTCPeerConnectionStateConnected,
    );
    await pumpEventQueue();
    return session;
  }

  test(
    'clipboard opt-in is private to the current peer and independent of preview',
    () async {
      completeCapture();
      await manager.onConnectRequest('device-a', {kFieldClipboard: 1});
      final peer = sessions['device-a']!;
      final old = await connectClient('device-b');
      manager.onSessionChunkedChannelOpen('device-a', peer.generation);
      manager.onSessionChunkedChannelOpen('device-b', old.generation);
      expect(
        WireMessageCodec.tryDecode(peer.chunkedMessages.single)?.type,
        kClipCaps,
      );
      expect(old.chunkedMessages, isEmpty);
      final message = WireMessage(kClipPut, {
        'id': 1,
        'text': 'sample',
      }).encode();
      old.receiveChunked(message);
      manager.onSessionDataChannelMessage('device-a', message);
      expect(board.writes, isEmpty);
      peer.receiveChunked(message);
      await pumpEventQueue();
      expect(board.writes, ['sample']);
      expect(WireMessageCodec.tryDecode(peer.chunkedMessages.last)?.data, {
        'id': 1,
        'status': 'ok',
      });

      await manager.onConnectRequest('device-a', {kFieldClipboard: 1});
      final replacement = sessions['device-a']!;
      manager.onSessionChunkedChannelOpen('device-a', peer.generation);
      expect(replacement.chunkedMessages, isEmpty);
      manager.onSessionChunkedChannelOpen('device-a', replacement.generation);
      peer.receiveChunked(
        WireMessage(kClipPut, {'id': 2, 'text': 'stale'}).encode(),
      );
      replacement.receiveChunked(message);
      await pumpEventQueue();
      expect(board.writes, ['sample', 'sample']);
    },
  );

  group('ICE servers from the client', () {
    Map<String, dynamic> turn(String url) => {
      'urls': url,
      'username': 'phone-user',
      'credential': 'phone-pass',
    };

    Future<void> connectWith(Object? iceServers) async {
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
      await manager.onConnectRequest('device-a', {'iceServers': ?iceServers});
      await pumpEventQueue();
    }

    test('a connect without them keeps the host servers only', () async {
      await connectWith(null);
      expect(sessions['device-a']!.clientIceServers, isEmpty);
      expect(signalingService.offers.single.iceServers, [
        {'urls': 'stun:stun.l.google.com:19302'},
      ]);
    });

    test('valid TURN servers reach the session and the offer', () async {
      await connectWith([
        turn('turn:turn.cloudflare.com:3478?transport=udp'),
        turn('turns:turn.cloudflare.com:443?transport=tcp'),
      ]);
      final session = sessions['device-a']!;
      expect(session.clientIceServers, hasLength(2));
      final offered = signalingService.offers.single;
      expect(offered.to, 'device-a');
      expect(offered.iceServers, [
        {'urls': 'stun:stun.l.google.com:19302'},
        turn('turn:turn.cloudflare.com:3478?transport=udp'),
        turn('turns:turn.cloudflare.com:443?transport=tcp'),
      ]);
      expect(offered.iceServers, session.iceServers);
    });

    test('invalid entries are dropped before WebRTC sees them', () async {
      await connectWith([
        {'urls': 'http://evil.example'},
        {'urls': 'turn:no-auth:3478'},
        turn('turn:ok:3478'),
        'garbage',
      ]);
      expect(sessions['device-a']!.clientIceServers, [turn('turn:ok:3478')]);
    });

    test('a malformed field is ignored, not fatal', () async {
      await connectWith('turn:not-a-list');
      expect(sessions['device-a']!.clientIceServers, isEmpty);
      expect(signalingService.offers, hasLength(1));
    });
  });

  group('auto-lock prevention', () {
    test('is off by default even for a connected client', () async {
      final session = await connectClient('device-a');
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(preventAutoLockEnabled.value, isFalse);
      expect(manager.connectedClientCount, 1);
      expect(autoLockRequests, isEmpty);
    });

    test('setup and an offer alone never enable prevention', () async {
      preventAutoLockEnabled.value = true;
      final connect = manager.onConnectRequest('device-a', {});
      await pumpEventQueue();
      expect(autoLockRequests, isEmpty);
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
      await connect;
      sessions['device-a']!.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnecting,
      );
      await pumpEventQueue();
      expect(sessions['device-a']!.offerCount, 1);
      expect(manager.connectedClientCount, 0);
      expect(autoLockRequests, isEmpty);
    });

    test('enables on connection and stays on while video is paused', () async {
      preventAutoLockEnabled.value = true;
      final session = await connectClient('device-a');
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true]);

      // Terminal-only clients retain their WebRTC connection while video is
      // tucked; pausing capture must not release their auto-lock assertion.
      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"set_video_paused","data":{"paused":true}}',
      );
      await pumpEventQueue();
      expect(session.videoPauses, [true]);
      expect(manager.connectedClientCount, 1);
      expect(autoLockRequests, [true]);
      expect(wakeCount, 0);

      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [
        true,
      ], reason: 'duplicate callbacks are idempotent');
    });

    test('only the last connected client releases prevention', () async {
      preventAutoLockEnabled.value = true;
      final first = await connectClient('device-a');
      final second = await connectClient('device-b');
      first.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      second.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true]);

      manager.onDisconnectRequest('device-a');
      await pumpEventQueue();
      expect(manager.connectedClientCount, 1);
      expect(autoLockRequests, [true]);
      manager.onDisconnectRequest('device-b');
      await pumpEventQueue();
      expect(manager.connectedClientCount, 0);
      expect(autoLockRequests, [true, false]);
    });

    test('an unconnected remaining client cannot hold prevention', () async {
      preventAutoLockEnabled.value = true;
      final first = await connectClient('device-a');
      await connectClient('device-b');
      first.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      manager.onDisconnectRequest('device-a');
      await pumpEventQueue();
      expect(sessions['device-b']!.closeCount, 0);
      expect(autoLockRequests, [true, false]);
    });

    for (final state in [
      RTCPeerConnectionState.RTCPeerConnectionStateFailed,
      RTCPeerConnectionState.RTCPeerConnectionStateDisconnected,
      RTCPeerConnectionState.RTCPeerConnectionStateClosed,
    ]) {
      test('releases on $state', () async {
        preventAutoLockEnabled.value = true;
        final session = await connectClient('device-a');
        session.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        );
        await pumpEventQueue();
        expect(autoLockRequests, [true]);
        session.setConnectionState(state);
        await pumpEventQueue();
        expect(autoLockRequests, [true, false]);
        expect(manager.connectedClientCount, 0);
        expect(session.closeCount, 1);
      });
    }

    test('failed capture setup never enables prevention', () async {
      preventAutoLockEnabled.value = true;
      captureCompleter.complete(null);
      await manager.onConnectRequest('device-a', {});
      await pumpEventQueue();
      expect(sessions, isEmpty);
      expect(autoLockRequests, isEmpty);
    });

    test('setting changes reconcile an already connected client', () async {
      final session = await connectClient('device-a');
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, isEmpty);
      preventAutoLockEnabled.value = true;
      await pumpEventQueue();
      expect(autoLockRequests, [true]);
      preventAutoLockEnabled.value = false;
      await pumpEventQueue();
      expect(autoLockRequests, [true, false]);
      expect(manager.connectedClientCount, 1);
      preventAutoLockEnabled.value = true;
      await pumpEventQueue();
      expect(autoLockRequests, [true, false, true]);
    });

    test('setting changes without clients never enable prevention', () async {
      preventAutoLockEnabled.value = true;
      await pumpEventQueue();
      preventAutoLockEnabled.value = false;
      await pumpEventQueue();
      expect(autoLockRequests, isEmpty);
    });

    test('superseded callbacks cannot enable or release prevention', () async {
      preventAutoLockEnabled.value = true;
      final retired = await connectClient('device-a');
      retired.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      final current = await connectClient('device-a');
      await pumpEventQueue();
      expect(autoLockRequests, [true, false]);
      retired.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true, false]);

      current.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true, false, true]);
      retired.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateFailed,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true, false, true]);
      expect(current.closeCount, 0);
      expect(manager.connectedClientCount, 1);
    });

    test(
      'shutdown releases prevention and detaches preference changes',
      () async {
        preventAutoLockEnabled.value = true;
        final session = await connectClient('device-a');
        session.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        );
        await pumpEventQueue();
        await manager.shutdown();
        expect(autoLockRequests, [true, false]);
        preventAutoLockEnabled.value = false;
        preventAutoLockEnabled.value = true;
        session.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        );
        await manager.shutdown();
        await pumpEventQueue();
        expect(autoLockRequests, [true, false]);
      },
    );

    test('pending enable finishes before shutdown disables', () async {
      preventAutoLockEnabled.value = true;
      final session = await connectClient('device-a');
      final enable = Completer<bool>();
      setPreventAutoLock = (enabled) =>
          enabled ? enable.future : Future.value(true);
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      final shutdown = manager.shutdown();
      var shutdownComplete = false;
      shutdown.then((_) => shutdownComplete = true);
      try {
        await pumpEventQueue();
        expect(autoLockRequests, [
          true,
        ], reason: 'native calls must be serialized');
        expect(shutdownComplete, isFalse);
      } finally {
        enable.complete(true);
        await shutdown;
      }
      expect(autoLockRequests, [true, false]);
      expect(shutdownComplete, isTrue);
    });

    test(
      'queued setting changes end disabled after a pending enable',
      () async {
        preventAutoLockEnabled.value = true;
        final session = await connectClient('device-a');
        final enable = Completer<bool>();
        setPreventAutoLock = (enabled) =>
            enabled ? enable.future : Future.value(true);
        session.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        );
        await pumpEventQueue();
        preventAutoLockEnabled.value = false;
        preventAutoLockEnabled.value = true;
        preventAutoLockEnabled.value = false;
        try {
          await pumpEventQueue();
          expect(autoLockRequests, [true]);
        } finally {
          enable.complete(true);
          await pumpEventQueue();
        }
        expect(autoLockRequests.last, isFalse);
        // Implementations may skip obsolete queued requests, but the final
        // native operation must reflect the current setting.
        await manager.shutdown();
        expect(autoLockRequests.last, isFalse);
      },
    );

    test('a failed enable retries on the next session event', () async {
      preventAutoLockEnabled.value = true;
      final session = await connectClient('device-a');
      setPreventAutoLock = (_) async => false;
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true]);

      setPreventAutoLock = (_) async => true;
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true, true]);
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(autoLockRequests, [true, true]);
    });

    test(
      'last disconnect releases protection before slow peer teardown',
      () async {
        preventAutoLockEnabled.value = true;
        final session = await connectClient('device-a');
        session.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        );
        await pumpEventQueue();
        session.closeCompleter = Completer<void>();
        manager.onDisconnectRequest('device-a');
        try {
          await pumpEventQueue();
          expect(autoLockRequests, [true, false]);
          expect(session.closeCount, 1);
        } finally {
          session.closeCompleter!.complete();
          await pumpEventQueue();
        }
      },
    );

    test('synchronous native exceptions do not escape callbacks', () async {
      preventAutoLockEnabled.value = true;
      final session = await connectClient('device-a');
      setPreventAutoLock = (_) =>
          throw StateError('synchronous native failure');
      expect(
        () => session.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        ),
        returnsNormally,
      );
      await pumpEventQueue();
      expect(autoLockRequests.first, isTrue);
      preventAutoLockEnabled.value = false;
      await pumpEventQueue();
      await manager.shutdown();
      expect(autoLockRequests.last, isFalse);
      expect(session.closeCount, 1);
    });

    for (final throws in [false, true]) {
      test(
        'native ${throws ? 'exceptions' : 'false results'} do not break cleanup',
        () async {
          preventAutoLockEnabled.value = true;
          final session = await connectClient('device-a');
          setPreventAutoLock = (_) async {
            if (throws) throw StateError('native auto-lock failure');
            return false;
          };
          session.setConnectionState(
            RTCPeerConnectionState.RTCPeerConnectionStateConnected,
          );
          await pumpEventQueue();
          expect(autoLockRequests.first, isTrue);
          await manager.shutdown();
          expect(autoLockRequests.last, isFalse);
          expect(session.closeCount, 1);
          expect(screenCapture.shutdownCount, 1);
        },
      );
    }
  });

  test('overlapping connection requests share capture tracks', () async {
    final firstConnect = manager.onConnectRequest('device-a', {});
    final secondConnect = manager.onConnectRequest('device-b', {});

    // Negotiation shares the tracks without requesting any output.
    await pumpEventQueue();
    expect(screenCapture.ensureStartedCount, 2);
    expect(demands, [CaptureDemand.idle]);

    final stream = _FakeMediaStream();
    final track = _FakeMediaStreamTrack();
    captureCompleter.complete(
      SharedScreenCapture(mediaStream: stream, videoTrack: track),
    );
    await Future.wait([firstConnect, secondConnect]);

    expect(
      signalingService.connectAcks,
      unorderedEquals(['device-a', 'device-b']),
    );
    expect(sessions.keys, unorderedEquals(['device-a', 'device-b']));
    for (final session in sessions.values) {
      expect(session.initializeCount, 1);
      expect(session.videoTrack, same(track));
      expect(session.mediaStream, same(stream));
      expect(session.offerCount, 1);
      expect(session.closeCount, 0);
    }
    expect(screenCapture.stopCount, 0);
  });

  group('setup deadline', () {
    const timeout = Duration(milliseconds: 50);
    Future<void> pastDeadline() =>
        Future<void>.delayed(timeout + const Duration(milliseconds: 30));

    test('an unanswered offer retires the attempt and stops capture', () async {
      await useSetupTimeout(timeout);
      completeCapture();
      await manager.onConnectRequest('device-a', {});
      final session = sessions['device-a']!;
      expect(session.offerCount, 1);

      await pastDeadline();
      await pumpEventQueue();

      expect(session.closeCount, 1);
      expect(screenCapture.stopCount, 1);
      expect(demands, isNotEmpty);
      expect(demands, everyElement(CaptureDemand.idle));
      expect(manager.connectedClientCount, 0);
    });

    test('setup still waiting for capture is cancelled', () async {
      await useSetupTimeout(timeout);
      final connect = manager.onConnectRequest('device-a', {});

      await pastDeadline();
      await pumpEventQueue();
      expect(screenCapture.stopCount, 1);

      completeCapture();
      await connect;
      expect(sessions, isEmpty);
    });

    test('a connected session outlives the deadline', () async {
      await useSetupTimeout(timeout);
      final session = await connectClient('device-a');
      session.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );

      await pastDeadline();
      await pumpEventQueue();

      expect(session.closeCount, 0);
      expect(screenCapture.stopCount, 0);
      expect(manager.connectedClientCount, 1);
    });

    test('a replaced attempt cannot retire its replacement', () async {
      await useSetupTimeout(const Duration(milliseconds: 120));
      final first = await connectClient('device-a');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final replacement = await connectClient('device-a');
      replacement.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );

      await Future<void>.delayed(const Duration(milliseconds: 80));
      await pumpEventQueue();

      expect(first.closeCount, 1);
      expect(replacement.closeCount, 0);
      expect(manager.connectedClientCount, 1);
    });

    test('expiry keeps capture for another connected client', () async {
      await useSetupTimeout(timeout);
      final connected = await connectClient('device-a');
      connected.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      final pending = await connectClient('device-b');

      await pastDeadline();
      await pumpEventQueue();

      expect(pending.closeCount, 1);
      expect(connected.closeCount, 0);
      expect(screenCapture.stopCount, 0);
    });
  });

  test('capture stops only after the last active session ends', () async {
    final firstConnect = manager.onConnectRequest('device-a', {});
    final secondConnect = manager.onConnectRequest('device-b', {});
    captureCompleter.complete(
      SharedScreenCapture(
        mediaStream: _FakeMediaStream(),
        videoTrack: _FakeMediaStreamTrack(),
      ),
    );
    await Future.wait([firstConnect, secondConnect]);

    manager.onDisconnectRequest('device-a');
    await pumpEventQueue();
    expect(screenCapture.stopCount, 0);

    manager.onDisconnectRequest('device-b');
    await pumpEventQueue();
    expect(screenCapture.stopCount, 1);
  });

  for (final throws in [false, true]) {
    test(
      'last disconnect stops capture despite a ${throws ? 'failed' : 'blocked'} close',
      () async {
        final session = await connectClient('device-a');
        session.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        );
        final closed = session.closeCompleter = Completer<void>();
        manager.onDisconnectRequest('device-a');
        if (throws) closed.completeError(StateError('peer close failed'));
        try {
          await pumpEventQueue();
          expect(session.closeCount, 1);
          expect(screenCapture.stopCount, 1);
          expect(manager.connectedClientCount, 0);
        } finally {
          if (!closed.isCompleted) closed.complete();
        }
      },
    );
  }

  test('shutdown stops capture while a peer close is blocked', () async {
    final session = await connectClient('device-a');
    final closed = session.closeCompleter = Completer<void>();
    final shutdown = manager.shutdown();
    try {
      await pumpEventQueue();
      expect(session.closeCount, 1);
      expect(screenCapture.shutdownCount, 1);
    } finally {
      closed.complete();
      await shutdown;
    }
  });

  group('shared capture demand', () {
    const idle = CaptureDemand.idle;
    const audioOnly = CaptureDemand.audioOnly;
    const video = CaptureDemand.video;

    void setPaused(String deviceId, bool paused) =>
        manager.onSessionDataChannelMessage(
          deviceId,
          '{"type":"set_video_paused","data":{"paused":$paused}}',
        );

    test('failed negotiation cannot start or refresh capture', () async {
      final pending = await connectClient('device-a');
      pending.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnecting,
      );
      setPaused('device-a', false);
      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"refresh_video"}',
      );
      await pumpEventQueue();
      pending.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateFailed,
      );
      await pumpEventQueue();
      expect(demands, [idle]);
      expect(wakeCount, 0);
      expect(refreshCount, 0);
      expect(screenCapture.stopCount, 1);
    });

    test(
      'pause received before Connected allows only opted-in audio',
      () async {
        final pending = await connectClient('device-a');
        setPaused('device-a', true);
        await pumpEventQueue();
        expect(demands, [idle]);
        pending.setConnectionState(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        );
        await pumpEventQueue();
        expect(demands, [idle, audioOnly]);
        manager.onDisconnectRequest('device-a');
        await pumpEventQueue();
        expect(demands, [idle, audioOnly, idle]);
      },
    );

    test(
      'suspends only when every client is tucked and resumes in place',
      () async {
        final first = await connectedClient('device-a');
        final second = await connectedClient('device-b');
        expect(demands, [idle, video]);

        setPaused('device-a', true);
        await pumpEventQueue();
        expect(demands, [
          idle,
          video,
        ], reason: 'second client still needs video');
        setPaused('device-b', true);
        await pumpEventQueue();
        expect(demands, [idle, video, audioOnly]);
        expect(wakeCount, 0);
        expect(screenCapture.stopCount, 0);
        expect(first.closeCount, 0);
        expect(second.closeCount, 0);

        setPaused('device-a', false);
        await pumpEventQueue();
        expect(demands, [idle, video, audioOnly, video]);
        expect(wakeCount, 1);
        expect(first.videoTrack, same(second.videoTrack));
        expect(first.initializeCount, 1);
        expect(first.offerCount, 1);
        expect(second.videoPauses, [true]);
      },
    );

    test(
      'disconnecting the last viewer suspends remaining terminal clients',
      () async {
        await connectedClient('device-a');
        await connectedClient('device-b');
        setPaused('device-a', true);
        await pumpEventQueue();
        manager.onDisconnectRequest('device-b');
        await pumpEventQueue();
        expect(demands, [idle, video, audioOnly]);
        expect(screenCapture.stopCount, 0);
        expect(sessions['device-a']!.closeCount, 0);
      },
    );

    test('a pending peer keeps tracks but never keeps capture alive', () async {
      await connectedClient('device-a');
      setPaused('device-a', true);
      await pumpEventQueue();
      final pending = await connectClient('device-b');
      expect(demands, [idle, video, audioOnly]);
      manager.onDisconnectRequest('device-a');
      await pumpEventQueue();
      expect(demands, [idle, video, audioOnly, idle]);
      expect(screenCapture.stopCount, 0);
      pending.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(demands.last, video);
      expect(pending.offerCount, 1);
    });

    test('replacement stays idle until the new peer connects', () async {
      final first = await connectedClient('device-a');
      setPaused('device-a', true);
      await pumpEventQueue();
      final closed = Completer<void>();
      first.closeCompleter = closed;
      final connect = manager.onConnectRequest('device-a', {});
      await pumpEventQueue();
      expect(demands, [idle, video, audioOnly, idle]);
      expect(sessions['device-a'], same(first));
      closed.complete();
      await connect;
      expect(demands, [idle, video, audioOnly, idle]);
      first.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(demands.last, idle);
      sessions['device-a']!.setConnectionState(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );
      await pumpEventQueue();
      expect(demands.last, video);
    });

    test(
      'a cancelled reconnect does not interrupt another audio-only client',
      () async {
        await connectedClient('device-a');
        final second = await connectedClient('device-b');
        setPaused('device-a', true);
        setPaused('device-b', true);
        await pumpEventQueue();
        final closed = Completer<void>();
        second.closeCompleter = closed;
        final reconnect = manager.onConnectRequest('device-b', {});
        await pumpEventQueue();
        expect(demands, [idle, video, audioOnly]);
        manager.onDisconnectRequest('device-b');
        await pumpEventQueue();
        expect(demands, [idle, video, audioOnly]);
        expect(screenCapture.stopCount, 0);
        closed.complete();
        await reconnect;
        expect(demands, [idle, video, audioOnly]);
      },
    );

    test('native resume completes before display wake', () async {
      await connectedClient('device-a');
      setPaused('device-a', true);
      await pumpEventQueue();
      final resumed = Completer<bool>();
      setCaptureDemand = (_) => resumed.future;
      setPaused('device-a', false);
      await pumpEventQueue();
      expect(demands, [idle, video, audioOnly, video]);
      expect(wakeCount, 0);
      resumed.complete(true);
      await pumpEventQueue();
      expect(wakeCount, 1);
    });

    test(
      'rapid retuck serializes native calls and cancels stale wake',
      () async {
        await connectedClient('device-a');
        setPaused('device-a', true);
        await pumpEventQueue();
        final resumed = Completer<bool>();
        setCaptureDemand = (demand) =>
            demand == video ? resumed.future : Future.value(true);
        setPaused('device-a', false);
        await pumpEventQueue();
        setPaused('device-a', true);
        await pumpEventQueue();
        expect(demands, [idle, video, audioOnly, video]);
        resumed.complete(true);
        await pumpEventQueue();
        expect(demands, [idle, video, audioOnly, video, audioOnly]);
        expect(wakeCount, 0);
      },
    );

    test(
      'tucked clients cannot refresh even if another client is viewing',
      () async {
        await connectedClient('device-a');
        await connectedClient('device-b');
        setPaused('device-a', true);
        await pumpEventQueue();
        manager.onSessionDataChannelMessage(
          'device-a',
          '{"type":"refresh_video"}',
        );
        await pumpEventQueue();
        expect(wakeCount, 0);
        expect(refreshCount, 0);
        expect(demands, [idle, video]);
      },
    );

    test('tuck during a pending refresh cancels recovery', () async {
      await connectedClient('device-a');
      final woke = Completer<bool>();
      wakeDisplay = () => woke.future;
      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"refresh_video"}',
      );
      await pumpEventQueue();
      setPaused('device-a', true);
      await pumpEventQueue();
      woke.complete(true);
      await pumpEventQueue();
      expect(refreshCount, 0);
      expect(demands, [idle, video, audioOnly]);
    });

    for (final throws in [false, true]) {
      test(
        'failed pause retries on the next demand event (throws=$throws)',
        () async {
          await connectedClient('device-a');
          setCaptureDemand = (_) async {
            if (throws) throw StateError('native failure');
            return false;
          };
          setPaused('device-a', true);
          await pumpEventQueue();
          expect(demands, [idle, video, audioOnly]);
          setCaptureDemand = (_) async => true;
          setPaused('device-a', true);
          await pumpEventQueue();
          expect(demands, [idle, video, audioOnly, audioOnly]);
          expect(sessions['device-a']!.closeCount, 0);
        },
      );
    }

    test(
      'shutdown fences an in-flight resume and leaves capture paused',
      () async {
        await connectedClient('device-a');
        setPaused('device-a', true);
        await pumpEventQueue();
        final resumed = Completer<bool>();
        setCaptureDemand = (demand) =>
            demand == video ? resumed.future : Future.value(true);
        setPaused('device-a', false);
        await pumpEventQueue();
        final shutdown = manager.shutdown();
        await pumpEventQueue();
        expect(screenCapture.shutdownCount, 0);
        resumed.complete(true);
        await shutdown;
        expect(demands, [idle, video, audioOnly, video, idle]);
        expect(wakeCount, 0);
        expect(screenCapture.shutdownCount, 1);
      },
    );
  });

  test('every video resume wakes the display, but tucking does not', () async {
    captureCompleter.complete(
      SharedScreenCapture(
        mediaStream: _FakeMediaStream(),
        videoTrack: _FakeMediaStreamTrack(),
      ),
    );
    await connectedClient('device-a');
    await connectedClient('device-b');

    void setPaused(bool paused) => manager.onSessionDataChannelMessage(
      'device-a',
      '{"type":"set_video_paused","data":{"paused":$paused}}',
    );

    setPaused(true);
    await pumpEventQueue();
    expect(wakeCount, 0);
    expect(sessions['device-a']!.videoPauses, [true]);

    for (var i = 1; i <= 2; i++) {
      setPaused(false);
      await pumpEventQueue();
      expect(wakeCount, i);
      setPaused(true);
      await pumpEventQueue();
      expect(wakeCount, i);
    }
    expect(sessions['device-a']!.videoPauses, [true, false, true, false, true]);
    expect(sessions['device-b']!.videoPauses, isEmpty);
    expect(screenCapture.ensureStartedCount, 2);
    expect(screenCapture.stopCount, 0);
  });

  test(
    'a pending display wake does not delay a subsequent video pause',
    () async {
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
      await connectedClient('device-a');
      final wakeCompleter = Completer<bool>();
      wakeDisplay = () => wakeCompleter.future;

      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"set_video_paused","data":{"paused":false}}',
      );
      await pumpEventQueue();
      expect(wakeCount, 1);
      expect(sessions['device-a']!.videoPauses, [false]);

      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"set_video_paused","data":{"paused":true}}',
      );
      await pumpEventQueue();
      expect(sessions['device-a']!.videoPauses, [false, true]);
      wakeCompleter.complete(false);
      await pumpEventQueue();
      expect(sessions['device-a']!.videoPauses, [false, true]);
    },
  );

  test(
    'video refresh wakes and recovers capture without replacing sessions',
    () async {
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
      await connectedClient('device-a');
      await connectedClient('device-b');
      final session = sessions['device-a']!;
      final wakeCompleter = Completer<bool>();
      wakeDisplay = () => wakeCompleter.future;

      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"refresh_video"}',
      );
      await pumpEventQueue();
      expect(wakeCount, 1);
      expect(refreshCount, 0, reason: 'wake must be requested before recovery');
      wakeCompleter.complete(true);
      await pumpEventQueue();
      expect(refreshCount, 1);
      expect(sessions['device-a'], same(session));
      for (final client in sessions.values) {
        expect(client.closeCount, 0);
        expect(client.offerCount, 1);
        expect(client.videoPauses, isEmpty);
      }
      expect(screenCapture.ensureStartedCount, 2);
      expect(screenCapture.stopCount, 0);
    },
  );

  test(
    'refresh from a retired session cannot recover replacement capture',
    () async {
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
      await connectedClient('device-a');
      final wakeCompleter = Completer<bool>();
      wakeDisplay = () => wakeCompleter.future;
      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"refresh_video"}',
      );
      await pumpEventQueue();
      await connectedClient('device-a');
      wakeCompleter.complete(true);
      await pumpEventQueue();
      expect(wakeCount, 1);
      expect(refreshCount, 0);
    },
  );

  test('unknown clients and malformed video controls do not wake', () async {
    manager.onSessionDataChannelMessage('device-a', '{"type":"refresh_video"}');
    manager.onSessionDataChannelMessage(
      'device-a',
      '{"type":"set_video_paused","data":{"paused":false}}',
    );
    captureCompleter.complete(
      SharedScreenCapture(
        mediaStream: _FakeMediaStream(),
        videoTrack: _FakeMediaStreamTrack(),
      ),
    );
    await manager.onConnectRequest('device-a', {});
    manager.onSessionDataChannelMessage(
      'device-a',
      '{"type":"set_video_paused","data":{"paused":"false"}}',
    );
    await pumpEventQueue();
    expect(wakeCount, 0);
    expect(sessions['device-a']!.videoPauses, isEmpty);
    expect(refreshCount, 0);
  });

  group('chunked data-channel liveness', () {
    setUp(() async {
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
      await connectedClient('device-a');
      await connectedClient('device-b');
    });

    test('only diagnostic pongs advertise the terminal echo', () {
      final origin = sessions['device-a']!;
      origin.receiveChunked(
        WireMessageCodec.encode(kDataChannelPing, {
          kFieldProbeId: 'afk-rtt:1234',
          'rates': {},
        }),
      );
      final reply = WireMessageCodec.tryDecode(origin.chunkedMessages.single)!;
      expect(reply.type, kDataChannelPong);
      expect(reply.data, {kFieldProbeId: 'afk-rtt:1234', 'rates': {}});
      expect(sessions['device-b']!.chunkedMessages, isEmpty);
    });

    test('immediately echoes only to the originating peer without a PTY', () {
      final origin = sessions['device-a']!;
      for (final id in ['resume-42', ' opaque ', 'x' * 64, '😀' * 64]) {
        origin.receiveChunked(
          jsonEncode({
            'type': kDataChannelPing,
            'timestamp': 1780000000.125,
            'data': {kFieldProbeId: id, 'futureField': true},
          }),
        );
        // Assert before pumping: no asynchronous dispatch gates the reply.
        final reply = jsonDecode(origin.chunkedMessages.last) as Map;
        expect(reply['type'], kDataChannelPong);
        expect(reply['data'], {kFieldProbeId: id});
        expect(reply['timestamp'], isA<num>());
      }
      expect(origin.chunkedMessages, hasLength(4));
      expect(sessions['device-b']!.chunkedMessages, isEmpty);
      for (final session in sessions.values) {
        expect(session.inputMessages, isEmpty);
        expect(session.terminalFrames, isEmpty);
        expect(session.videoPauses, isEmpty);
        expect(session.closeCount, 0);
        expect(session.offerCount, 1);
      }
      expect(wakeCount, 0);
      expect(refreshCount, 0);
      expect(screenCapture.ensureStartedCount, 2);
      expect(screenCapture.stopCount, 0);
    });

    test(
      'ignores malformed probes, unsolicited pong and probes on input',
      () async {
        final origin = sessions['device-a']!;
        final malformed = [
          'not json',
          '[]',
          '{"type":"ping"}',
          '{"type":"ping","data":null}',
          '{"type":"ping","data":[]}',
          '{"type":"ping","data":{"probeId":null}}',
          '{"type":"ping","data":{"probeId":42}}',
          '{"type":"ping","data":{"probeId":""}}',
          WireMessageCodec.encode(kDataChannelPing, {kFieldProbeId: 'x' * 65}),
        ];
        for (final message in malformed) {
          origin.receiveChunked(message);
          manager.onSessionDataChannelMessage('device-a', message);
        }
        origin.receiveChunked(
          WireMessageCodec.encode(kDataChannelPong, {kFieldProbeId: 'reply'}),
        );
        manager.onSessionDataChannelMessage(
          'device-a',
          WireMessageCodec.encode(kDataChannelPing, {kFieldProbeId: 'input'}),
        );
        await pumpEventQueue();
        for (final session in sessions.values) {
          expect(session.chunkedMessages, isEmpty);
          expect(session.inputMessages, isEmpty);
          expect(session.terminalFrames, isEmpty);
          expect(session.videoPauses, isEmpty);
        }
        expect(wakeCount, 0);
        expect(refreshCount, 0);
      },
    );

    test('ignores unknown, disconnected and superseded sessions', () async {
      final request = WireMessageCodec.encode(kDataChannelPing, {
        kFieldProbeId: 'stale',
      });
      manager.onSessionChunkedChannelMessage('unknown', 0, request);
      final retired = sessions['device-a']!;
      await manager.onConnectRequest('device-a', {});
      retired.receiveChunked(request);
      final current = sessions['device-a']!;
      expect(retired.chunkedMessages, isEmpty);
      expect(current.chunkedMessages, isEmpty);
      current.receiveChunked(request);
      expect(current.chunkedMessages, hasLength(1));

      manager.onDisconnectRequest('device-a');
      current.receiveChunked(request);
      await pumpEventQueue();
      expect(current.chunkedMessages, hasLength(1));
      expect(sessions['device-b']!.chunkedMessages, isEmpty);
    });

    test('does not wait for pending video recovery', () async {
      final wakeCompleter = Completer<bool>();
      wakeDisplay = () => wakeCompleter.future;
      manager.onSessionDataChannelMessage(
        'device-a',
        '{"type":"refresh_video"}',
      );
      await pumpEventQueue();
      expect(wakeCount, 1);
      final origin = sessions['device-a']!;
      origin.receiveChunked(
        WireMessageCodec.encode(kDataChannelPing, {
          kFieldProbeId: 'foreground',
        }),
      );
      expect(origin.chunkedMessages, hasLength(1));
      expect(refreshCount, 0);
      wakeCompleter.complete(true);
      await pumpEventQueue();
    });

    test('ignores probes during and after shutdown', () async {
      final origin = sessions['device-a']!;
      final request = WireMessageCodec.encode(kDataChannelPing, {
        kFieldProbeId: 'shutdown',
      });
      final shutdown = manager.shutdown();
      origin.receiveChunked(request);
      await shutdown;
      origin.receiveChunked(request);
      expect(origin.chunkedMessages, isEmpty);
    });
  });

  test('failed setup releases its capture demand', () async {
    final connect = manager.onConnectRequest('device-a', {});
    captureCompleter.complete(null);

    await connect;

    expect(sessions, isEmpty);
    expect(screenCapture.stopCount, 1);
  });

  test(
    'pending reconnect keeps capture alive while old session closes',
    () async {
      final firstConnect = manager.onConnectRequest('device-a', {});
      captureCompleter.complete(
        SharedScreenCapture(
          mediaStream: _FakeMediaStream(),
          videoTrack: _FakeMediaStreamTrack(),
        ),
      );
      await firstConnect;

      final oldSession = sessions['device-a']!;
      oldSession.closeCompleter = Completer<void>();
      final reconnect = manager.onConnectRequest('device-a', {});
      await pumpEventQueue(times: 1);

      expect(oldSession.closeCount, 1);
      expect(screenCapture.stopCount, 0);

      oldSession.closeCompleter!.complete();
      await reconnect;

      expect(screenCapture.stopCount, 0);
      expect(screenCapture.ensureStartedCount, 2);
      expect(sessions['device-a'], isNot(same(oldSession)));
    },
  );

  test('shutdown releases every active lifecycle resource once', () async {
    await manager.initialize();

    final connect = manager.onConnectRequest('device-a', {});
    captureCompleter.complete(
      SharedScreenCapture(
        mediaStream: _FakeMediaStream(),
        videoTrack: _FakeMediaStreamTrack(),
      ),
    );
    await connect;

    await manager.shutdown();
    await manager.shutdown();

    expect(signalingService.connectCount, 1);
    expect(signalingService.disconnectCount, 1);
    expect(networkMonitor.startCount, 1);
    expect(networkMonitor.stopCount, 1);
    expect(networkMonitor.onNetworkBecameAvailable, isNull);
    expect(networkMonitor.onNetworkBecameUnavailable, isNull);
    expect(sessions['device-a']!.closeCount, 1);
    expect(screenCapture.shutdownCount, 1);
    expect(manager.connectedDeviceIds, isEmpty);

    manager.reconnect();
    expect(signalingService.connectCount, 1);
  });

  test(
    'push delivery is available without CLI and stops at shutdown',
    () async {
      await DeviceStorage.shared.storeApnsToken('device-a', 'apns-token-a');
      await DeviceStorage.shared.setLastConnectedClient('device-a');
      await DeviceStorage.shared.setLastConnectedAt(DateTime.now());

      manager.sendPushNotification('Terminal needs attention');
      expect(signalingService.serverMessages, [
        {
          'type': 'push_notification',
          'data': {
            'apnsToken': 'apns-token-a',
            'title': 'AFK',
            'body': 'Terminal needs attention',
          },
        },
      ]);

      captureCompleter.complete(null);
      final shutdown = manager.shutdown();
      manager.sendPushNotification('Must not send during shutdown');
      await shutdown;
      manager.sendPushNotification('Must not send after shutdown');
      expect(signalingService.serverMessages, hasLength(1));
    },
  );

  test('shutdown waits for capture startup and creates no session', () async {
    final connect = manager.onConnectRequest('device-a', {});
    final shutdown = manager.shutdown();
    var shutdownComplete = false;
    shutdown.then((_) => shutdownComplete = true);

    await pumpEventQueue(times: 1);
    expect(shutdownComplete, isFalse);

    captureCompleter.complete(
      SharedScreenCapture(
        mediaStream: _FakeMediaStream(),
        videoTrack: _FakeMediaStreamTrack(),
      ),
    );
    await Future.wait([connect, shutdown]);

    expect(sessions, isEmpty);
    expect(screenCapture.shutdownCount, 1);
    expect(shutdownComplete, isTrue);
  });
}

class _RecordingScreenCapture implements ScreenCapture {
  final Completer<SharedScreenCapture?> startup;
  int ensureStartedCount = 0;
  int stopCount = 0;
  int shutdownCount = 0;

  _RecordingScreenCapture(this.startup);

  @override
  Future<SharedScreenCapture?> ensureStarted() {
    ensureStartedCount++;
    return startup.future;
  }

  @override
  Future<void> stop() async {
    stopCount++;
  }

  @override
  Future<void> shutdown() async {
    shutdownCount++;
    await startup.future;
  }
}

class _RecordingSignalingService extends SignalingService {
  final List<String> connectAcks = [];
  final List<Map<String, dynamic>> serverMessages = [];
  int connectCount = 0;
  int disconnectCount = 0;

  @override
  Future<void> connect() async {
    connectCount++;
  }

  @override
  Future<void> disconnect() async {
    disconnectCount++;
  }

  @override
  Future<void> sendConnectAck(String toDeviceId) async {
    connectAcks.add(toDeviceId);
  }

  @override
  void sendServerMessage(String type, Map<String, dynamic> data) {
    serverMessages.add({'type': type, 'data': data});
  }

  final List<({String? to, List<Map<String, dynamic>>? iceServers})> offers =
      [];

  @override
  Future<void> sendWebRTCOffer(
    String sdp, {
    String? to,
    List<Map<String, dynamic>>? iceServers,
  }) async {
    offers.add((to: to, iceServers: iceServers));
  }
}

class _RecordingNetworkMonitor implements NetworkMonitor {
  @override
  void Function()? onNetworkBecameAvailable;

  @override
  void Function()? onNetworkBecameUnavailable;

  int startCount = 0;
  int stopCount = 0;

  @override
  void startMonitoring() {
    startCount++;
  }

  @override
  Future<void> stopMonitoring() async {
    stopCount++;
  }
}

class _Board extends Fake implements ClipBoardAdapter {
  final writes = <String>[];
  @override
  Future<void> write(ClipItem item) async => writes.add(item.text!);
}

class _RecordingClientSession extends ClientSession {
  int initializeCount = 0;
  int offerCount = 0;
  int closeCount = 0;
  final List<bool> videoPauses = [];
  final List<String> chunkedMessages = [];
  final List<String> inputMessages = [];
  final List<Uint8List> terminalFrames = [];
  MediaStreamTrack? videoTrack;
  MediaStream? mediaStream;
  Completer<void>? closeCompleter;
  bool _connected = false;

  @override
  bool get isConnected => _connected;

  void setConnectionState(RTCPeerConnectionState state) {
    _connected =
        state == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
    delegate.onSessionStateChanged(deviceId, generation, state);
  }

  _RecordingClientSession({
    required super.deviceId,
    required super.generation,
    required super.delegate,
    super.clientIceServers,
    super.tunnelEnabled,
  });

  @override
  Future<bool> initialize(
    MediaStreamTrack videoTrack,
    MediaStream stream, {
    MediaStreamTrack? audioTrack,
  }) async {
    initializeCount++;
    this.videoTrack = videoTrack;
    mediaStream = stream;
    return true;
  }

  void receiveChunked(String message) =>
      delegate.onSessionChunkedChannelMessage(deviceId, generation, message);

  @override
  void sendChunkedMessage(String message) => chunkedMessages.add(message);

  @override
  void sendDataChannelMessage(String message) => inputMessages.add(message);

  @override
  void sendTerminalBytes(Uint8List frame) => terminalFrames.add(frame);

  @override
  Future<void> setVideoPaused(bool paused) async {
    videoPauses.add(paused);
  }

  @override
  Future<void> createOffer({bool iceRestart = false}) async {
    offerCount++;
    delegate.onSessionOffer(deviceId, RTCSessionDescription('v=0', 'offer'));
  }

  @override
  Future<void> close() async {
    closeCount++;
    _connected = false;
    await closeCompleter?.future;
  }
}

class _FakeMediaStream extends Fake implements MediaStream {}

class _FakeMediaStreamTrack extends Fake implements MediaStreamTrack {}
