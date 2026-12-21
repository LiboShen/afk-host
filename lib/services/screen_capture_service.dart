/// Owns the shared desktop screen-capture lifecycle and platform mechanics.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'device_storage.dart';
import 'display_wake_service.dart';
import 'log_service.dart';
import 'window_manager_service.dart';

/// Media tracks and streams retained for the lifetime of a shared capture.
class SharedScreenCapture {
  final MediaStream mediaStream;
  final MediaStreamTrack videoTrack;
  final MediaStreamTrack? audioTrack;
  final MediaStream? systemAudioStream;

  const SharedScreenCapture({
    required this.mediaStream,
    required this.videoTrack,
    this.audioTrack,
    this.systemAudioStream,
  });
}

/// Shared capture lifecycle used by the remote-session coordinator.
abstract interface class ScreenCapture {
  Future<SharedScreenCapture?> ensureStarted();
  Future<void> stop();
  Future<void> shutdown();
}

/// Operating-system behavior relevant to desktop capture.
enum ScreenCapturePlatform { macOS, linux, other }

/// Narrow wrapper around flutter_webrtc's media-device factory.
abstract interface class ScreenCaptureMediaDevices {
  Future<MediaStream> getDisplayMedia(Map<String, dynamic> constraints);
  Future<List<MediaDeviceInfo>> enumerateDevices();
  Future<MediaStream> getUserMedia(Map<String, dynamic> constraints);
}

class _FlutterWebRtcMediaDevices implements ScreenCaptureMediaDevices {
  const _FlutterWebRtcMediaDevices();

  @override
  Future<MediaStream> getDisplayMedia(Map<String, dynamic> constraints) {
    return navigator.mediaDevices.getDisplayMedia(constraints);
  }

  @override
  Future<List<MediaDeviceInfo>> enumerateDevices() {
    return navigator.mediaDevices.enumerateDevices();
  }

  @override
  Future<MediaStream> getUserMedia(Map<String, dynamic> constraints) {
    return navigator.mediaDevices.getUserMedia(constraints);
  }
}

/// Creates and owns the single screen capture shared by all client sessions.
class ScreenCaptureService implements ScreenCapture {
  final DesktopCapturer _desktopCapturer;
  final ScreenCaptureMediaDevices _mediaDevices;
  final Future<void> Function() _wakeDisplay;
  final Future<void> Function(String?) _setStreamingDisplayId;
  final Future<void> Function(String) _selectAudioInput;
  final bool Function() _audioStreamingEnabled;
  final ValueListenable<bool>? _audioStreamingPreference;
  final Future<bool> Function(bool) _setSystemAudioCaptureEnabled;
  Future<void> _audioUpdate = Future<void>.value();
  final ScreenCapturePlatform _platform;
  final Duration _captureDelay;

  SharedScreenCapture? _capture;
  Future<SharedScreenCapture?>? _startup;
  Future<void>? _stopFuture;
  Future<void>? _shutdownFuture;
  bool _isShuttingDown = false;
  int _lifecycleGeneration = 0;

  ScreenCaptureService({
    DesktopCapturer? capturer,
    ScreenCaptureMediaDevices? mediaDevices,
    Future<void> Function()? wakeDisplay,
    Future<void> Function(String?)? setStreamingDisplayId,
    Future<void> Function(String)? selectAudioInput,
    bool Function()? audioStreamingEnabled,
    ValueListenable<bool>? audioStreamingPreference,
    Future<bool> Function(bool)? setSystemAudioCaptureEnabled,
    ScreenCapturePlatform? platform,
    Duration captureDelay = const Duration(milliseconds: 500),
  }) : _desktopCapturer = capturer ?? desktopCapturer,
       _mediaDevices = mediaDevices ?? const _FlutterWebRtcMediaDevices(),
       _wakeDisplay = wakeDisplay ?? _wakeDisplayForCapture,
       _setStreamingDisplayId =
           setStreamingDisplayId ??
           WindowManagerService.shared.setStreamingDisplayId,
       _selectAudioInput = selectAudioInput ?? Helper.selectAudioInput,
       _audioStreamingEnabled =
           audioStreamingEnabled ??
           (() =>
               (audioStreamingPreference ??
                       DeviceStorage.shared.audioStreamingEnabled)
                   .value),
       _audioStreamingPreference =
           audioStreamingPreference ??
           (audioStreamingEnabled == null
               ? DeviceStorage.shared.audioStreamingEnabled
               : null),
       _setSystemAudioCaptureEnabled =
           setSystemAudioCaptureEnabled ??
           DisplayWakeService.shared.setSystemAudioCaptureEnabled,
       _platform = platform ?? _currentPlatform,
       _captureDelay = captureDelay {
    _audioStreamingPreference?.addListener(_onAudioStreamingChanged);
  }

  void _onAudioStreamingChanged() {
    unawaited(_syncAudioStreaming());
  }

  Future<void> _syncAudioStreaming() {
    // Mute all senders through their shared track immediately, even while a
    // native reconfiguration is pending. Never replace a negotiated track.
    _capture?.audioTrack?.enabled =
        !_isShuttingDown && _audioStreamingEnabled();
    _audioUpdate = _audioUpdate.then((_) async {
      final enabled = !_isShuttingDown && _audioStreamingEnabled();
      _capture?.audioTrack?.enabled = enabled;
      if (_platform != ScreenCapturePlatform.macOS) return;
      try {
        if (!await _setSystemAudioCaptureEnabled(enabled)) {
          hlog('Native audio capture update rejected', source: 'ScreenCapture');
        }
      } catch (error) {
        hlog(
          'Native audio capture update failed: $error',
          source: 'ScreenCapture',
        );
      }
    });
    return _audioUpdate;
  }

  static Future<void> _wakeDisplayForCapture() async {
    await DisplayWakeService.shared.wakeDisplay();
  }

  static ScreenCapturePlatform get _currentPlatform {
    if (Platform.isMacOS) return ScreenCapturePlatform.macOS;
    if (Platform.isLinux) return ScreenCapturePlatform.linux;
    return ScreenCapturePlatform.other;
  }

  @override
  Future<SharedScreenCapture?> ensureStarted() {
    if (_isShuttingDown) return Future.value(null);

    final stopInProgress = _stopFuture;
    if (stopInProgress != null) {
      return _startAfterStop(stopInProgress);
    }

    final capture = _capture;
    if (capture != null) return Future.value(capture);

    final startupInProgress = _startup;
    if (startupInProgress != null) return startupInProgress;

    final generation = _lifecycleGeneration;
    late final Future<SharedScreenCapture?> startup;
    startup = _startAndStoreCapture(generation).whenComplete(() {
      if (identical(_startup, startup)) _startup = null;
    });
    _startup = startup;
    return startup;
  }

  Future<SharedScreenCapture?> _startAfterStop(Future<void> stop) async {
    await stop;
    return ensureStarted();
  }

  Future<SharedScreenCapture?> _startAndStoreCapture(int generation) async {
    final capture = await _captureScreen();
    if (capture == null) return null;

    // A stop invalidates the generation before awaiting startup, so a capture
    // that finishes during stop or shutdown never becomes observable or leaks.
    if (_isShuttingDown || generation != _lifecycleGeneration) {
      await _disposeCapture(capture);
      return null;
    }

    capture.audioTrack?.enabled = _audioStreamingEnabled();
    _capture = capture;
    return capture;
  }

  @override
  Future<void> stop() {
    final shutdown = _shutdownFuture;
    if (shutdown != null) return shutdown;
    return _beginStop();
  }

  Future<void> _beginStop() {
    final stopInProgress = _stopFuture;
    if (stopInProgress != null) return stopInProgress;

    _lifecycleGeneration++;
    late final Future<void> stop;
    stop = _performStop().whenComplete(() {
      if (identical(_stopFuture, stop)) _stopFuture = null;
    });
    _stopFuture = stop;
    return stop;
  }

  Future<void> _performStop() async {
    final startup = _startup;
    if (startup != null) await startup;
    await _audioUpdate;

    final capture = _capture;
    _capture = null;
    if (capture != null) await _disposeCapture(capture);
  }

  @override
  Future<void> shutdown() {
    final existing = _shutdownFuture;
    if (existing != null) return existing;

    _isShuttingDown = true;
    _audioStreamingPreference?.removeListener(_onAudioStreamingChanged);
    final audioUpdate = _syncAudioStreaming();
    final shutdown = _shutdownAfterAudioUpdate(audioUpdate);
    _shutdownFuture = shutdown;
    return shutdown;
  }

  Future<void> _shutdownAfterAudioUpdate(Future<void> audioUpdate) async {
    try {
      await _beginStop();
    } finally {
      // An ordinary stop may already be awaiting an earlier audio update.
      // Shutdown also owns the final disable appended after that snapshot.
      await audioUpdate;
    }
  }

  Future<SharedScreenCapture?> _captureScreen() async {
    MediaStream? mediaStream;
    MediaStream? systemAudioStream;

    try {
      // Set shared native intent before asynchronous capturer registration.
      await _syncAudioStreaming();
      // On macOS the native capturer selects the display when connected.
      // Even getSources() asks WebRTC to capture thumbnails during negotiation.
      String? sourceId;
      if (_platform != ScreenCapturePlatform.macOS) {
        await _wakeDisplay();
        await Future<void>.delayed(_captureDelay);
        final sources = await _desktopCapturer.getSources(
          types: [SourceType.Screen],
        );
        if (sources.isEmpty) {
          hlog('No screen sources available', source: 'ScreenCapture');
          return null;
        }
        sourceId = sources.first.id;
        hlog(
          'Capturing screen: ${sources.first.name} (id: $sourceId)',
          source: 'ScreenCapture',
        );
      }

      // macOS 13+ returns a dormant audio track even when capture is disabled,
      // so later preference changes need neither new tracks nor renegotiation.
      // Linux captures audio separately from a monitor source
      // when the desktop implementation returns no audio track.
      final audioEnabled = _audioStreamingEnabled();
      mediaStream = await _mediaDevices.getDisplayMedia({
        'video': {
          if (sourceId != null) 'deviceId': {'exact': sourceId},
          'mandatory': {'minWidth': 1920, 'minHeight': 1080, 'frameRate': 30.0},
        },
        'audio': audioEnabled,
      });

      final videoTracks = mediaStream.getVideoTracks();
      if (videoTracks.isEmpty) {
        hlog('No video tracks in captured stream', source: 'ScreenCapture');
        await _disposeFailedStartup(mediaStream, systemAudioStream);
        return null;
      }

      final videoTrack = videoTracks.first;
      videoTrack.enabled = true;

      var audioTracks = mediaStream.getAudioTracks();
      if (audioEnabled &&
          audioTracks.isEmpty &&
          _platform == ScreenCapturePlatform.linux) {
        systemAudioStream = await _captureLinuxSystemAudio();
        audioTracks = systemAudioStream?.getAudioTracks() ?? [];
      }
      final audioTrack = audioTracks.isNotEmpty ? audioTracks.first : null;
      // The setting may have changed while getDisplayMedia/getUserMedia awaited.
      audioTrack?.enabled = !_isShuttingDown && _audioStreamingEnabled();
      await _syncAudioStreaming();
      if (audioEnabled) {
        final unavailableReason = switch (_platform) {
          ScreenCapturePlatform.macOS => 'unavailable (requires macOS 13+)',
          ScreenCapturePlatform.linux =>
            'unavailable (no PulseAudio monitor source)',
          ScreenCapturePlatform.other =>
            'unavailable (unsupported on this platform)',
        };
        hlog(
          'System audio ${audioTrack != null ? 'enabled' : unavailableReason}',
          source: 'ScreenCapture',
        );
      }

      if (sourceId != null) await _setStreamingDisplayId(sourceId);

      hlog('Screen tracks ready', source: 'ScreenCapture');
      return SharedScreenCapture(
        mediaStream: mediaStream,
        videoTrack: videoTrack,
        audioTrack: audioTrack,
        systemAudioStream: systemAudioStream,
      );
    } catch (error) {
      hlog('Failed to start screen capture: $error', source: 'ScreenCapture');
      await _disposeFailedStartup(mediaStream, systemAudioStream);
      return null;
    }
  }

  /// Captures Linux system audio from a PulseAudio/PipeWire monitor source.
  ///
  /// Device selection uses Helper.selectAudioInput because the desktop
  /// implementation's source constraint matches only a GUID, which PulseAudio
  /// leaves empty. Device enumeration and selection both fall back to the
  /// source name, allowing the device ID to round-trip.
  Future<MediaStream?> _captureLinuxSystemAudio() async {
    try {
      final devices = await _mediaDevices.enumerateDevices();
      final monitors = devices
          .where(
            (device) =>
                device.kind == 'audioinput' &&
                (device.deviceId.endsWith('.monitor') ||
                    device.label.startsWith('Monitor of')),
          )
          .toList();
      if (monitors.isEmpty) {
        hlog('No PulseAudio monitor source found', source: 'ScreenCapture');
        return null;
      }

      // Prefer the AFK container's sink. On a regular desktop the first
      // monitor generally belongs to the primary sink.
      final monitor = monitors.firstWhere(
        (device) => '${device.deviceId} ${device.label}'.toLowerCase().contains(
          'virtual_speaker',
        ),
        orElse: () => monitors.first,
      );
      if (monitors.length > 1) {
        hlog(
          'Multiple monitor sources: '
          '${monitors.map((device) => device.label).join(', ')}',
          source: 'ScreenCapture',
        );
      }
      hlog(
        'Capturing system audio from "${monitor.label}"',
        source: 'ScreenCapture',
      );
      await _selectAudioInput(monitor.deviceId);
      return await _mediaDevices.getUserMedia({
        'audio': {
          'optional': [
            {'sourceId': monitor.deviceId},
          ],
        },
      });
    } catch (error) {
      hlog(
        'Linux system audio capture failed: $error',
        source: 'ScreenCapture',
      );
      return null;
    }
  }

  Future<void> _disposeFailedStartup(
    MediaStream? mediaStream,
    MediaStream? systemAudioStream,
  ) async {
    final streams = <MediaStream>[];
    if (systemAudioStream != null) streams.add(systemAudioStream);
    if (mediaStream != null && !identical(mediaStream, systemAudioStream)) {
      streams.add(mediaStream);
    }

    for (final stream in streams) {
      try {
        await _disposeMediaStream(stream);
      } catch (error) {
        hlog(
          'Failed to clean up incomplete screen capture: $error',
          source: 'ScreenCapture',
        );
      }
    }
  }

  Future<void> _disposeCapture(SharedScreenCapture capture) async {
    hlog('Stopping screen capture', source: 'ScreenCapture');

    final streams = <MediaStream>[];
    final systemAudioStream = capture.systemAudioStream;
    if (systemAudioStream != null) streams.add(systemAudioStream);
    if (!identical(capture.mediaStream, systemAudioStream)) {
      streams.add(capture.mediaStream);
    }

    Object? firstError;
    StackTrace? firstStackTrace;
    for (final stream in streams) {
      try {
        await _disposeMediaStream(stream);
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }

  Future<void> _disposeMediaStream(MediaStream stream) async {
    Object? firstError;
    StackTrace? firstStackTrace;

    final stops = <Future<void>>[];
    for (final track in stream.getTracks()) {
      try {
        stops.add(track.stop());
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }
    try {
      await Future.wait(stops);
    } catch (error, stackTrace) {
      firstError ??= error;
      firstStackTrace ??= stackTrace;
    }

    try {
      await stream.dispose();
    } catch (error, stackTrace) {
      firstError ??= error;
      firstStackTrace ??= stackTrace;
    }

    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }
}
