/// Verifies shared screen-capture mechanics and serialized lifecycle cleanup.
library;

import 'dart:async';
import 'dart:collection';

import 'package:afk_host/services/device_storage.dart';
import 'package:afk_host/services/screen_capture_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_private_key_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeDesktopCapturer capturer;
  late _FakeMediaDevices mediaDevices;
  late int wakeCount;
  late List<String?> streamingDisplayIds;
  late List<String> selectedAudioInputs;

  ScreenCaptureService createService({
    bool audioEnabled = false,
    ScreenCapturePlatform platform = ScreenCapturePlatform.other,
    ValueListenable<bool>? audioPreference,
    Future<bool> Function(bool)? setSystemAudioCaptureEnabled,
  }) {
    return ScreenCaptureService(
      capturer: capturer,
      mediaDevices: mediaDevices,
      wakeDisplay: () async => wakeCount++,
      setStreamingDisplayId: (displayId) async {
        streamingDisplayIds.add(displayId);
      },
      selectAudioInput: (deviceId) async {
        selectedAudioInputs.add(deviceId);
      },
      audioStreamingEnabled: audioPreference == null
          ? () => audioEnabled
          : null,
      audioStreamingPreference: audioPreference,
      setSystemAudioCaptureEnabled:
          setSystemAudioCaptureEnabled ?? (_) async => true,
      platform: platform,
      captureDelay: Duration.zero,
    );
  }

  setUp(() {
    capturer = _FakeDesktopCapturer([
      _FakeDesktopCapturerSource(id: 'display-1', name: 'Primary display'),
    ]);
    mediaDevices = _FakeMediaDevices();
    wakeCount = 0;
    streamingDisplayIds = [];
    selectedAudioInputs = [];
  });

  test(
    'macOS prepares tracks without waking or capturing thumbnails',
    () async {
      final stream = _RecordingMediaStream(
        videoTracks: [_RecordingMediaStreamTrack()],
        audioTracks: [_RecordingMediaStreamTrack()],
      );
      mediaDevices.displayResponses.add(() async => stream);
      final service = createService(
        platform: ScreenCapturePlatform.macOS,
        audioEnabled: true,
      );
      final tracks = await service.ensureStarted();

      expect(tracks?.mediaStream, same(stream));
      expect(wakeCount, 0);
      expect(capturer.getSourcesCount, 0);
      expect(
        mediaDevices.displayConstraints.single['video'],
        isNot(contains('deviceId')),
      );
      await service.shutdown();
    },
  );

  test('concurrent callers share exactly one capture startup', () async {
    final displayStreamCompleter = Completer<MediaStream>();
    mediaDevices.displayResponses.add(() => displayStreamCompleter.future);
    final service = createService();

    final firstStartup = service.ensureStarted();
    final secondStartup = service.ensureStarted();

    expect(secondStartup, same(firstStartup));
    await pumpEventQueue();
    expect(wakeCount, 1);
    expect(capturer.getSourcesCount, 1);
    expect(mediaDevices.getDisplayMediaCount, 1);

    final videoTrack = _RecordingMediaStreamTrack();
    final displayStream = _RecordingMediaStream(videoTracks: [videoTrack]);
    displayStreamCompleter.complete(displayStream);
    final captures = await Future.wait([firstStartup, secondStartup]);

    expect(captures[0], isNotNull);
    expect(captures[1], same(captures[0]));
    expect(videoTrack.enabled, isTrue);
    expect(streamingDisplayIds, ['display-1']);
    expect(mediaDevices.displayConstraints.single['audio'], isFalse);
    expect(
      mediaDevices.displayConstraints.single['video']['deviceId']['exact'],
      'display-1',
    );
    expect(mediaDevices.enumerateDevicesCount, 0);

    await service.shutdown();
  });

  test(
    'concurrent stop calls dispose display tracks and stream once',
    () async {
      final videoTrack = _RecordingMediaStreamTrack();
      final audioTrack = _RecordingMediaStreamTrack();
      final displayStream = _RecordingMediaStream(
        videoTracks: [videoTrack],
        audioTracks: [audioTrack],
      );
      mediaDevices.displayResponses.add(() async => displayStream);
      final service = createService(audioEnabled: true);
      final capture = await service.ensureStarted();

      expect(capture?.audioTrack, same(audioTrack));
      final firstStop = service.stop();
      final secondStop = service.stop();
      expect(secondStop, same(firstStop));
      await Future.wait([firstStop, secondStop]);

      expect(videoTrack.stopCount, 1);
      expect(audioTrack.stopCount, 1);
      expect(displayStream.disposeCount, 1);

      await service.shutdown();
      expect(videoTrack.stopCount, 1);
      expect(audioTrack.stopCount, 1);
      expect(displayStream.disposeCount, 1);
    },
  );

  group('live system audio preference', () {
    late ValueNotifier<bool> preference;
    late List<bool> nativeAudioRequests;
    late _RecordingMediaStreamTrack audioTrack;
    late _RecordingMediaStreamTrack videoTrack;
    late _RecordingMediaStream displayStream;
    late Future<bool> Function(bool) nativeAudio;

    setUp(() {
      preference = ValueNotifier(false);
      nativeAudioRequests = [];
      audioTrack = _RecordingMediaStreamTrack();
      videoTrack = _RecordingMediaStreamTrack();
      displayStream = _RecordingMediaStream(
        videoTracks: [videoTrack],
        audioTracks: [audioTrack],
      );
      nativeAudio = (_) async => true;
    });

    tearDown(() => preference.dispose());

    ScreenCaptureService liveService() => createService(
      platform: ScreenCapturePlatform.macOS,
      audioPreference: preference,
      setSystemAudioCaptureEnabled: (enabled) {
        nativeAudioRequests.add(enabled);
        return nativeAudio(enabled);
      },
    );

    test(
      'negotiates a dormant track and toggles it without restarting capture',
      () async {
        mediaDevices.displayResponses.add(() async => displayStream);
        final service = liveService();
        final capture = await service.ensureStarted();
        expect(capture?.audioTrack, same(audioTrack));
        expect(audioTrack.enabled, isFalse);
        expect(nativeAudioRequests, everyElement(isFalse));
        nativeAudioRequests.clear();

        preference.value = true;
        expect(audioTrack.enabled, isTrue);
        await pumpEventQueue();
        expect(nativeAudioRequests, [true]);
        preference.value = false;
        expect(audioTrack.enabled, isFalse);
        await pumpEventQueue();
        expect(nativeAudioRequests, [true, false]);
        expect(await service.ensureStarted(), same(capture));
        expect(mediaDevices.getDisplayMediaCount, 1);
        expect(videoTrack.enabled, isTrue);
        expect(audioTrack.stopCount, 0);
        expect(displayStream.disposeCount, 0);
        await service.shutdown();
      },
    );

    test(
      'the persisted Settings toggle updates an already-running capture',
      () async {
        SharedPreferences.setMockInitialValues({
          'flutter.audio_streaming': true,
        });
        final storage = DeviceStorage.forTesting();
        await storage.initialize(privateKeyStore: FakePrivateKeyStore());
        mediaDevices.displayResponses.add(() async => displayStream);
        final service = createService(
          platform: ScreenCapturePlatform.macOS,
          audioPreference: storage.audioStreamingEnabled,
          setSystemAudioCaptureEnabled: (enabled) async {
            nativeAudioRequests.add(enabled);
            return true;
          },
        );
        await service.ensureStarted();
        expect(audioTrack.enabled, isTrue);
        nativeAudioRequests.clear();
        await storage.setAudioStreamingEnabled(false);
        expect(audioTrack.enabled, isFalse);
        await pumpEventQueue();
        expect(nativeAudioRequests, [false]);
        expect(mediaDevices.getDisplayMediaCount, 1);
        await service.shutdown();
      },
    );

    test('disables audio that was enabled when the session started', () async {
      preference.value = true;
      mediaDevices.displayResponses.add(() async => displayStream);
      final service = liveService();
      await service.ensureStarted();
      expect(audioTrack.enabled, isTrue);
      expect(mediaDevices.displayConstraints.single['audio'], isTrue);
      nativeAudioRequests.clear();
      preference.value = false;
      expect(audioTrack.enabled, isFalse);
      await pumpEventQueue();
      expect(nativeAudioRequests, [false]);
      expect(videoTrack.enabled, isTrue);
      await service.shutdown();
    });

    test(
      'preference changed during capture startup wins over old constraints',
      () async {
        preference.value = true;
        final response = Completer<MediaStream>();
        mediaDevices.displayResponses.add(() => response.future);
        final service = liveService();
        final starting = service.ensureStarted();
        await pumpEventQueue();
        expect(mediaDevices.displayConstraints.single['audio'], isTrue);
        preference.value = false;
        await pumpEventQueue();
        response.complete(displayStream);
        final capture = await starting;
        expect(capture?.audioTrack, same(audioTrack));
        expect(audioTrack.enabled, isFalse);
        expect(nativeAudioRequests.last, isFalse);
        await service.shutdown();
      },
    );

    test(
      'disabling immediately mutes while a native enable is in flight',
      () async {
        mediaDevices.displayResponses.add(() async => displayStream);
        final service = liveService();
        await service.ensureStarted();
        nativeAudioRequests.clear();
        final enabling = Completer<bool>();
        nativeAudio = (enabled) =>
            enabled ? enabling.future : Future.value(true);
        preference.value = true;
        await pumpEventQueue();
        expect(nativeAudioRequests, [true]);
        preference.value = false;
        expect(audioTrack.enabled, isFalse);
        await pumpEventQueue();
        expect(nativeAudioRequests, [true]);
        enabling.complete(true);
        await pumpEventQueue();
        expect(nativeAudioRequests, [true, false]);
        expect(audioTrack.enabled, isFalse);
        await service.shutdown();
      },
    );

    for (final throwsError in [false, true]) {
      test(
        'a native failure still mutes the shared audio track (throws=$throwsError)',
        () async {
          preference.value = true;
          mediaDevices.displayResponses.add(() async => displayStream);
          final service = liveService();
          await service.ensureStarted();
          nativeAudio = (_) async {
            if (throwsError) throw StateError('native failure');
            return false;
          };
          preference.value = false;
          expect(audioTrack.enabled, isFalse);
          await pumpEventQueue();
          expect(await service.ensureStarted(), isNotNull);
          nativeAudio = (_) async => true;
          await service.shutdown();
        },
      );
    }

    test(
      'shutdown waits for its final disable when ordinary stop is pending',
      () async {
        preference.value = true;
        mediaDevices.displayResponses.add(() async => displayStream);
        final service = liveService();
        await service.ensureStarted();
        nativeAudioRequests.clear();
        final firstUpdate = Completer<bool>();
        final shutdownDisable = Completer<bool>();
        nativeAudio = (_) => nativeAudioRequests.length == 1
            ? firstUpdate.future
            : shutdownDisable.future;
        preference.value = false;
        await pumpEventQueue();
        var stopped = false;
        final stop = service.stop().then((_) => stopped = true);
        await pumpEventQueue();
        var shutDown = false;
        final shutdown = service.shutdown().then((_) => shutDown = true);
        firstUpdate.complete(true);
        await pumpEventQueue();
        expect(stopped, isTrue);
        expect(nativeAudioRequests, [false, false]);
        expect(shutDown, isFalse);
        shutdownDisable.complete(true);
        await Future.wait([stop, shutdown]);
        expect(shutDown, isTrue);
        expect(audioTrack.stopCount, 1);
      },
    );

    test(
      'shutdown leaves audio disabled and detaches the preference listener',
      () async {
        preference.value = true;
        mediaDevices.displayResponses.add(() async => displayStream);
        final service = liveService();
        await service.ensureStarted();
        await service.shutdown();
        expect(audioTrack.enabled, isFalse);
        expect(audioTrack.stopCount, 1);
        expect(nativeAudioRequests.last, isFalse);
        nativeAudioRequests.clear();
        preference.value = false;
        preference.value = true;
        await pumpEventQueue();
        expect(nativeAudioRequests, isEmpty);
        expect(await service.ensureStarted(), isNull);
      },
    );
  });

  test('shutdown is idempotent and rejects future startup', () async {
    final videoTrack = _RecordingMediaStreamTrack();
    final displayStream = _RecordingMediaStream(videoTracks: [videoTrack]);
    mediaDevices.displayResponses.add(() async => displayStream);
    final service = createService();
    await service.ensureStarted();

    final firstShutdown = service.shutdown();
    final secondShutdown = service.shutdown();
    expect(secondShutdown, same(firstShutdown));
    await Future.wait([firstShutdown, secondShutdown]);

    expect(videoTrack.stopCount, 1);
    expect(displayStream.disposeCount, 1);
    expect(await service.ensureStarted(), isNull);
    expect(mediaDevices.getDisplayMediaCount, 1);
  });

  test('failed startup disposes its stream and allows retry', () async {
    final invalidStream = _RecordingMediaStream();
    final validTrack = _RecordingMediaStreamTrack();
    final validStream = _RecordingMediaStream(videoTracks: [validTrack]);
    mediaDevices.displayResponses
      ..add(() async => invalidStream)
      ..add(() async => validStream);
    final service = createService();

    expect(await service.ensureStarted(), isNull);
    expect(invalidStream.disposeCount, 1);

    final capture = await service.ensureStarted();
    expect(capture, isNotNull);
    expect(capture?.videoTrack, same(validTrack));
    expect(mediaDevices.getDisplayMediaCount, 2);

    await service.shutdown();
  });

  test('shutdown disposes capture that finishes during startup', () async {
    final displayStreamCompleter = Completer<MediaStream>();
    mediaDevices.displayResponses.add(() => displayStreamCompleter.future);
    final service = createService();

    final startup = service.ensureStarted();
    await pumpEventQueue(times: 1);
    final shutdown = service.shutdown();
    final videoTrack = _RecordingMediaStreamTrack();
    final displayStream = _RecordingMediaStream(videoTracks: [videoTrack]);
    displayStreamCompleter.complete(displayStream);

    expect(await startup, isNull);
    await shutdown;
    expect(videoTrack.stopCount, 1);
    expect(displayStream.disposeCount, 1);
    expect(await service.ensureStarted(), isNull);
  });

  test(
    'stop invalidates an in-flight startup and remains restartable',
    () async {
      final firstStreamCompleter = Completer<MediaStream>();
      final firstTrack = _RecordingMediaStreamTrack();
      final firstStream = _RecordingMediaStream(videoTracks: [firstTrack]);
      final secondTrack = _RecordingMediaStreamTrack();
      final secondStream = _RecordingMediaStream(videoTracks: [secondTrack]);
      mediaDevices.displayResponses
        ..add(() => firstStreamCompleter.future)
        ..add(() async => secondStream);
      final service = createService();

      final startup = service.ensureStarted();
      await pumpEventQueue();
      final firstStop = service.stop();
      final secondStop = service.stop();
      expect(secondStop, same(firstStop));
      firstStreamCompleter.complete(firstStream);

      expect(await startup, isNull);
      await Future.wait([firstStop, secondStop]);
      expect(firstTrack.stopCount, 1);
      expect(firstStream.disposeCount, 1);

      final restarted = await service.ensureStarted();
      expect(restarted?.videoTrack, same(secondTrack));
      expect(mediaDevices.getDisplayMediaCount, 2);

      await service.shutdown();
    },
  );

  test('normal stop permits a fresh capture startup', () async {
    final firstTrack = _RecordingMediaStreamTrack();
    final firstStream = _RecordingMediaStream(videoTracks: [firstTrack]);
    final secondTrack = _RecordingMediaStreamTrack();
    final secondStream = _RecordingMediaStream(videoTracks: [secondTrack]);
    mediaDevices.displayResponses
      ..add(() async => firstStream)
      ..add(() async => secondStream);
    final service = createService();

    final firstCapture = await service.ensureStarted();
    await service.stop();
    final secondCapture = await service.ensureStarted();

    expect(firstCapture, isNot(same(secondCapture)));
    expect(firstTrack.stopCount, 1);
    expect(firstStream.disposeCount, 1);
    expect(secondTrack.stopCount, 0);
    expect(mediaDevices.getDisplayMediaCount, 2);

    await service.shutdown();
    expect(secondTrack.stopCount, 1);
    expect(secondStream.disposeCount, 1);
  });

  test('Linux monitor audio is selected and disposed with video', () async {
    final videoTrack = _RecordingMediaStreamTrack();
    final displayStream = _RecordingMediaStream(videoTracks: [videoTrack]);
    final audioTrack = _RecordingMediaStreamTrack();
    final audioStream = _RecordingMediaStream(audioTracks: [audioTrack]);
    mediaDevices
      ..displayResponses.add(() async => displayStream)
      ..devices = [
        MediaDeviceInfo(
          kind: 'audioinput',
          label: 'Monitor of Built-in Audio',
          deviceId: 'built-in.monitor',
        ),
        MediaDeviceInfo(
          kind: 'audioinput',
          label: 'Monitor of virtual_speaker',
          deviceId: 'virtual_speaker.monitor',
        ),
      ]
      ..userMediaResponse = () async => audioStream;
    final service = createService(
      audioEnabled: true,
      platform: ScreenCapturePlatform.linux,
    );

    final capture = await service.ensureStarted();

    expect(capture?.audioTrack, same(audioTrack));
    expect(capture?.systemAudioStream, same(audioStream));
    expect(selectedAudioInputs, ['virtual_speaker.monitor']);
    expect(
      mediaDevices.userMediaConstraints.single['audio']['optional'].single,
      {'sourceId': 'virtual_speaker.monitor'},
    );

    await service.stop();
    expect(videoTrack.stopCount, 1);
    expect(audioTrack.stopCount, 1);
    expect(displayStream.disposeCount, 1);
    expect(audioStream.disposeCount, 1);
    await service.shutdown();
  });

  test('missing Linux monitor preserves video-only capture', () async {
    final videoTrack = _RecordingMediaStreamTrack();
    final displayStream = _RecordingMediaStream(videoTracks: [videoTrack]);
    mediaDevices
      ..displayResponses.add(() async => displayStream)
      ..devices = [
        MediaDeviceInfo(
          kind: 'audioinput',
          label: 'Microphone',
          deviceId: 'microphone-1',
        ),
      ];
    final service = createService(
      audioEnabled: true,
      platform: ScreenCapturePlatform.linux,
    );

    final capture = await service.ensureStarted();

    expect(capture, isNotNull);
    expect(capture?.audioTrack, isNull);
    expect(capture?.systemAudioStream, isNull);
    expect(mediaDevices.enumerateDevicesCount, 1);
    expect(mediaDevices.getUserMediaCount, 0);

    await service.shutdown();
  });
}

class _FakeDesktopCapturer extends Fake implements DesktopCapturer {
  final List<DesktopCapturerSource> sources;
  int getSourcesCount = 0;

  _FakeDesktopCapturer(this.sources);

  @override
  Future<List<DesktopCapturerSource>> getSources({
    required List<SourceType> types,
    ThumbnailSize? thumbnailSize,
  }) async {
    getSourcesCount++;
    return sources;
  }
}

class _FakeDesktopCapturerSource extends Fake implements DesktopCapturerSource {
  @override
  final String id;

  @override
  final String name;

  _FakeDesktopCapturerSource({required this.id, required this.name});
}

class _FakeMediaDevices implements ScreenCaptureMediaDevices {
  final Queue<Future<MediaStream> Function()> displayResponses = Queue();
  final List<Map<String, dynamic>> displayConstraints = [];
  final List<Map<String, dynamic>> userMediaConstraints = [];
  List<MediaDeviceInfo> devices = [];
  Future<MediaStream> Function()? userMediaResponse;
  int getDisplayMediaCount = 0;
  int enumerateDevicesCount = 0;
  int getUserMediaCount = 0;

  @override
  Future<MediaStream> getDisplayMedia(Map<String, dynamic> constraints) {
    getDisplayMediaCount++;
    displayConstraints.add(constraints);
    return displayResponses.removeFirst()();
  }

  @override
  Future<List<MediaDeviceInfo>> enumerateDevices() async {
    enumerateDevicesCount++;
    return devices;
  }

  @override
  Future<MediaStream> getUserMedia(Map<String, dynamic> constraints) {
    getUserMediaCount++;
    userMediaConstraints.add(constraints);
    return userMediaResponse!.call();
  }
}

class _RecordingMediaStream extends Fake implements MediaStream {
  final List<MediaStreamTrack> videoTracks;
  final List<MediaStreamTrack> audioTracks;
  int disposeCount = 0;

  _RecordingMediaStream({
    this.videoTracks = const [],
    this.audioTracks = const [],
  });

  @override
  List<MediaStreamTrack> getTracks() => [...videoTracks, ...audioTracks];

  @override
  List<MediaStreamTrack> getVideoTracks() => videoTracks;

  @override
  List<MediaStreamTrack> getAudioTracks() => audioTracks;

  @override
  Future<void> dispose() async {
    disposeCount++;
  }
}

class _RecordingMediaStreamTrack extends Fake implements MediaStreamTrack {
  bool _enabled = false;
  int stopCount = 0;

  @override
  bool get enabled => _enabled;

  @override
  set enabled(bool value) => _enabled = value;

  @override
  Future<void> stop() async {
    stopCount++;
  }
}
