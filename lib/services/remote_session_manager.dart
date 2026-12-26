/// Coordinates the remote desktop streaming session lifecycle.
/// Orchestrates signaling, WebRTC, network monitoring, and peripheral services
/// (cursor, window, input) - delegates to specialized services for each.
///
/// Supports multiple concurrent client connections, each with independent
/// WebRTC peer connections sharing a single screen capture stream.
library;

import 'dart:async';
import 'dart:convert';

import 'package:afk_shared/afk_shared.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'app_host_service.dart';
import 'client_input_queue.dart';
import 'client_session.dart';
import 'clipboard_control.dart';
import 'host_clipboard.dart';
import 'crypto_service.dart';
import 'cursor_service.dart';
import 'device_storage.dart';
import 'display_wake_service.dart';
import 'input_service.dart';
import 'log_service.dart';
import 'network_monitor_service.dart';
import 'permissions_service.dart';
import 'push_notification_service.dart';
import 'screen_capture_service.dart';
import 'preview_control.dart';
import 'preview_proxy.dart';
import 'preview_registry.dart';
import 'terminal_bridge.dart';
import 'terminal_session_manager.dart';

import 'signaling_service.dart';
import 'window_manager_service.dart';

/// Creates the WebRTC session owned by one connected client.
typedef ClientSessionFactory =
    ClientSession Function({
      required String deviceId,
      required int generation,
      required ClientSessionDelegate delegate,
      List<Map<String, dynamic>> clientIceServers,
      bool tunnelEnabled,
    });

class RemoteSessionManager extends ChangeNotifier
    implements SignalingServiceDelegate, ClientSessionDelegate {
  final SignalingService _signalingService;
  final NetworkMonitor _networkMonitor;
  late final PushNotificationService _pushNotifications;
  final ClientSessionFactory _clientSessionFactory;
  final ScreenCapture _screenCapture;
  final Future<bool> Function() _wakeDisplay;
  final Future<bool> Function() _refreshVideoCapture;
  final Future<bool> Function(CaptureDemand) _setCaptureDemand;
  final Future<bool> Function(bool) _setPreventAutoLock;
  final ValueListenable<bool> _preventAutoLockEnabled;
  final Duration _offerDelay;

  // Serialize native transitions so a pending enable can never finish after
  // the last disconnect's disable. Demand is independent of video visibility.
  bool _autoLockRequested = false;
  bool _autoLockNeedsRetry = false;
  Future<void> _autoLockUpdate = Future<void>.value();

  // Video demand belongs to session identity, not device IDs that reconnect.
  // Unknown clients initially need video for compatibility with older clients.
  final Map<ClientSession, bool> _videoPaused = {};
  CaptureDemand? _requestedDemand;
  bool _captureDemandNeedsRetry = false;
  Future<void> _captureDemandUpdate = Future<void>.value();

  /// Active client sessions, keyed by device ID.
  final Map<String, ClientSession> _sessions = {};
  final Map<ClientSession, Future<void>> _sessionClosures = {};
  final ClientInputQueue _clientInputQueue = ClientInputQueue();

  /// Terminal bridge per connected client.
  final Map<String, TerminalBridge> _terminalBridges = {};

  /// Per-client preview messages; the list itself is shared by all clients.
  final Map<String, PreviewControl> _previewControls = {};
  final Map<ClientSession, ClipboardControl> _clipboards = {};
  final ClipBoardAdapter? _clipboardBoard;
  late final PreviewProxy _previewProxy = PreviewProxy();

  /// Current setup generation for each device. The sequence remains global so
  /// a cancelled generation can never become current again, but staleness is
  /// checked only against another setup for the same device.
  final Map<String, int> _sessionGenerations = {};
  int _nextSessionGeneration = 0;

  /// An offer the client never answers can leave the peer in `new`
  /// indefinitely: no WebRTC state change ever triggers cleanup, so the
  /// attempt would hold capture forever. Bound setup to reaching Connected.
  final Duration _setupTimeout;
  final Map<String, Timer> _setupDeadlines = {};

  /// Session start time for duration logging.
  DateTime? _firstSessionStartTime;

  bool _isShuttingDown = false;
  Future<void>? _shutdownFuture;

  /// Returns true if any client is actively streaming.
  bool get isStreaming => _sessions.values.any((s) => s.isConnected);

  /// Number of connected clients.
  int get connectedClientCount =>
      _sessions.values.where((s) => s.isConnected).length;

  /// List of connected device IDs.
  List<String> get connectedDeviceIds => _sessions.entries
      .where((e) => e.value.isConnected)
      .map((e) => e.key)
      .toList();

  RemoteSessionManager({
    SignalingService? signalingService,
    NetworkMonitor? networkMonitor,
    ClientSessionFactory? clientSessionFactory,
    ClipBoardAdapter? clipboardBoard,
    ScreenCapture? screenCapture,
    Future<bool> Function()? wakeDisplay,
    Future<bool> Function()? refreshVideoCapture,
    Future<bool> Function(CaptureDemand)? setCaptureDemand,
    Future<bool> Function(bool)? setPreventAutoLock,
    ValueListenable<bool>? preventAutoLockEnabled,
    Duration offerDelay = const Duration(milliseconds: 500),
    Duration setupTimeout = const Duration(seconds: 30),
  }) : _signalingService = signalingService ?? SignalingService(),
       _clipboardBoard =
           clipboardBoard ??
           (HostClipboard.supported ? const HostClipboard() : null),
       _networkMonitor = networkMonitor ?? NetworkMonitorService.shared,
       _clientSessionFactory = clientSessionFactory ?? _createClientSession,
       _screenCapture = screenCapture ?? ScreenCaptureService(),
       _wakeDisplay = wakeDisplay ?? DisplayWakeService.shared.wakeDisplay,
       _refreshVideoCapture =
           refreshVideoCapture ?? DisplayWakeService.shared.refreshVideoCapture,
       _setCaptureDemand =
           setCaptureDemand ?? DisplayWakeService.shared.setCaptureDemand,
       _setPreventAutoLock =
           setPreventAutoLock ?? DisplayWakeService.shared.setPreventAutoLock,
       _preventAutoLockEnabled =
           preventAutoLockEnabled ??
           DeviceStorage.shared.preventAutoLockEnabled,
       _offerDelay = offerDelay,
       _setupTimeout = setupTimeout {
    _preventAutoLockEnabled.addListener(_syncAutoLockPrevention);
    _signalingService.delegate = this;
    _pushNotifications = PushNotificationService(
      signalingService: _signalingService,
    );
  }

  @visibleForTesting
  RemoteSessionManager.forTesting({
    required SignalingService signalingService,
    required ClientSessionFactory clientSessionFactory,
    ClipBoardAdapter? clipboardBoard,
    required ScreenCapture screenCapture,
    NetworkMonitor? networkMonitor,
    Future<bool> Function()? wakeDisplay,
    Future<bool> Function()? refreshVideoCapture,
    Future<bool> Function(CaptureDemand)? setCaptureDemand,
    Future<bool> Function(bool)? setPreventAutoLock,
    ValueListenable<bool>? preventAutoLockEnabled,
    Duration offerDelay = Duration.zero,
    Duration setupTimeout = const Duration(seconds: 30),
  }) : this(
         signalingService: signalingService,
         networkMonitor: networkMonitor,
         clientSessionFactory: clientSessionFactory,
         clipboardBoard: clipboardBoard,
         screenCapture: screenCapture,
         wakeDisplay: wakeDisplay,
         refreshVideoCapture: refreshVideoCapture,
         setCaptureDemand: setCaptureDemand,
         setPreventAutoLock: setPreventAutoLock,
         preventAutoLockEnabled: preventAutoLockEnabled,
         offerDelay: offerDelay,
         setupTimeout: setupTimeout,
       );

  static ClientSession _createClientSession({
    required String deviceId,
    required int generation,
    required ClientSessionDelegate delegate,
    List<Map<String, dynamic>> clientIceServers = const [],
    bool tunnelEnabled = false,
  }) {
    return ClientSession(
      deviceId: deviceId,
      generation: generation,
      delegate: delegate,
      clientIceServers: clientIceServers,
      tunnelEnabled: tunnelEnabled,
    );
  }

  /// Initialize and auto-connect to signaling server
  Future<void> initialize() async {
    if (_isShuttingDown) return;
    PreviewRegistry.shared.workingDirectory = _terminalWorkingDirectory;

    await DeviceStorage.shared.initialize();

    // Initialize crypto only after storage has either recovered the exact
    // existing identity or established that this is a fresh installation.
    try {
      final storedPrivateKey = DeviceStorage.shared.getPrivateKey();
      if (storedPrivateKey != null) {
        await CryptoService.shared.initialize(seed: storedPrivateKey);
      } else {
        await CryptoService.shared.initialize();
        final newPrivateKey = await CryptoService.shared.getPrivateKeyBytes();
        final newPublicKey = await CryptoService.shared.getPublicKeyBase64();
        await DeviceStorage.shared.storeKeyPair(newPrivateKey, newPublicKey);
      }
    } catch (error) {
      hlog('Host identity setup failed: $error', source: 'RemoteSession');
      rethrow;
    }

    hlog(
      'Initialized, device: ${DeviceStorage.shared.getOrCreateDeviceId()}',
      source: 'RemoteSession',
    );

    if (_isShuttingDown) return;

    // Start network monitoring for faster reconnection
    _startNetworkMonitoring();

    // Auto-connect to signaling
    unawaited(_signalingService.connect());
  }

  /// Start monitoring network connectivity for faster reconnection
  void _startNetworkMonitoring() {
    _networkMonitor.onNetworkBecameAvailable = () {
      if (_isShuttingDown) return;
      hlog(
        'Network became available, triggering reconnect',
        source: 'RemoteSession',
      );
      _signalingService.reconnectImmediately();
    };
    _networkMonitor.onNetworkBecameUnavailable = () {
      if (_isShuttingDown) return;
      hlog(
        'Network unavailable, disconnecting signaling to avoid stale connection',
        source: 'RemoteSession',
      );
      unawaited(_signalingService.disconnect());
    };
    _networkMonitor.startMonitoring();
  }

  /// Forward an attention message to the most recently connected phone.
  /// Notification sources stay independent of signaling and APNs delivery.
  void sendPushNotification(String message) {
    if (_isShuttingDown) return;
    _pushNotifications.send(message);
  }

  /// Permanently stops signaling, sessions, monitors, and capture.
  Future<void> shutdown() {
    final existing = _shutdownFuture;
    if (existing != null) return existing;

    // Detach all callback entry points before the first await. This prevents
    // native or network events from reaching a disposed ChangeNotifier while
    // asynchronous resource cleanup is still running.
    _isShuttingDown = true;
    _preventAutoLockEnabled.removeListener(_syncAutoLockPrevention);
    _syncAutoLockPrevention();
    _sessionGenerations.clear();
    for (final deadline in _setupDeadlines.values) {
      deadline.cancel();
    }
    _setupDeadlines.clear();
    unawaited(_syncCaptureDemand());
    _signalingService.delegate = null;
    _networkMonitor.onNetworkBecameAvailable = null;
    _networkMonitor.onNetworkBecameUnavailable = null;
    CursorService.shared.onCursorChanged = null;
    WindowManagerService.shared.sendDataChannelMessage = null;

    final shutdown = _performShutdown();
    _shutdownFuture = shutdown;
    return shutdown;
  }

  Future<void> _performShutdown() async {
    await _runCleanupStep('automatic lock prevention', () => _autoLockUpdate);
    await _runCleanupStep('capture demand', () => _captureDemandUpdate);
    await _runCleanupStep('signaling', _signalingService.disconnect);
    await _runCleanupStep('network monitor', _networkMonitor.stopMonitoring);

    final sessions = _sessions.values.toSet().toList();
    _sessions.clear();
    _videoPaused.clear();
    for (final bridge in _terminalBridges.values) {
      bridge.dispose();
    }
    _terminalBridges.clear();
    for (final control in _previewControls.values) {
      control.dispose();
    }
    _previewControls.clear();
    await _previewProxy.close();

    final sessionClosures = _sessionClosures.values.toList();
    for (final session in sessions) {
      sessionClosures.add(_closeClientSession(session));
    }
    await Future.wait([
      _runCleanupStep('screen capture', _screenCapture.shutdown),
      ...sessionClosures,
    ]);

    await _runCleanupStep(
      'cursor monitor',
      CursorService.shared.stopMonitoring,
    );
    await _runCleanupStep(
      'window monitor',
      WindowManagerService.shared.stopMonitoring,
    );

    _firstSessionStartTime = null;
  }

  Future<void> _runCleanupStep(
    String resource,
    FutureOr<void> Function() close,
  ) async {
    try {
      await close();
    } catch (error) {
      hlog('Failed to stop $resource: $error', source: 'RemoteSession');
    }
  }

  @override
  void notifyListeners() {
    if (!_isShuttingDown) super.notifyListeners();
  }

  @override
  void dispose() {
    unawaited(shutdown());
    super.dispose();
  }

  /// Reconnect to signaling (e.g., after pairing)
  void reconnect() {
    if (!_isShuttingDown) unawaited(_signalingService.connect());
  }

  // MARK: - SignalingServiceDelegate

  @override
  void onSignalingStateChanged(SignalingConnectionState state) {
    if (_isShuttingDown) return;
    _updateNativeState();
    notifyListeners();
  }

  @override
  Future<void> onConnectRequest(
    String fromDeviceId,
    Map<String, dynamic> data,
  ) async {
    if (_isShuttingDown) return;
    hlog('Connect request from: $fromDeviceId', source: 'RemoteSession');

    if (DeviceStorage.shared.getPairedClient(byDeviceId: fromDeviceId) ==
        null) {
      hlog(
        'Ignoring connect request from unpaired device: $fromDeviceId',
        source: 'RemoteSession',
      );
      return;
    }

    // Persist APNs token and last-connected client for push notifications
    final apnsToken = data['apnsToken'] as String?;
    if (apnsToken != null) {
      DeviceStorage.shared.storeApnsToken(fromDeviceId, apnsToken);
    }
    DeviceStorage.shared.setLastConnectedClient(fromDeviceId);
    DeviceStorage.shared.setLastConnectedAt(DateTime.now());

    // TURN servers the phone fetched for this session. The message is signed
    // by a paired client; the list is still checked before WebRTC sees it.
    final clientIceServers = parseIceServers(data[kFieldIceServers]);
    final tunnel = data[kFieldTunnel];
    final tunnelEnabled = tunnel is int && tunnel >= kTunnelVersion;
    hlog(
      'Client $fromDeviceId preview tunnel: ${tunnelEnabled ? 'yes' : 'no'}',
      source: 'RemoteSession',
    );

    final generation = _beginSessionGeneration(fromDeviceId);

    // If this client already has a session, clean it up first (reconnect case)
    if (_sessions.containsKey(fromDeviceId)) {
      hlog(
        'Reconnect from $fromDeviceId, resetting session',
        source: 'RemoteSession',
      );
      await _cleanupSession(fromDeviceId);
      if (!_isCurrentSessionGeneration(fromDeviceId, generation)) {
        hlog(
          'Connect request for $fromDeviceId became stale during cleanup',
          source: 'RemoteSession',
        );
        return;
      }
    }

    // Send connect_ack immediately
    _signalingService.sendConnectAck(fromDeviceId);

    // Start the session
    await _startClientSession(
      fromDeviceId,
      generation,
      clientIceServers: clientIceServers,
      tunnelEnabled: tunnelEnabled,
      clipboardEnabled:
          data[kFieldClipboard] is int &&
          data[kFieldClipboard] == kClipboardVersion,
    );
  }

  @override
  void onPingRequest(String fromDeviceId) {
    if (_isShuttingDown) return;
    hlog('Ping from: $fromDeviceId', source: 'RemoteSession');
    _signalingService.sendPong(fromDeviceId);
  }

  @override
  void onDisconnectRequest(String fromDeviceId) async {
    if (_isShuttingDown) return;
    hlog('Disconnect from: $fromDeviceId', source: 'RemoteSession');
    await _retireDevice(fromDeviceId);
  }

  /// Ends the device's pending setup and session, whatever stage it reached,
  /// and releases capture if no other client still needs it.
  Future<void> _retireDevice(String deviceId) async {
    _cancelSetupDeadline(deviceId);
    final cancelledSetup = _sessionGenerations.remove(deviceId) != null;
    if (cancelledSetup) unawaited(_syncCaptureDemand());
    if (!_sessions.containsKey(deviceId)) {
      hlog(
        cancelledSetup
            ? 'Cancelled session setup for $deviceId'
            : 'Ignoring disconnect from unknown device',
        source: 'RemoteSession',
      );
      if (cancelledSetup) await _stopScreenCaptureIfUnused();
      return;
    }

    await _cleanupSession(deviceId);
    notifyListeners();
  }

  @override
  void onWebRTCAnswer(String sdp, {String? fromDeviceId}) {
    if (_isShuttingDown) return;
    final deviceId = fromDeviceId ?? _signalingService.connectedDeviceId;
    if (deviceId == null) {
      hlog('WebRTC answer with no device context', source: 'RemoteSession');
      return;
    }

    final session = _sessions[deviceId];
    if (session == null) {
      hlog(
        'WebRTC answer for unknown session: $deviceId',
        source: 'RemoteSession',
      );
      return;
    }

    session.setRemoteAnswer(sdp);
  }

  @override
  void onICECandidate(
    String candidate,
    String? sdpMid,
    int sdpMLineIndex, {
    String? fromDeviceId,
  }) {
    if (_isShuttingDown) return;
    final deviceId = fromDeviceId ?? _signalingService.connectedDeviceId;
    if (deviceId == null) {
      hlog('ICE candidate with no device context', source: 'RemoteSession');
      return;
    }

    final session = _sessions[deviceId];
    if (session == null) {
      hlog(
        'ICE candidate for unknown session: $deviceId',
        source: 'RemoteSession',
      );
      return;
    }

    session.addIceCandidate(candidate, sdpMid, sdpMLineIndex);
  }

  @override
  void onRenegotiationRequest({String? fromDeviceId}) {
    if (_isShuttingDown) return;
    final deviceId = fromDeviceId ?? _signalingService.connectedDeviceId;
    if (deviceId == null) return;

    final session = _sessions[deviceId];
    session?.createOffer(iceRestart: true);
  }

  // MARK: - ClientSessionDelegate

  @override
  void onSessionOffer(String deviceId, RTCSessionDescription offer) {
    if (_isShuttingDown) return;
    _signalingService.sendWebRTCOffer(
      offer.sdp!,
      to: deviceId,
      iceServers:
          _sessions[deviceId]?.iceServers ?? ClientSession.hostIceServers,
    );
  }

  @override
  void onSessionIceCandidate(String deviceId, RTCIceCandidate candidate) {
    if (_isShuttingDown) return;
    _signalingService.sendICECandidate(
      candidate.candidate!,
      candidate.sdpMid,
      candidate.sdpMLineIndex!,
      to: deviceId,
    );
  }

  @override
  void onSessionStateChanged(
    String deviceId,
    int generation,
    RTCPeerConnectionState state,
  ) {
    if (_isShuttingDown) return;
    // A reconnect replaces the device's session under the same key; a state
    // event from the torn-down predecessor must not drive cleanup of its
    // replacement.
    final session = _sessions[deviceId];
    if (session == null || session.generation != generation) {
      hlog(
        '[$deviceId] Ignoring state from superseded session: $state',
        source: 'RemoteSession',
      );
      return;
    }

    hlog('[$deviceId] WebRTC state: $state', source: 'RemoteSession');
    _syncAutoLockPrevention();
    unawaited(_syncCaptureDemand());

    if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
      _cancelSetupDeadline(deviceId);
      _updateNativeState();
      notifyListeners();
    } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
        state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
        state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
      // Session disconnected - clean it up
      _clearSessionGeneration(deviceId, generation);
      _cleanupSession(deviceId);
      _updateNativeState();
      notifyListeners();
    }
  }

  @override
  void onSessionDataChannelOpen(String deviceId) {
    if (_isShuttingDown) return;
    hlog('[$deviceId] Data channel open', source: 'RemoteSession');

    // Track first session start time
    _firstSessionStartTime ??= DateTime.now();

    _checkAccessibilityPermissions();

    // Start window and cursor monitoring if not already running
    if (WindowManagerService.shared.sendDataChannelMessage == null) {
      WindowManagerService.shared.sendDataChannelMessage = (message) {
        _broadcastDataChannelMessage(jsonEncode(message));
      };
      WindowManagerService.shared.startMonitoring();
    }

    if (CursorService.shared.onCursorChanged == null) {
      _startCursorMonitoring();
    }

    // Send window list to new client
    WindowManagerService.shared.broadcastWindowList();
  }

  @override
  void onSessionChunkedChannelOpen(String deviceId, int generation) {
    if (_isShuttingDown) return;
    hlog('[$deviceId] Chunked data channel open', source: 'RemoteSession');
    final session = _sessions[deviceId];
    if (session == null ||
        generation != session.generation ||
        !_isCurrentSessionGeneration(deviceId, generation)) {
      return;
    }
    _clipboards[session]?.announce();
    if (!session.tunnelEnabled) return;
    _previewControls.remove(deviceId)?.dispose();
    final control = PreviewControl(
      deviceId: deviceId,
      send: session.sendChunkedMessage,
    );
    _previewControls[deviceId] = control;
    control.sendList();
  }

  @override
  void onSessionTunnelStream(
    String deviceId,
    int generation,
    TunnelStream stream,
  ) {
    final session = _sessions[deviceId];
    if (_isShuttingDown ||
        session == null ||
        session.generation != generation ||
        !_isCurrentSessionGeneration(deviceId, generation) ||
        !session.tunnelEnabled) {
      stream.reset();
      return;
    }
    if (stream.openPayload.isEmpty) {
      _previewProxy.handle(stream);
    } else if (_clipboards[session] case final control?) {
      control.accept(stream);
    } else {
      stream.reset();
    }
  }

  /// Where a relative file link from terminal [sid] is resolved.
  static Future<String?> _terminalWorkingDirectory(int? sid) async {
    final session = sid == null
        ? TerminalSessionManager.shared.activeSession
        : TerminalSessionManager.shared.sessionBySid(sid);
    if (session == null) return null;
    return session.cwd ?? await session.processWorkingDirectory();
  }

  @override
  void onSessionDataChannelMessage(String deviceId, String message) {
    if (_isShuttingDown) return;
    final decoded = WireMessageCodec.tryDecode(message);
    if (decoded == null ||
        decoded.typeStartsWith('clip_') ||
        (decoded.type == kInputPasteCurrent &&
            !_clipboards.containsKey(_sessions[deviceId])) ||
        decoded.type == kDataChannelPing ||
        decoded.type == kDataChannelPong) {
      return;
    }
    _handleMessage(deviceId, message);
  }

  @override
  void onSessionChunkedChannelMessage(
    String deviceId,
    int generation,
    String message,
  ) {
    if (_isShuttingDown) return;
    final session = _sessions[deviceId];
    if (session == null ||
        session.generation != generation ||
        !_isCurrentSessionGeneration(deviceId, generation)) {
      return;
    }

    final decoded = WireMessageCodec.tryDecode(message);
    if (decoded == null) return;
    if (decoded.type == kDataChannelPing) {
      final probeId = parseDataChannelProbeId(decoded.data);
      if (probeId != null) {
        // No awaits or dispatch: reply on this peer's chunked data channel,
        // independent of terminal attachment, GUI work, or capture recovery.
        session.sendChunkedMessage(
          jsonEncode({
            kFieldType: kDataChannelPong,
            'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
            kFieldData: {
              kFieldProbeId: probeId,
              if (isDiagnosticProbe(probeId)) ...session.diagnosticReply,
            },
          }),
        );
        if (isDiagnosticProbe(probeId) && decoded.data['rates'] is Map) {
          unawaited(session.sampleDiagnostics(decoded.data));
        }
      }
      return;
    }
    if (decoded.typeStartsWith('clip_')) {
      _clipboards[session]?.handle(decoded.type, decoded.data);
      return;
    }
    if (decoded.type == kDataChannelPong ||
        decoded.type == kInputPasteCurrent) {
      return;
    }
    _handleMessage(deviceId, message);
  }

  @override
  void onSessionTerminalChannelOpen(String deviceId) {
    if (_isShuttingDown) return;
    hlog('[$deviceId] Terminal channel open', source: 'RemoteSession');
    final session = _sessions[deviceId];
    if (session == null) return;
    final bridge = TerminalBridge(
      sendControl: session.sendChunkedMessage,
      sendTerminalFrame: session.sendTerminalBytes,
      deviceId: deviceId,
    );
    _terminalBridges[deviceId] = bridge;
    // Push the session list with offsets. The phone will request attachment
    // via terminal_attach; no bytes flow until then.
    bridge.notifySessions();
  }

  @override
  void onSessionTerminalChannelMessage(String deviceId, Uint8List data) {
    if (_isShuttingDown) return;
    _terminalBridges[deviceId]?.onTerminalBytes(data);
  }

  // MARK: - Session Management

  int _beginSessionGeneration(String deviceId) {
    final generation = ++_nextSessionGeneration;
    _sessionGenerations[deviceId] = generation;
    _armSetupDeadline(deviceId, generation);
    return generation;
  }

  void _armSetupDeadline(String deviceId, int generation) {
    _setupDeadlines.remove(deviceId)?.cancel();
    _setupDeadlines[deviceId] = Timer(_setupTimeout, () {
      // A stale timer must never retire a replacement attempt.
      if (_isShuttingDown ||
          !_isCurrentSessionGeneration(deviceId, generation)) {
        return;
      }
      _setupDeadlines.remove(deviceId);
      final session = _sessions[deviceId];
      if (session != null &&
          session.generation == generation &&
          session.isConnected) {
        return;
      }
      final state = session?.generation == generation
          ? session!.connectionState
          : 'no session';
      hlog(
        'Session setup for $deviceId did not connect within '
        '$_setupTimeout (state: $state), retiring',
        source: 'RemoteSession',
      );
      unawaited(_retireDevice(deviceId));
    });
  }

  void _cancelSetupDeadline(String deviceId) {
    _setupDeadlines.remove(deviceId)?.cancel();
  }

  bool _isCurrentSessionGeneration(String deviceId, int generation) {
    return _sessionGenerations[deviceId] == generation;
  }

  void _clearSessionGeneration(String deviceId, int generation) {
    if (_isCurrentSessionGeneration(deviceId, generation)) {
      _sessionGenerations.remove(deviceId);
      _cancelSetupDeadline(deviceId);
      unawaited(_syncCaptureDemand());
    }
  }

  Future<void> _startClientSession(
    String deviceId,
    int generation, {
    List<Map<String, dynamic>> clientIceServers = const [],
    bool tunnelEnabled = false,
    bool clipboardEnabled = false,
  }) async {
    try {
      await _performStartClientSession(
        deviceId,
        generation,
        clientIceServers: clientIceServers,
        tunnelEnabled: tunnelEnabled,
        clipboardEnabled: clipboardEnabled,
      );
    } finally {
      // Failed or cancelled setup must not leave an otherwise-unused capture
      // alive. Successful setup remains represented in both demand maps.
      _syncAutoLockPrevention();
      await _syncCaptureDemand();
      await _stopScreenCaptureIfUnused();
    }
  }

  Future<void> _performStartClientSession(
    String deviceId,
    int generation, {
    required List<Map<String, dynamic>> clientIceServers,
    required bool tunnelEnabled,
    required bool clipboardEnabled,
  }) async {
    if (_isShuttingDown) return;

    // Publish demand before track registration, including on a fast reconnect.
    await _syncCaptureDemand();
    if (_isShuttingDown || !_isCurrentSessionGeneration(deviceId, generation)) {
      return;
    }
    final capture = await _screenCapture.ensureStarted();
    if (capture == null || _isShuttingDown) {
      hlog(
        'Failed to start screen capture for $deviceId',
        source: 'RemoteSession',
      );
      _clearSessionGeneration(deviceId, generation);
      return;
    }

    // Check if this device's setup became stale.
    if (!_isCurrentSessionGeneration(deviceId, generation)) {
      hlog('Session setup for $deviceId became stale', source: 'RemoteSession');
      return;
    }

    // Create the client session
    final session = _clientSessionFactory(
      deviceId: deviceId,
      generation: generation,
      delegate: this,
      clientIceServers: clientIceServers,
      tunnelEnabled: tunnelEnabled,
    );

    // Store session BEFORE initialize so onSessionChunkedChannelOpen can find it
    _sessions[deviceId] = session;
    final board = _clipboardBoard;
    if (clipboardEnabled && board != null) {
      _clipboards[session] = ClipboardControl(
        board: board,
        pasteCurrent: HostClipboard.supported,
        isCurrent: () =>
            !_isShuttingDown &&
            identical(_sessions[deviceId], session) &&
            _isCurrentSessionGeneration(deviceId, generation),
        tunnelOpen: () => session.tunnelOpen,
        send: (type, data) => session.sendChunkedMessage(
          jsonEncode({
            kFieldType: type,
            'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
            kFieldData: data,
          }),
        ),
      );
    }

    final initialized = await session.initialize(
      capture.videoTrack,
      capture.mediaStream,
      audioTrack: capture.audioTrack,
    );
    // Shutdown owns the session once it appears in _sessions. Avoid a second
    // close when initialization resumes after the shutdown snapshot.
    if (_isShuttingDown) return;

    if (!initialized) {
      hlog(
        'Failed to initialize session for $deviceId',
        source: 'RemoteSession',
      );
      // Remove only our own entry: a concurrent connect may already have
      // replaced it with a newer session under the same key.
      if (identical(_sessions[deviceId], session)) {
        _sessions.remove(deviceId);
      }
      _clearSessionGeneration(deviceId, generation);
      // The setup finally block must release unused tracks even if close hangs.
      unawaited(_closeClientSession(session));
      return;
    }

    if (!_isCurrentSessionGeneration(deviceId, generation) ||
        !identical(_sessions[deviceId], session)) {
      if (identical(_sessions[deviceId], session)) {
        _sessions.remove(deviceId);
      }
      unawaited(_closeClientSession(session));
      return;
    }
    _updateNativeState();
    notifyListeners();

    // Small delay before creating offer
    await Future.delayed(_offerDelay);
    if (_isShuttingDown) return;

    if (!_isCurrentSessionGeneration(deviceId, generation) ||
        !identical(_sessions[deviceId], session)) {
      if (identical(_sessions[deviceId], session)) {
        _sessions.remove(deviceId);
        unawaited(_closeClientSession(session));
      }
      return;
    }

    await session.createOffer();
  }

  Future<void> _closeClientSession(ClientSession session) {
    _clipboards.remove(session)?.dispose();
    _videoPaused.remove(session);
    final existing = _sessionClosures[session];
    if (existing != null) return existing;

    late final Future<void> close;
    close = _runCleanupStep('client session', session.close).whenComplete(() {
      if (identical(_sessionClosures[session], close)) {
        _sessionClosures.remove(session);
      }
    });
    _sessionClosures[session] = close;
    return close;
  }

  Future<void> _stopScreenCaptureIfUnused() async {
    if (_isShuttingDown ||
        _sessions.isNotEmpty ||
        _sessionGenerations.isNotEmpty) {
      return;
    }
    await _screenCapture.stop();
  }

  Future<void> _cleanupSession(String deviceId) async {
    final session = _sessions.remove(deviceId);
    if (session == null) return;
    // Release idle deferral and video demand before slow peer/terminal teardown.
    _videoPaused.remove(session);
    _syncAutoLockPrevention();
    unawaited(_syncCaptureDemand());

    hlog('Cleaning up session for $deviceId', source: 'RemoteSession');

    // Dispose terminal bridge for this client (sessions live on in the manager)
    _terminalBridges.remove(deviceId)?.dispose();
    _previewControls.remove(deviceId)?.dispose();

    // Native peer teardown can stall. Release unused tracks independently,
    // but still wait for the old peer before replacing it on reconnect.
    final close = _closeClientSession(session);
    final stop = _stopScreenCaptureIfUnused();

    // If no more sessions, stop per-session monitoring. Capture remains alive
    // if another client setup is still pending.
    if (_sessions.isEmpty) {
      if (_firstSessionStartTime != null) {
        final duration = DateTime.now().difference(_firstSessionStartTime!);
        hlog(
          'All sessions ended after ${_formatDuration(duration)}',
          source: 'RemoteSession',
        );
        _firstSessionStartTime = null;
      }

      CursorService.shared.onCursorChanged = null;
      unawaited(CursorService.shared.stopMonitoring());
      WindowManagerService.shared.stopMonitoring();
      WindowManagerService.shared.sendDataChannelMessage = null;
    }

    _updateNativeState();
    await Future.wait([stop, close]);
  }

  // MARK: - Message Broadcasting

  void _broadcastDataChannelMessage(String message) {
    if (_isShuttingDown) return;
    for (final session in _sessions.values) {
      if (session.hasDataChannel) {
        session.sendDataChannelMessage(message);
      }
    }
  }

  // MARK: - Helpers

  Future<void> _syncCaptureDemand() {
    // Pending peers share negotiated tracks, never the right to start SCK.
    var demand = CaptureDemand.idle;
    if (!_isShuttingDown) {
      for (final session in _sessions.values) {
        if (!session.isConnected) continue;
        if (_videoPaused[session] != true) {
          demand = CaptureDemand.video;
          break;
        }
        demand = CaptureDemand.audioOnly;
      }
    }
    if (demand == _requestedDemand && !_captureDemandNeedsRetry) {
      return _captureDemandUpdate;
    }
    _requestedDemand = demand;
    _captureDemandNeedsRetry = false;
    _captureDemandUpdate = _captureDemandUpdate.then((_) async {
      // Coalesce queued transitions, but serialize any native call in flight.
      if (demand != _requestedDemand) return;
      var succeeded = false;
      try {
        succeeded = await _setCaptureDemand(demand);
      } catch (error) {
        hlog('Capture demand update failed: $error', source: 'RemoteSession');
      }
      if (demand == _requestedDemand) {
        // Retry on the next demand event; never spin on an unavailable backend.
        _captureDemandNeedsRetry = !succeeded;
      }
    });
    return _captureDemandUpdate;
  }

  void _syncAutoLockPrevention() {
    final enabled =
        !_isShuttingDown && _preventAutoLockEnabled.value && isStreaming;
    if (enabled == _autoLockRequested && !_autoLockNeedsRetry) return;
    _autoLockRequested = enabled;
    _autoLockNeedsRetry = false;
    _autoLockUpdate = _autoLockUpdate.then((_) async {
      // Drop an enable that lost its demand while another call was pending.
      // Always perform disables, including after a failed/throwing enable.
      if (enabled && !_autoLockRequested) return;
      var succeeded = false;
      try {
        succeeded = await _setPreventAutoLock(enabled);
        if (!succeeded) {
          hlog(
            'Failed to ${enabled ? 'enable' : 'disable'} automatic lock prevention',
            source: 'RemoteSession',
          );
        }
      } catch (error) {
        hlog(
          'Automatic lock prevention failed: $error',
          source: 'RemoteSession',
        );
      }
      // Retry on the next session/preference event, without a busy retry loop.
      if (enabled == _autoLockRequested) _autoLockNeedsRetry = !succeeded;
    });
  }

  void _updateNativeState() {
    if (_isShuttingDown) return;
    _syncAutoLockPrevention();
    final pairedClients = DeviceStorage.shared.getPairedClients();
    final streaming = isStreaming;
    final clientCount = connectedClientCount;

    AppHostService.shared.updateState(
      isConnectedToServer:
          _signalingService.connectionState ==
          SignalingConnectionState.connected,
      isStreaming: streaming,
      connectedClientCount: clientCount,
      pairedDeviceCount: pairedClients.length,
      pairedDeviceNames: pairedClients
          .map((c) => c.deviceName ?? 'iOS Device')
          .toList(),
      statusMessage: streaming
          ? (clientCount > 1 ? 'Streaming ($clientCount)' : 'Streaming')
          : 'Waiting',
    );
  }

  String _formatDuration(Duration d) {
    if (d.inHours > 0) {
      return '${d.inHours}h ${d.inMinutes.remainder(60)}m';
    } else if (d.inMinutes > 0) {
      return '${d.inMinutes}m ${d.inSeconds.remainder(60)}s';
    } else {
      return '${d.inSeconds}s';
    }
  }

  void _startCursorMonitoring() {
    CursorService.shared.onCursorChanged = (cursorData) {
      if (_isShuttingDown) return;
      final message = jsonEncode({
        'type': kControlCursorImage,
        'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        'data': cursorData,
      });
      _broadcastDataChannelMessage(message);
    };
    CursorService.shared.startMonitoring();
  }

  Future<void> _checkAccessibilityPermissions() async {
    final hasAccess = await PermissionsService.shared.checkAccessibility();
    if (!hasAccess) {
      await PermissionsService.shared.requestAccessibility();
    }
  }

  Future<void> _handleMessage(String fromDeviceId, String message) async {
    if (_isShuttingDown) return;
    // Capture identity before any await, never redirect queued GUI commands
    // to a replacement session using the same device ID.
    final origin = _sessions[fromDeviceId];

    // Terminal-native control messages ride the chunked data channel
    if (_processTerminalControlMessage(fromDeviceId, message)) {
      return;
    }

    if (_processPreviewControlMessage(fromDeviceId, message)) return;

    // Per-session control is scoped to the sending client
    if (await _processSessionControlMessage(fromDeviceId, message)) {
      return;
    }

    if (origin == null) return;

    // Unhandled session controls all take the same await above. Enqueue here
    // to retain their arrival order without putting terminal/video recovery
    // behind GUI work. Other clients can still use the desktop concurrently.
    try {
      await _clientInputQueue.dispatch(
        fromDeviceId,
        isCurrent: () =>
            !_isShuttingDown && identical(_sessions[fromDeviceId], origin),
        handleWindow: () =>
            WindowManagerService.shared.processDataChannelMessage(message),
        handleInput: () =>
            InputService.shared.processDataChannelMessage(message),
      );
    } catch (error) {
      hlog(
        '[$fromDeviceId] GUI dispatch failed: $error',
        source: 'RemoteSession',
      );
    }
  }

  /// Handle video controls from current clients without disturbing transports.
  /// Capture refresh repairs the shared source, leaving every sender attached.
  Future<bool> _processSessionControlMessage(
    String fromDeviceId,
    String message,
  ) async {
    Object? json;
    try {
      json = jsonDecode(message);
    } on FormatException {
      return false;
    }
    if (json is! Map<String, dynamic>) return false;
    final type = json['type'];
    if (type != kControlSetVideoPaused && type != kControlRefreshVideo) {
      return false;
    }

    final session = _sessions[fromDeviceId];
    if (session == null) return true;
    if (type == kControlRefreshVideo) {
      if (!session.isConnected || _videoPaused[session] == true) return true;
      await _syncCaptureDemand();
      if (_isShuttingDown ||
          !identical(_sessions[fromDeviceId], session) ||
          !session.isConnected ||
          _videoPaused[session] == true) {
        return true;
      }
      await _wakeDisplay();
      // A pending wake must not refresh for a retired or newly tucked peer.
      if (!_isShuttingDown &&
          identical(_sessions[fromDeviceId], session) &&
          session.isConnected &&
          _videoPaused[session] != true) {
        await _refreshVideoCapture();
      }
      return true;
    }

    final data = json['data'];
    final paused = data is Map<String, dynamic> ? data['paused'] : null;
    if (paused is! bool) {
      hlog(
        '[$fromDeviceId] Malformed set_video_paused: $message',
        source: 'RemoteSession',
      );
      return true;
    }
    _videoPaused[session] = paused;
    final captureUpdate = _syncCaptureDemand();
    await session.setVideoPaused(paused);
    await captureUpdate;
    if (!paused &&
        !_isShuttingDown &&
        identical(_sessions[fromDeviceId], session) &&
        session.isConnected &&
        _videoPaused[session] == false) {
      // Capture startup wakes the display only once. It may have slept while
      // this client kept the desktop tucked; an active sender needs fresh frames.
      // Do not delay sender control on wake, so a subsequent tuck can pause it.
      await _wakeDisplay();
    }
    return true;
  }

  /// Process `preview_*` messages. Returns true if handled.
  bool _processPreviewControlMessage(String fromDeviceId, String message) {
    if (!message.contains('"preview_')) return false;
    Object? json;
    try {
      json = jsonDecode(message);
    } on FormatException {
      return false;
    }
    if (json is! Map<String, dynamic>) return false;
    final type = json[kFieldType];
    if (type is! String || !type.startsWith('preview_')) return false;
    final control = _previewControls[fromDeviceId];
    if (control == null) {
      hlog('[$fromDeviceId] $type before preview ready', source: 'Preview');
      return true;
    }
    return control.handle(json);
  }

  /// Process terminal-native control messages (`terminal_*`) from the client.
  /// Returns true if the message was handled.
  bool _processTerminalControlMessage(String fromDeviceId, String message) {
    Object? json;
    try {
      json = jsonDecode(message);
    } on FormatException {
      return false;
    }
    if (json is! Map<String, dynamic>) return false;

    final type = json['type'];
    if (type is! String || !type.startsWith('terminal_')) return false;

    final bridge = _terminalBridges[fromDeviceId];
    if (bridge != null) {
      bridge.handleControl(json);
    } else {
      hlog(
        '[$fromDeviceId] terminal_* before bridge ready: $type',
        source: 'TermBridge',
      );
    }
    return true;
  }
}
