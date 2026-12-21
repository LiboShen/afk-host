/// Decides what the desktop shell tells the OS about terminal sessions.
///
/// Three questions arrive from the native window layer — may this window
/// close, may the app quit, and how many sessions are running — and all three
/// have the same answer shape: sessions are host-owned and outlive viewers, so
/// only Quit and an explicit End Session ever stop one.
///
/// Prompts, storage, and the window itself are injected, so the rules are
/// testable without a window or a widget tree.
///
/// Which platforms ask, and which of them close by hiding, are the two facts
/// the controller cannot answer for itself; they live here as pure rules so
/// the gates that read them are testable for platforms the test host is not.
library;

import 'dart:io';

import 'device_storage.dart';
import 'terminal_session_manager.dart';

/// A user's answer to the close notice, mirroring `CloseNoticeChoice` in
/// `ui/lifecycle_prompts.dart` without making this service import the UI.
typedef CloseNoticeAnswer = ({bool proceed, bool dontShowAgain});

/// Whether this platform's native window layer asks the questions
/// [HostLifecycleController] answers, which is what makes installing the
/// handler worthwhile.
///
/// macOS asks all of them, from the menu bar and the window's close button;
/// Linux asks only about closing, from the GTK runner's delete-event. Windows
/// asks nothing yet (`TODO-0a2f1c3c`).
///
/// [operatingSystem] defaults to the running platform and is injectable so the
/// rule can be tested for platforms the test host is not.
bool nativeShellAsksLifecycleQuestions([String? operatingSystem]) =>
    _shellsThatAsk.contains(operatingSystem ?? Platform.operatingSystem);

const _shellsThatAsk = {'macos', 'linux'};

/// Whether closing the window hides it and leaves sessions running — the
/// premise the close notice exists to explain.
///
/// True where a closed window is a detached viewer: macOS keeps the app in the
/// menu bar, Linux hides the window and is reopened by launching AFK again.
/// Windows still quits on close, and will until its tray gives a hidden window
/// somewhere to be reopened from (`TODO-16d34610`).
bool closingHidesWindow([String? operatingSystem]) => _shellsThatHideOnClose
    .contains(operatingSystem ?? Platform.operatingSystem);

/// Kept apart from [_shellsThatAsk] though they agree today: Windows will ask
/// before it hides, quitting on close until its tray lands.
const _shellsThatHideOnClose = {'macos', 'linux'};

class HostLifecycleController {
  final TerminalSessionManager _manager;
  final DeviceStorage _storage;
  final Future<CloseNoticeAnswer> Function() _showCloseNotice;
  final Future<bool> Function(int sessionCount) _showQuitWarning;
  final Future<void> Function() _presentWindow;
  final Future<void> Function() _dismissWindow;
  final Future<void> Function(int count) _publishSessionCount;

  /// Guards against a second close notice stacking on the first if the window
  /// layer asks again while one is open.
  bool _closeNoticeOpen = false;

  int? _lastPublishedCount;

  HostLifecycleController({
    required TerminalSessionManager manager,
    required DeviceStorage storage,
    required Future<CloseNoticeAnswer> Function() showCloseNotice,
    required Future<bool> Function(int sessionCount) showQuitWarning,
    required Future<void> Function() presentWindow,
    required Future<void> Function() dismissWindow,
    required Future<void> Function(int count) publishSessionCount,
  }) : _manager = manager,
       _storage = storage,
       _showCloseNotice = showCloseNotice,
       _showQuitWarning = showQuitWarning,
       _presentWindow = presentWindow,
       _dismissWindow = dismissWindow,
       _publishSessionCount = publishSessionCount;

  int get _sessionCount => _manager.sessions.length;

  /// Begin mirroring the session count to the menu bar, and publish the
  /// current one so the surface is right before anything changes.
  void start() {
    _manager.addListener(_onSessionsChanged);
    _onSessionsChanged();
  }

  void stop() {
    _manager.removeListener(_onSessionsChanged);
  }

  /// The manager also notifies on title and cwd changes, which are frequent
  /// and say nothing about how many sessions exist.
  void _onSessionsChanged() {
    final count = _sessionCount;
    if (count == _lastPublishedCount) return;
    _lastPublishedCount = count;
    _publishSessionCount(count);
  }

  /// Whether the window may hide. Sessions keep running either way — the
  /// notice exists only because that is not obvious the first time.
  Future<bool> confirmWindowClose() async {
    if (_closeNoticeOpen) return false;
    if (_sessionCount == 0) return true;
    if (_storage.isTerminalCloseNoticeSuppressed) return true;

    _closeNoticeOpen = true;
    try {
      final answer = await _showCloseNotice();
      // Only a completed close records the preference: cancelling is how the
      // user says the dialog did not happen.
      if (answer.proceed && answer.dontShowAgain) {
        await _storage.setTerminalCloseNoticeSuppressed(true);
      }
      return answer.proceed;
    } finally {
      _closeNoticeOpen = false;
    }
  }

  /// Whether shutdown may proceed. Quit is the one route that ends every
  /// session, so it warns whenever there is something to lose.
  ///
  /// The warning is a dialog inside the window, which Quit is often invoked
  /// from without: the status item works while the window is hidden. So the
  /// window is brought up to ask — showing the very sessions at stake — and
  /// put back if the user cancels.
  Future<bool> confirmQuit() async {
    if (_sessionCount == 0) return true;

    await _presentWindow();
    final confirmed = await _showQuitWarning(_sessionCount);
    if (!confirmed) {
      await _dismissWindow();
    }
    return confirmed;
  }
}
