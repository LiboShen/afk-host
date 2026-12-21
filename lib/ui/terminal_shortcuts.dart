/// Keyboard shortcuts for the host terminal window: session management, and
/// the macOS line-editing chords the PTY cannot receive on its own.
///
/// Declares the intents the desktop terminal binds — new session, sidebar
/// toggle, next/previous session — and their platform-adaptive activators.
///
/// The session map is installed in two places. On flterm's
/// `TerminalView.shortcuts` it joins the emulator's own shortcut scope, which
/// sits *below* the focus node that forwards keys to the PTY, so a bound chord
/// is claimed before the shell ever sees it. On an ancestor `Shortcuts` it
/// covers the case where focus is in the sidebar instead. Actions resolve from
/// the focused node upward, so one `Actions` above both surfaces serves both
/// paths.
///
/// The line-editing map goes on the grid alone — see
/// [terminalLineEditingShortcuts].
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Create a session and select it on the desktop.
class NewTerminalIntent extends Intent {
  const NewTerminalIntent();
}

/// Collapse or expand the session sidebar.
class ToggleSidebarIntent extends Intent {
  const ToggleSidebarIntent();
}

/// Select the session after the active one, wrapping around.
class NextSessionIntent extends Intent {
  const NextSessionIntent();
}

/// Select the session before the active one, wrapping around.
class PreviousSessionIntent extends Intent {
  const PreviousSessionIntent();
}

/// Show Settings in the window's main pane.
class OpenSettingsIntent extends Intent {
  const OpenSettingsIntent();
}

/// Move the cursor to the start of the current line.
class LineStartIntent extends Intent {
  const LineStartIntent();
}

/// Move the cursor to the end of the current line.
class LineEndIntent extends Intent {
  const LineEndIntent();
}

/// Delete from the cursor back to the start of the current line.
class DeleteToLineStartIntent extends Intent {
  const DeleteToLineStartIntent();
}

/// Platform-adaptive bindings for the session-management intents.
///
/// macOS follows terminal and editor convention: ⌘T for a new session, ⌘B to
/// toggle the sidebar as the editors this sits beside do, and ⌘⇧[ / ⌘⇧] to
/// walk sessions, as Terminal.app and Safari do for tabs. Each intent has one
/// binding — a second chord for the same action is a thing to discover and
/// keep working, not a convenience.
///
/// Elsewhere the chords take Ctrl+Shift, the modifier terminals reserve for
/// application commands. Plain Ctrl+B is deliberately avoided: it is the tmux
/// prefix and readline's backward-char.
///
/// Settings takes the platform's universal preferences chord — ⌘, on macOS,
/// Ctrl+, elsewhere. It is plain Ctrl rather than Ctrl+Shift because comma
/// produces no control character, so there is nothing in the PTY to protect.
///
/// Each bracket chord is bound twice, to `bracketLeft`/`bracketRight` and to
/// `braceLeft`/`braceRight`. A platform may report a shifted bracket under
/// either logical key — macOS derives it from the shifted character, so ⌘⇧]
/// arrives as `}` — and a single binding would silently stop matching.
Map<ShortcutActivator, Intent> terminalSessionShortcuts([
  TargetPlatform? platform,
]) {
  return switch (platform ?? defaultTargetPlatform) {
    TargetPlatform.macOS || TargetPlatform.iOS => const {
      SingleActivator(LogicalKeyboardKey.keyT, meta: true): NewTerminalIntent(),
      SingleActivator(LogicalKeyboardKey.keyB, meta: true):
          ToggleSidebarIntent(),
      SingleActivator(LogicalKeyboardKey.bracketRight, meta: true, shift: true):
          NextSessionIntent(),
      SingleActivator(LogicalKeyboardKey.braceRight, meta: true, shift: true):
          NextSessionIntent(),
      SingleActivator(LogicalKeyboardKey.bracketLeft, meta: true, shift: true):
          PreviousSessionIntent(),
      SingleActivator(LogicalKeyboardKey.braceLeft, meta: true, shift: true):
          PreviousSessionIntent(),
      SingleActivator(LogicalKeyboardKey.comma, meta: true):
          OpenSettingsIntent(),
    },
    _ => const {
      SingleActivator(LogicalKeyboardKey.keyT, control: true, shift: true):
          NewTerminalIntent(),
      SingleActivator(LogicalKeyboardKey.keyB, control: true, shift: true):
          ToggleSidebarIntent(),
      SingleActivator(
        LogicalKeyboardKey.bracketRight,
        control: true,
        shift: true,
      ): NextSessionIntent(),
      SingleActivator(
        LogicalKeyboardKey.braceRight,
        control: true,
        shift: true,
      ): NextSessionIntent(),
      SingleActivator(
        LogicalKeyboardKey.bracketLeft,
        control: true,
        shift: true,
      ): PreviousSessionIntent(),
      SingleActivator(LogicalKeyboardKey.braceLeft, control: true, shift: true):
          PreviousSessionIntent(),
      SingleActivator(LogicalKeyboardKey.comma, control: true):
          OpenSettingsIntent(),
    },
  };
}

/// macOS line-editing chords, bound on the terminal grid only.
///
/// Command is not a terminal modifier: the PTY carries bytes, and neither the
/// legacy xterm encoding nor an un-negotiated Kitty keyboard protocol has a
/// way to say "Command". A terminal that wants ⌘← to do anything has to say
/// what it means, so every terminal writes these down by hand. Ghostty ships
/// `super+arrow_left=text:\x01`, `super+arrow_right=text:\x05`, and
/// `super+backspace=text:\x15`; iTerm2's Natural Text Editing preset sends the
/// same three bytes. flterm binds only ⌘C/⌘V/⌘A/⌘K and leaves the rest to its
/// embedder, so without this map the chords reach the emulator, encode to
/// nothing, and die unhandled.
///
/// Bound only on the grid, never on the ancestor `Shortcuts`: these produce
/// PTY input, and input must not reach a session while the user is reaching
/// for a sidebar control.
///
/// Empty off macOS. Elsewhere Home/End are real keys the encoder already
/// handles, and Ctrl+U reaches the PTY unaided.
Map<ShortcutActivator, Intent> terminalLineEditingShortcuts([
  TargetPlatform? platform,
]) {
  return switch (platform ?? defaultTargetPlatform) {
    TargetPlatform.macOS || TargetPlatform.iOS => const {
      SingleActivator(LogicalKeyboardKey.arrowLeft, meta: true):
          LineStartIntent(),
      SingleActivator(LogicalKeyboardKey.arrowRight, meta: true):
          LineEndIntent(),
      SingleActivator(LogicalKeyboardKey.backspace, meta: true):
          DeleteToLineStartIntent(),
    },
    _ => const {},
  };
}

/// Human-readable accelerator for [ToggleSidebarIntent], for tooltips.
String get toggleSidebarHint => switch (defaultTargetPlatform) {
  TargetPlatform.macOS || TargetPlatform.iOS => '⌘B',
  _ => 'Ctrl+Shift+B',
};

/// Human-readable accelerator for [NewTerminalIntent], for tooltips.
String get newTerminalHint => switch (defaultTargetPlatform) {
  TargetPlatform.macOS || TargetPlatform.iOS => '⌘T',
  _ => 'Ctrl+Shift+T',
};

/// Human-readable accelerator for [OpenSettingsIntent], for tooltips.
String get openSettingsHint => switch (defaultTargetPlatform) {
  TargetPlatform.macOS || TargetPlatform.iOS => '⌘,',
  _ => 'Ctrl+,',
};
