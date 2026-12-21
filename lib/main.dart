/// Flutter Host - WebRTC remote desktop host.
/// Single window app with sidebar navigation.
library;

import 'dart:async';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'services/app_host_service.dart';
import 'services/auto_update_service.dart';
import 'services/device_storage.dart';
import 'services/host_lifecycle.dart';
import 'services/log_service.dart';
import 'services/pairing_service.dart';
import 'services/permissions_service.dart';
import 'services/remote_session_manager.dart';
import 'services/terminal_session_manager.dart';
import 'theme/app_theme.dart';
import 'ui/identity_recovery_view.dart';
import 'ui/lifecycle_prompts.dart';
import 'ui/settings_view.dart';
import 'ui/onboarding_view.dart';
import 'services/terminal_service.dart';
import 'ui/terminal_view.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize logging first
  await LogService.shared.initialize();
  hlog('AFK Host starting...', source: 'Main');

  // Terminals report AFK's version to the programs running in them.
  try {
    TerminalSession.appVersion = (await PackageInfo.fromPlatform()).version;
  } catch (_) {}

  if (Platform.isWindows) {
    final data = await rootBundle.load('assets/ca/isrg-root-x1.pem');
    SecurityContext.defaultContext.setTrustedCertificatesBytes(
      data.buffer.asUint8List(),
    );
  }

  final remoteSessionManager = RemoteSessionManager();
  // Start the updater before identity so a host stuck on identity recovery can
  // still receive the release that fixes it.
  await AutoUpdateService.shared.initialize();

  try {
    await remoteSessionManager.initialize();
  } on IdentityKeyException catch (error) {
    // Never stop silently before a window exists: explain and offer recovery.
    runApp(
      IdentityRecoveryApp(
        initialError: error,
        remoteSessionManager: remoteSessionManager,
      ),
    );
    return;
  }

  runApp(AFKHostApp(remoteSessionManager: remoteSessionManager));
}

/// Shown instead of [AFKHostApp] when the host identity cannot be loaded.
/// Starts the normal app once identity loading succeeds.
class IdentityRecoveryApp extends StatefulWidget {
  const IdentityRecoveryApp({
    super.key,
    required this.initialError,
    required this.remoteSessionManager,
  });

  final IdentityKeyException initialError;
  final RemoteSessionManager remoteSessionManager;

  @override
  State<IdentityRecoveryApp> createState() => _IdentityRecoveryAppState();
}

class _IdentityRecoveryAppState extends State<IdentityRecoveryApp> {
  late IdentityKeyException _error = widget.initialError;
  bool _recovered = false;

  @override
  void initState() {
    super.initState();
    AppHostService.shared.onQuit = () async => exit(0);
    unawaited(AppHostService.shared.showMainWindow());
  }

  Future<void> _retry() async {
    try {
      await widget.remoteSessionManager.initialize();
      if (mounted) setState(() => _recovered = true);
    } on IdentityKeyException catch (error) {
      if (mounted) setState(() => _error = error);
    }
  }

  Future<void> _reset() async {
    try {
      await DeviceStorage.shared.resetIdentity();
    } on IdentityKeyException catch (error) {
      if (mounted) setState(() => _error = error);
      return;
    }
    await _retry();
  }

  void _openLog() {
    final path = LogService.shared.logFilePath;
    if (path != null) unawaited(launchUrl(Uri.file(path)));
  }

  @override
  Widget build(BuildContext context) {
    if (_recovered) {
      AppHostService.shared.onQuit = null;
      return AFKHostApp(remoteSessionManager: widget.remoteSessionManager);
    }
    return MaterialApp(
      title: 'AFK Host',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark,
      home: Scaffold(
        body: IdentityRecoveryView(
          error: _error,
          pairedPhoneCount: DeviceStorage.shared.getPairedClients().length,
          onRetry: _retry,
          onReset: _reset,
          onQuit: () => exit(0),
          onOpenLog: LogService.shared.logFilePath == null ? null : _openLog,
        ),
      ),
    );
  }
}

class AFKHostApp extends StatelessWidget {
  final RemoteSessionManager remoteSessionManager;

  const AFKHostApp({super.key, required this.remoteSessionManager});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AFK Host',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark,
      home: AppRoot(remoteSessionManager: remoteSessionManager),
    );
  }
}

class AppRoot extends StatefulWidget {
  final RemoteSessionManager remoteSessionManager;

  const AppRoot({super.key, required this.remoteSessionManager});

  @override
  State<AppRoot> createState() => _AppRootState();
}

class _AppRootState extends State<AppRoot> with WidgetsBindingObserver {
  bool _showOnboarding = false;
  bool _isLoading = true;
  int _onboardingStep = 0; // 0 = permissions, 1 = pairing

  /// Which destination the window shell is showing. Settings lives inside the
  /// terminal window rather than replacing it, so the menu bar only has to
  /// flip this rather than swap the window's whole contents.
  ///
  /// Starts on Settings so that launching the host — which mounts the shell
  /// behind a hidden window — does not start a login shell nobody asked for.
  /// Every route that shows the window sets this explicitly first, so the
  /// initial value is never what the user sees.
  final _settingsOpen = ValueNotifier<bool>(true);
  final _pairingService = PairingService();
  final _appHostService = AppHostService.shared;
  final _permissionsService = PermissionsService.shared;
  late final HostLifecycleController _lifecycle;
  Future<void>? _shutdownFuture;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lifecycle = HostLifecycleController(
      manager: TerminalSessionManager.shared,
      storage: DeviceStorage.shared,
      showCloseNotice: _askAboutClosing,
      showQuitWarning: _askAboutQuitting,
      presentWindow: _appHostService.showWindowForPrompt,
      dismissWindow: _appHostService.restoreWindowAfterPrompt,
      publishSessionCount: _appHostService.updateTerminalSessionCount,
    );
    _lifecycle.start();
    _checkOnboarding();
    _setupAppHostCallbacks();
  }

  /// The lifecycle prompts need a navigator, which this element has and the
  /// controller deliberately does not. A shell that has gone away answers the
  /// way the window layer behaved before there were prompts at all.
  Future<CloseNoticeAnswer> _askAboutClosing() async {
    if (!mounted) return (proceed: true, dontShowAgain: false);
    return showCloseWindowNotice(context);
  }

  Future<bool> _askAboutQuitting(int sessionCount) async {
    if (!mounted) return true;
    return showQuitWarning(context, sessionCount: sessionCount);
  }

  void _switchToSettings() {
    _settingsOpen.value = true;
  }

  void _switchToTerminal() {
    // Open Terminal starts the default login shell when nothing is running
    // (design doc §Open Terminal). Doing it here rather than when the shell
    // widget mounts is what keeps an unopened host from spawning one.
    final manager = TerminalSessionManager.shared;
    if (manager.activeSession == null) {
      manager.createSession(rows: 24, cols: 80);
    }
    _settingsOpen.value = false;
  }

  Future<void> _shutdown() {
    final existing = _shutdownFuture;
    if (existing != null) return existing;

    final shutdown = _performShutdown();
    _shutdownFuture = shutdown;
    return shutdown;
  }

  Future<void> _performShutdown() async {
    await widget.remoteSessionManager.shutdown();
    TerminalSessionManager.shared.disposeAll();
  }

  @override
  void dispose() {
    _appHostService.onShowPairing = null;
    _appHostService.onShowSettings = null;
    _appHostService.onShowTerminal = null;
    _appHostService.onConfirmWindowClose = null;
    _appHostService.onConfirmQuit = null;
    _appHostService.onQuit = null;
    _lifecycle.stop();
    unawaited(_shutdown());
    widget.remoteSessionManager.dispose();
    _settingsOpen.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Re-check onboarding when app comes to foreground
    if (state == AppLifecycleState.resumed) {
      _checkOnboarding();
    }
  }

  Future<void> _checkOnboarding() async {
    // Check permissions first
    final hasPermissions = await _permissionsService.hasAllPermissions();
    final hasPaired = DeviceStorage.shared.hasPairedClients;

    if (!mounted) return;

    final needsOnboarding = !hasPermissions || !hasPaired;

    setState(() {
      _isLoading = false;
      if (!hasPermissions) {
        // Need permissions - show permissions step
        _showOnboarding = true;
        _onboardingStep = 0;
      } else if (!hasPaired) {
        // Have permissions but no paired devices - show pairing step
        _showOnboarding = true;
        _onboardingStep = 1;
      } else {
        // All good - skip onboarding
        _showOnboarding = false;
      }
    });

    // Show the main window if onboarding is needed
    if (needsOnboarding) {
      await _appHostService.showMainWindow();
    }
  }

  void _setupAppHostCallbacks() {
    // Close and Quit ask before they act; only `quit` actually tears down.
    // Linux asks only the close question today: an answer nobody asks for
    // costs nothing, and its SIGTERM route will want the other two.
    if (nativeShellAsksLifecycleQuestions()) {
      _appHostService.onConfirmWindowClose = _lifecycle.confirmWindowClose;
      _appHostService.onConfirmQuit = _lifecycle.confirmQuit;
      _appHostService.onQuit = _shutdown;
    }

    // Everything below addresses the menu bar, which only macOS has.
    if (!Platform.isMacOS) return;

    // Re-check onboarding when window is shown from menu bar
    _appHostService.onShowPairing = _showPairing;
    _appHostService.onShowSettings = _switchToSettings;
    _appHostService.onShowTerminal = _switchToTerminal;
  }

  /// Pairing lives in Settings › General, so the menu bar's `Pair New Device…`
  /// opens Settings unless onboarding is still owed.
  void _showPairing() {
    _switchToSettings();
    _checkOnboarding();
  }

  void _completeOnboarding() {
    setState(() => _showOnboarding = false);
    // Reconnect signaling after pairing
    widget.remoteSessionManager.reconnect();
  }

  void _onPairingSuccess() {
    setState(() {});
    // Reconnect signaling after new pairing
    widget.remoteSessionManager.reconnect();

    final result = _pairingService.result;
    if (result != null) {
      _appHostService.notifyPairingComplete(
        deviceName: result.deviceName ?? 'iOS Device',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    if (_showOnboarding) {
      return Scaffold(
        body: Center(
          child: _onboardingStep == 0
              ? PermissionsOnboardingView(onComplete: _onPermissionsComplete)
              : PairingOnboardingView(
                  pairingService: _pairingService,
                  onComplete: _completeOnboarding,
                  onSkip: _completeOnboarding,
                ),
        ),
      );
    }

    return Scaffold(
      body: HostTerminalView(
        settingsOpen: _settingsOpen,
        settingsBuilder: (_) => SettingsView(
          pairingService: _pairingService,
          onPairingSuccess: _onPairingSuccess,
        ),
      ),
    );
  }

  void _onPermissionsComplete() {
    // After permissions, check if we need pairing
    final hasPaired = DeviceStorage.shared.hasPairedClients;
    if (hasPaired) {
      _completeOnboarding();
    } else {
      setState(() => _onboardingStep = 1);
    }
  }
}
