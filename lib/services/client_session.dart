/// Represents a single client's WebRTC session.
///
/// Each connected client gets its own ClientSession with independent
/// peer connection and data channels, but they share the screen capture stream.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'package:afk_shared/afk_shared.dart';

import 'chunked_data_channel.dart';
import 'device_storage.dart';
import 'log_service.dart';

// Data channel reliability constants
const int _kMaxBufferedAmount = 256 * 1024;
const int _kLowBufferThreshold = 64 * 1024;

/// Log bufferedAmount when it exceeds this threshold (bytes).
const int _kBufferLogThreshold = 32 * 1024;
const Duration _kDrainCheckInterval = Duration(milliseconds: 16);

/// Callbacks for session events.
abstract class ClientSessionDelegate {
  void onSessionOffer(String deviceId, RTCSessionDescription offer);
  void onSessionIceCandidate(String deviceId, RTCIceCandidate candidate);

  /// [generation] identifies which session instance emitted the event, so
  /// the delegate can ignore events from a torn-down predecessor of the
  /// device's current session.
  void onSessionStateChanged(
    String deviceId,
    int generation,
    RTCPeerConnectionState state,
  );
  void onSessionDataChannelOpen(String deviceId);
  void onSessionDataChannelMessage(String deviceId, String message);
  void onSessionChunkedChannelOpen(String deviceId, int generation);

  /// [generation] keeps replies scoped to the originating current session.
  void onSessionChunkedChannelMessage(
    String deviceId,
    int generation,
    String message,
  );
  void onSessionTerminalChannelOpen(String deviceId);
  void onSessionTerminalChannelMessage(String deviceId, Uint8List data);

  /// Dispatch only on the originating connection, never a replacement peer.
  void onSessionTunnelStream(
    String deviceId,
    int generation,
    TunnelStream stream,
  );
}

class ClientSession {
  final String deviceId;
  final int generation;
  final DateTime connectedAt;
  final ClientSessionDelegate delegate;

  RTCPeerConnection? _peerConnection;
  RTCDataChannel? _dataChannel;
  ChunkedDataChannel? _chunkedDataChannel;
  RTCDataChannel? _terminalChannel;
  RTCDataChannel? _tunnelChannel;
  final _channels = <RTCDataChannel>[];
  final _clock = Stopwatch()..start();
  ChannelMeter? _meter;
  int? _lastSampleUs;
  bool _sampling = false;
  Map<String, ChannelRates> _rates = {};
  String? _relayProtocol;
  TunnelMux? _tunnel;
  // Retained so video encoding can be paused/resumed per client at runtime.
  RTCRtpSender? _videoSender;
  RTCPeerConnectionState _connectionState =
      RTCPeerConnectionState.RTCPeerConnectionStateNew;

  // Message queue for backpressure handling
  final Queue<String> _messageQueue = Queue<String>();
  bool _isDraining = false;

  /// ICE servers the phone sent in `connect`, already validated. Used after
  /// the host's own, so a TURN server set in the environment wins.
  final List<Map<String, dynamic>> clientIceServers;

  /// Whether the phone announced the preview tunnel in `connect`. Released
  /// clients route unknown channels to GUI input, so the channel is created
  /// only for clients that ask for it.
  final bool tunnelEnabled;
  bool get tunnelOpen =>
      _tunnelChannel?.state == RTCDataChannelState.RTCDataChannelOpen;

  ClientSession({
    required this.deviceId,
    required this.generation,
    required this.delegate,
    this.clientIceServers = const [],
    this.tunnelEnabled = false,
  }) : connectedAt = DateTime.now();

  RTCPeerConnectionState get connectionState => _connectionState;
  bool get isConnected =>
      _connectionState ==
      RTCPeerConnectionState.RTCPeerConnectionStateConnected;
  bool get hasDataChannel =>
      _dataChannel?.state == RTCDataChannelState.RTCDataChannelOpen;

  /// This session's ICE servers: the host's own, then the phone's new ones.
  /// Sent back in the offer, so both peers use the same list.
  List<Map<String, dynamic>> get iceServers =>
      mergeIceServers(hostIceServers, clientIceServers);

  /// The host's own ICE servers: STUN, plus a TURN server from the
  /// environment when one is configured.
  static List<Map<String, dynamic>> get hostIceServers {
    final servers = <Map<String, dynamic>>[
      {'urls': 'stun:stun.l.google.com:19302'},
    ];

    // Prefer runtime environment variables for Docker/cloud deployments,
    // with --dart-define values as a fallback for local builds.
    final turnUrl = _readConfig(
      'TURN_SERVER_URL',
      const String.fromEnvironment('TURN_SERVER_URL'),
    );
    final turnUser = _readConfig(
      'TURN_SERVER_USERNAME',
      const String.fromEnvironment('TURN_SERVER_USERNAME'),
    );
    final turnPass = _readConfig(
      'TURN_SERVER_PASSWORD',
      const String.fromEnvironment('TURN_SERVER_PASSWORD'),
    );

    if (turnUrl.isNotEmpty) {
      servers.add({
        'urls': turnUrl,
        if (turnUser.isNotEmpty) 'username': turnUser,
        if (turnPass.isNotEmpty) 'credential': turnPass,
      });
    }

    return servers;
  }

  Map<String, dynamic> get _configuration => {
    'iceServers': iceServers,
    'sdpSemantics': 'unified-plan',
  };

  static const _offerConstraints = {
    'mandatory': {'OfferToReceiveAudio': false, 'OfferToReceiveVideo': false},
  };

  /// Initializes video and any available shared system-audio track.
  /// Dormant audio stays negotiated so it can be enabled without reconnecting.
  Future<bool> initialize(
    MediaStreamTrack videoTrack,
    MediaStream stream, {
    MediaStreamTrack? audioTrack,
  }) async {
    try {
      // Log ICE server configuration (URLs only; never the credentials)
      final serverUrls = iceServers.map((s) => s['urls']).toList();
      hlog(
        '[$deviceId] ICE servers: $serverUrls'
        '${clientIceServers.isEmpty ? '' : ' (${clientIceServers.length} from client)'}',
        source: 'Session',
      );

      _peerConnection = await createPeerConnection(_configuration);

      _peerConnection!.onIceCandidate = (candidate) {
        final candidateType = _parseIceCandidateType(candidate.candidate);
        hlog('[$deviceId] ICE candidate: $candidateType', source: 'Session');
        delegate.onSessionIceCandidate(deviceId, candidate);
      };

      _peerConnection!.onIceConnectionState = (state) {
        hlog('[$deviceId] ICE connection state: $state', source: 'Session');
        if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
          hlog(
            '[$deviceId] ICE FAILED - no valid candidate pair',
            source: 'Session',
          );
        }
      };

      _peerConnection!.onIceGatheringState = (state) {
        hlog('[$deviceId] ICE gathering: $state', source: 'Session');
      };

      _peerConnection!.onConnectionState = (state) {
        hlog('[$deviceId] Connection state: $state', source: 'Session');
        _connectionState = state;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          unawaited(_logIcePath());
        }
        delegate.onSessionStateChanged(deviceId, generation, state);
      };

      // Create data channels
      await _initializeDataChannels();

      // Add video track
      final sender = await _peerConnection!.addTrack(videoTrack, stream);
      _videoSender = sender;

      // Add system audio track (Opus defaults are fine for notification/app
      // sounds; no encoding parameters to tune here)
      if (audioTrack != null) {
        await _peerConnection!.addTrack(audioTrack, stream);
      }

      // Configure encoding
      try {
        final parameters = sender.parameters;
        if (parameters.encodings != null && parameters.encodings!.isNotEmpty) {
          final scaleFactor = DeviceStorage.shared.getStreamQuality();
          parameters.encodings![0].maxBitrate = 8000000; // 8 Mbps
          parameters.encodings![0].scaleResolutionDownBy = scaleFactor;
          await sender.setParameters(parameters);
        }
      } catch (e) {
        hlog('[$deviceId] Failed to set encoding: $e', source: 'Session');
      }

      // Set codec preferences
      await _setCodecPreferences();

      hlog('[$deviceId] Session initialized', source: 'Session');
      return true;
    } catch (e) {
      hlog('[$deviceId] Failed to initialize: $e', source: 'Session');
      return false;
    }
  }

  /// Pause or resume video encoding for this client.
  ///
  /// Deactivating the sender's encoding stops RTP output and encoder work for
  /// this client only, without renegotiation; other clients sharing the
  /// capture stream are unaffected. Resuming triggers a fresh keyframe.
  Future<void> setVideoPaused(bool paused) async {
    final sender = _videoSender;
    if (sender == null) return;
    try {
      final parameters = sender.parameters;
      if (parameters.encodings != null && parameters.encodings!.isNotEmpty) {
        parameters.encodings![0].active = !paused;
        await sender.setParameters(parameters);
        hlog(
          '[$deviceId] Video ${paused ? 'paused' : 'resumed'}',
          source: 'Session',
        );
      }
    } catch (e) {
      hlog(
        '[$deviceId] Failed to ${paused ? 'pause' : 'resume'} video: $e',
        source: 'Session',
      );
    }
  }

  Future<void> _initializeDataChannels() async {
    if (_peerConnection == null) return;

    // Input data channel
    final inputConfig = RTCDataChannelInit()
      ..ordered = true
      ..maxRetransmits = 3;

    _dataChannel = await _peerConnection!.createDataChannel(
      'input',
      inputConfig,
    );

    _dataChannel!.onDataChannelState = (state) {
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        delegate.onSessionDataChannelOpen(deviceId);
      }
    };

    _dataChannel!.onMessage = (message) {
      if (message.type == MessageType.text) {
        delegate.onSessionDataChannelMessage(deviceId, message.text);
      }
    };

    // Chunked data channel for large control messages (e.g. terminal_* JSON)
    final dataConfig = RTCDataChannelInit()..ordered = true;

    final rtcChannel = await _peerConnection!.createDataChannel(
      'data',
      dataConfig,
    );
    _chunkedDataChannel = ChunkedDataChannel(rtcChannel);

    _chunkedDataChannel!.onMessage = (message) {
      delegate.onSessionChunkedChannelMessage(deviceId, generation, message);
    };

    _chunkedDataChannel!.onStateChange = (state) {
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        delegate.onSessionChunkedChannelOpen(deviceId, generation);
      }
    };

    // Terminal channel — raw PTY bytes, binary, ordered + reliable.
    // Frame format: [sid:1][bytes...].
    final terminalConfig = RTCDataChannelInit()..ordered = true;
    _terminalChannel = await _peerConnection!.createDataChannel(
      'terminal',
      terminalConfig,
    );

    _terminalChannel!.onDataChannelState = (state) {
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        delegate.onSessionTerminalChannelOpen(deviceId);
      }
    };

    _terminalChannel!.onMessage = handleTerminalDataChannelMessage;

    if (tunnelEnabled) await _initializeTunnel();
    _channels.addAll([
      _dataChannel!,
      rtcChannel,
      _terminalChannel!,
      ?_tunnelChannel,
    ]);
    for (final channel in _channels) {
      channel.onBufferedAmountChange = (amount, _) =>
          _meter?.observe(channel.label, amount);
    }
  }

  /// Multiplexed preview and negotiated clipboard streams.
  Future<void> _initializeTunnel() async {
    final channel = await _peerConnection!.createDataChannel(
      kTunnelChannelLabel,
      RTCDataChannelInit()..ordered = true,
    );
    _tunnelChannel = channel;
    final mux = TunnelMux(
      send: (frame) {
        if (channel.state == RTCDataChannelState.RTCDataChannelOpen) {
          channel.send(RTCDataChannelMessage.fromBinary(frame));
        }
      },
      onStream: (stream) =>
          delegate.onSessionTunnelStream(deviceId, generation, stream),
    );
    _tunnel = mux;
    channel.onMessage = (message) {
      if (message.isBinary) mux.handleMessage(message.binary);
    };
    channel.onDataChannelState = (state) {
      hlog('[$deviceId] Tunnel channel: $state', source: 'Session');
      if (state == RTCDataChannelState.RTCDataChannelClosed) mux.close();
    };
  }

  /// Route terminal bytes and input sent here by pre-terminal clients.
  void handleTerminalDataChannelMessage(RTCDataChannelMessage message) {
    if (message.isBinary) {
      delegate.onSessionTerminalChannelMessage(deviceId, message.binary);
    } else if (isDiagnosticProbe(message.text)) {
      final channel = _terminalChannel;
      if (channel?.state == RTCDataChannelState.RTCDataChannelOpen) {
        unawaited(
          channel!.send(message).catchError((Object e) {
            hlog('Terminal echo failed: $e', source: 'Latency');
          }),
        );
      }
    } else {
      // Released clients treat every non-`data` channel as GUI input, so the
      // later `terminal` channel replaces their `input` channel reference.
      // Keep their JSON on the normal validated control/input dispatch path.
      // TODO: Remove this text fallback and its compatibility tests once
      // pre-terminal clients are no longer supported.
      // New input commands don't belong to this legacy compatibility path.
      if (WireMessageCodec.tryDecode(message.text)?.type ==
          kInputPasteCurrent) {
        return;
      }
      delegate.onSessionDataChannelMessage(deviceId, message.text);
    }
  }

  /// Include the previous sample so no native stats call delays either echo.
  Map<String, dynamic> get diagnosticReply => {
    'rates': encodeChannelRates(_rates),
    'relayProtocol': ?_relayProtocol,
  };

  /// Driven by the phone's overlay, never by a permanent host timer.
  Future<void> sampleDiagnostics(Map<String, dynamic> phone) async {
    final pc = _peerConnection;
    final now = _clock.elapsedMicroseconds;
    final last = _lastSampleUs;
    if (pc == null || _sampling || (last != null && now - last < 500000)) {
      return;
    }
    _sampling = true;
    _lastSampleUs = now;
    if (last == null || now - last > 3000000) {
      _meter = ChannelMeter();
      _rates = {};
    }
    final meter = _meter!;
    try {
      for (final channel in _channels) {
        unawaited(meter.poll(channel.label, channel.getBufferedAmount));
      }
      final reports = await pc.getStats();
      if (pc != _peerConnection || _meter != meter) return;
      final entries = reports.map(
        (r) => (id: r.id, type: r.type, values: r.values),
      );
      final remote = phone['relayProtocol'];
      final path = describeIcePath(
        entries,
        remoteRelayProtocol: remote is String ? remote : null,
      );
      _relayProtocol = path.localRelayProtocol;
      _rates = meter.sample(entries, _clock.elapsedMicroseconds);
      final timings = {
        for (final key in [
          'iceMs',
          'term50',
          'term95',
          'data50',
          'data95',
          'echoMs',
        ])
          if (phone[key] is int) key: phone[key],
      };
      hlog(
        'peer=$generation ${path.description} ICE=${path.rttMs?.round()}ms '
        'phoneMs=$timings [txB/s,rxB/s,peakB] '
        'phone=${encodeChannelRates(decodeChannelRates(phone['rates']))} '
        'host=${encodeChannelRates(_rates)}',
        source: 'Latency',
      );
    } catch (e) {
      hlog('Sampling failed: $e', source: 'Latency');
    } finally {
      _sampling = false;
    }
  }

  Future<void> _setCodecPreferences() async {
    final transceivers = await _peerConnection!.getTransceivers();

    for (final transceiver in transceivers) {
      if (transceiver.sender.track?.kind == 'video') {
        try {
          final capabilities = await getRtpSenderCapabilities('video');
          List<RTCRtpCodecCapability> prioritizedCodecs = [];
          List<RTCRtpCodecCapability> otherCodecs = [];
          final codecs = capabilities.codecs ?? [];

          // Prefer VP9
          for (var c in codecs) {
            if (c.mimeType.toLowerCase().contains('vp9')) {
              prioritizedCodecs.add(c);
              break;
            }
          }

          // Then H264
          for (var c in codecs) {
            if (c.mimeType.toLowerCase().contains('h264')) {
              prioritizedCodecs.add(c);
            }
          }

          // Rest
          for (var c in codecs) {
            if (!prioritizedCodecs.contains(c)) {
              otherCodecs.add(c);
            }
          }

          final finalCodecs = [...prioritizedCodecs, ...otherCodecs];
          if (finalCodecs.isNotEmpty) {
            await transceiver.setCodecPreferences(finalCodecs);
          }
        } catch (e) {
          hlog(
            '[$deviceId] Failed to set codec preferences: $e',
            source: 'Session',
          );
        }
      }
    }
  }

  /// Create and return SDP offer.
  Future<void> createOffer({bool iceRestart = false}) async {
    if (_peerConnection == null) return;

    try {
      final constraints = Map<String, dynamic>.from(_offerConstraints);
      if (iceRestart) {
        constraints['mandatory'] = {
          ...(constraints['mandatory'] as Map<String, dynamic>? ?? {}),
          'IceRestart': true,
        };
      }

      final offer = await _peerConnection!.createOffer(constraints);
      await _peerConnection!.setLocalDescription(offer);

      delegate.onSessionOffer(deviceId, offer);
    } catch (e) {
      hlog('[$deviceId] Failed to create offer: $e', source: 'Session');
    }
  }

  /// Logs whether the connection is direct or through a TURN relay.
  Future<void> _logIcePath() async {
    final pc = _peerConnection;
    if (pc == null) return;
    try {
      final reports = await pc.getStats();
      final path = describeIcePath(
        reports.map((r) => (id: r.id, type: r.type, values: r.values)),
      );
      hlog('[$deviceId] Path: ${path.description}', source: 'Session');
    } catch (e) {
      hlog('[$deviceId] Path: unavailable ($e)', source: 'Session');
    }
  }

  /// Set remote SDP answer.
  Future<void> setRemoteAnswer(String sdp) async {
    if (_peerConnection == null) return;

    try {
      final answer = RTCSessionDescription(sdp, 'answer');
      await _peerConnection!.setRemoteDescription(answer);
    } catch (e) {
      hlog('[$deviceId] Failed to set remote answer: $e', source: 'Session');
    }
  }

  /// Add remote ICE candidate.
  Future<void> addIceCandidate(
    String candidate,
    String? sdpMid,
    int sdpMLineIndex,
  ) async {
    if (_peerConnection == null) return;

    final candidateType = _parseIceCandidateType(candidate);
    hlog('[$deviceId] Remote ICE candidate: $candidateType', source: 'Session');

    try {
      final iceCandidate = RTCIceCandidate(candidate, sdpMid, sdpMLineIndex);
      await _peerConnection!.addCandidate(iceCandidate);
    } catch (e) {
      hlog('[$deviceId] Failed to add ICE candidate: $e', source: 'Session');
    }
  }

  /// Send message over data channel with backpressure handling.
  void sendDataChannelMessage(String message) {
    if (_dataChannel == null ||
        _dataChannel!.state != RTCDataChannelState.RTCDataChannelOpen) {
      return;
    }

    final bufferedAmount = _dataChannel!.bufferedAmount ?? 0;

    if (bufferedAmount < _kMaxBufferedAmount && _messageQueue.isEmpty) {
      _dataChannel!.send(RTCDataChannelMessage(message));
    } else {
      _messageQueue.add(message);
      if (!_isDraining) {
        _startDrainQueue();
      }
    }
  }

  /// Send message over chunked data channel.
  void sendChunkedMessage(String message) {
    if (_chunkedDataChannel == null || !_chunkedDataChannel!.isOpen) {
      return;
    }
    _chunkedDataChannel!.send(message);
  }

  /// Send raw bytes over the terminal data channel.
  ///
  /// Automatically splits [frame] into safe-sized WebRTC messages when it
  /// exceeds [kMaxTerminalFrameBytes]. Each message is independently
  /// consumable by the receiving emulator.
  void sendTerminalBytes(Uint8List frame) {
    if (_terminalChannel == null ||
        _terminalChannel!.state != RTCDataChannelState.RTCDataChannelOpen) {
      hlog(
        'Terminal: dropped ${frame.length} byte(s) (channel not open)',
        source: 'RTC',
      );
      return;
    }

    final channel = _terminalChannel!;
    final sid = frame[0];
    final payload = frame.length > 1
        ? Uint8List.sublistView(frame, 1)
        : Uint8List(0);
    final frames = splitTerminalFrames(sid, payload);
    for (final f in frames) {
      try {
        channel.send(RTCDataChannelMessage.fromBinary(f));
      } catch (e) {
        hlog('Terminal: send error for ${f.length} byte(s): $e', source: 'RTC');
      }
    }
    // Log bufferedAmount when it exceeds a threshold.
    final buffered = channel.bufferedAmount ?? 0;
    if (buffered >= _kBufferLogThreshold) {
      hlog(
        'Terminal: bufferedAmount=${buffered}B (${frames.length} frame(s), '
        'total ${frame.length}B)',
        source: 'RTC',
      );
    }
  }

  /// Whether the terminal data channel is open.
  bool get hasTerminalChannel =>
      _terminalChannel?.state == RTCDataChannelState.RTCDataChannelOpen;

  void _startDrainQueue() {
    if (_isDraining) return;
    _isDraining = true;
    _drainQueue();
  }

  Future<void> _drainQueue() async {
    while (_messageQueue.isNotEmpty) {
      if (_dataChannel == null ||
          _dataChannel!.state != RTCDataChannelState.RTCDataChannelOpen) {
        _messageQueue.clear();
        break;
      }

      final bufferedAmount = _dataChannel!.bufferedAmount ?? 0;

      if (bufferedAmount < _kLowBufferThreshold) {
        while (_messageQueue.isNotEmpty &&
            (_dataChannel!.bufferedAmount ?? 0) < _kMaxBufferedAmount) {
          final message = _messageQueue.removeFirst();
          _dataChannel!.send(RTCDataChannelMessage(message));
        }
      }

      if (_messageQueue.isNotEmpty) {
        await Future.delayed(_kDrainCheckInterval);
      }
    }

    _isDraining = false;
  }

  /// Close the session and release resources.
  Future<void> close() async {
    hlog('[$deviceId] Closing session', source: 'Session');

    // Detach handlers before anything awaits: events fired while the
    // channels below close would otherwise still reach the delegate, where
    // they can be misattributed to this device's replacement session.
    if (_peerConnection != null) {
      _peerConnection!.onConnectionState = null;
      _peerConnection!.onIceCandidate = null;
      _peerConnection!.onIceConnectionState = null;
      _peerConnection!.onIceGatheringState = null;
    }

    _messageQueue.clear();
    _isDraining = false;
    _meter = null;
    for (final channel in _channels) {
      channel.onBufferedAmountChange = null;
    }
    _channels.clear();

    await _dataChannel?.close();
    _dataChannel = null;

    _chunkedDataChannel?.dispose();
    _chunkedDataChannel = null;

    await _terminalChannel?.close();
    _terminalChannel = null;

    _tunnel?.close();
    _tunnel = null;
    await _tunnelChannel?.close();
    _tunnelChannel = null;

    _videoSender = null;

    await _peerConnection?.close();
    _peerConnection = null;

    _connectionState = RTCPeerConnectionState.RTCPeerConnectionStateClosed;
  }

  /// Read deployment config from runtime environment first, then fall back
  /// to compile-time --dart-define values for local builds.
  static String _readConfig(String key, String fallback) {
    final runtimeValue = Platform.environment[key]?.trim();
    if (runtimeValue != null && runtimeValue.isNotEmpty) {
      return runtimeValue;
    }
    return fallback;
  }

  /// Parse ICE candidate string to extract type and transport info.
  /// Candidate types: host (local), srflx (STUN), relay (TURN)
  static String _parseIceCandidateType(String? candidate) {
    if (candidate == null || candidate.isEmpty) {
      return 'empty';
    }

    // Extract candidate type (host, srflx, prflx, relay)
    final typeMatch = RegExp(r'typ (\w+)').firstMatch(candidate);
    final type = typeMatch?.group(1) ?? 'unknown';

    // Extract protocol (udp, tcp)
    final protoMatch = RegExp(
      r'udp|tcp',
      caseSensitive: false,
    ).firstMatch(candidate);
    final protocol = protoMatch?.group(0)?.toLowerCase() ?? '?';

    // Extract IP address (for debugging - helps identify network path)
    final ipMatch = RegExp(r'(\d+\.\d+\.\d+\.\d+)').firstMatch(candidate);
    final ip = ipMatch?.group(1) ?? '';

    // For relay candidates, also extract relay protocol
    String relayInfo = '';
    if (type == 'relay') {
      relayInfo = ' (TURN)';
    }

    return '$type/$protocol${ip.isNotEmpty ? ' $ip' : ''}$relayInfo';
  }
}
