/// How AFK's terminals identify themselves to programs running in them.
///
/// AFK is its own terminal: `TERM_PROGRAM=AFK` with the app version, 24-bit
/// colour, and an XTVERSION reply naming the libghostty emulator. Nothing of
/// the terminal the host app happened to be started from leaks through.
library;

import 'package:libghostty/libghostty.dart';

/// `TERM_PROGRAM` value for AFK terminals.
const String kAfkTerminalProgram = 'AFK';

/// Variables other terminals and multiplexers set to identify themselves.
/// A PTY child inherits the host process's environment and can only be
/// given values, not have them removed, so these are set to empty: an empty
/// value reads as absent to every capability check we know of.
const List<String> kForeignTerminalVariables = [
  'TMUX',
  'TMUX_PANE',
  'STY',
  'ZELLIJ',
  'GHOSTTY_RESOURCES_DIR',
  'GHOSTTY_BIN_DIR',
  'GHOSTTY_SURFACE_ID',
  'GHOSTTY_SHELL_FEATURES',
  'KITTY_WINDOW_ID',
  'KITTY_PID',
  'WEZTERM_PANE',
  'WEZTERM_EXECUTABLE',
  'ITERM_SESSION_ID',
  'LC_TERMINAL',
  'LC_TERMINAL_VERSION',
  'WT_SESSION',
  'VTE_VERSION',
  'ALACRITTY_WINDOW_ID',
  'ALACRITTY_LOG',
  'WARP_SESSION_ID',
  'WARP_TERMINAL_SESSION_UUID',
  'TERMINAL_EMULATOR',
  'KONSOLE_VERSION',
  'VSCODE_INJECTION',
];

/// Environment entries that identify an AFK terminal. [version] is the AFK
/// app version, or empty when unknown.
Map<String, String> afkTerminalEnvironment(String version) => {
  for (final name in kForeignTerminalVariables) name: '',
  'TERM_PROGRAM': kAfkTerminalProgram,
  'TERM_PROGRAM_VERSION': version,
  'COLORTERM': 'truecolor',
};

/// The XTVERSION (`CSI > q`) reply, for example `AFK 1.7.1 (libghostty)`.
String afkTerminalVersionReply(String version) => version.isEmpty
    ? '$kAfkTerminalProgram (libghostty)'
    : '$kAfkTerminalProgram $version (libghostty)';

/// Makes [terminal] answer XTVERSION as AFK.
void installAfkTerminalIdentity(Terminal terminal, String version) {
  terminal.onXtversion = () => afkTerminalVersionReply(version);
}
