/// Reads effective Ghostty mouse behavior without modifying terminal state.
library;

import 'package:afk_shared/afk_shared.dart';
import 'package:libghostty/libghostty.dart';

const _modes = {
  9: TerminalMode.x10Mouse(),
  1000: TerminalMode.normalMouse(),
  1002: TerminalMode.buttonMouse(),
  1003: TerminalMode.anyMouse(),
  1005: TerminalMode.utf8Mouse(),
  1006: TerminalMode.sgrMouse(),
  1015: TerminalMode.urxvtMouse(),
  1016: TerminalMode.sgrPixelsMouse(),
};

/// Captures flags and effective tracking/format at the caller's output offset.
///
/// Ghostty's flag getters are not its effective mouse encoder state: the last
/// DECSET/DECRST on each axis wins. The current binding has no enum getters, so
/// an isolated encoder is queried with fixed local events. Its output is never
/// delivered to the PTY, and no terminal writes or geometry changes occur.
TerminalMouseState captureTerminalMouseState(Terminal terminal, int offset) {
  final probe = _MouseProbe(terminal);
  try {
    return TerminalMouseState(
      offset: offset,
      enabledModes: [
        for (final entry in _modes.entries)
          if (terminal.modeGet(entry.value)) entry.key,
      ],
      trackingMode: switch (probe.tracking()) {
        MouseTracking.none => 0,
        MouseTracking.x10 => 9,
        MouseTracking.normal => 1000,
        MouseTracking.button => 1002,
        MouseTracking.any => 1003,
      },
      encodingMode: probe.encoding(),
    );
  } finally {
    probe.dispose();
  }
}

/// Returns actual native reporting behavior, rather than flag-derived priority.
MouseTracking terminalMouseTracking(Terminal terminal) {
  final probe = _MouseProbe(terminal);
  try {
    return probe.tracking();
  } finally {
    probe.dispose();
  }
}

class _MouseProbe {
  final Terminal terminal;
  final MouseEncoder encoder = MouseEncoder()
    ..setTrackLastCell(enabled: false)
    ..setSize(
      const MouseEncoderSize(
        screenWidth: 4096,
        screenHeight: 2048,
        cellWidth: 10,
        cellHeight: 20,
      ),
    );
  final MouseEvent event = MouseEvent()..setPosition(x: 35, y: 47);

  _MouseProbe(this.terminal);

  MouseTracking tracking() {
    encoder
      ..sync(terminal)
      // Hold format constant, leaving native tracking untouched.
      ..setFormat(MouseFormat.sgr)
      ..setAnyButtonPressed(pressed: false);
    event
      ..action = MouseAction.motion
      ..clearButton();
    if (encoder.encode(event).isNotEmpty) return MouseTracking.any;
    encoder.setAnyButtonPressed(pressed: true);
    event.button = MouseButton.left;
    if (encoder.encode(event).isNotEmpty) return MouseTracking.button;
    encoder.setAnyButtonPressed(pressed: false);
    event.action = MouseAction.release;
    if (encoder.encode(event).isNotEmpty) return MouseTracking.normal;
    event.action = MouseAction.press;
    return encoder.encode(event).isNotEmpty
        ? MouseTracking.x10
        : MouseTracking.none;
  }

  int encoding() {
    encoder
      ..sync(terminal)
      // Format must be recoverable even while reporting is disabled.
      ..setTrackingMode(MouseTracking.normal)
      ..setAnyButtonPressed(pressed: false);
    event
      ..action = MouseAction.press
      ..button = MouseButton.left
      ..setPosition(x: 3005, y: 37);
    final encoded = encoder.encode(event);
    switch (encoded) {
      case '\x1b[M \u{14d}"':
        return 1005;
      case '\x1b[<0;301;2M':
        return 1006;
      case '\x1b[32;301;2M':
        return 1015;
      case '\x1b[<0;3005;37M':
        return 1016;
      case '':
        // X10 suppresses this out-of-range cell. Confirm with an ASCII-safe
        // coordinate; raw X10 bytes >=128 cannot be UTF-8 decoded by Dart.
        event.setPosition(x: 35, y: 47);
        if (encoder.encode(event) == '\x1b[M \$#') return 0;
    }
    throw StateError('Unrecognized native terminal mouse encoding');
  }

  void dispose() {
    event.dispose();
    encoder.dispose();
  }
}
