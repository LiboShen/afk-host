/// Linux platform helpers for selecting input backend implementations.
library;

import 'dart:io';

/// Returns true when the current Linux session is X11-based.
///
/// We treat X11 as active when DISPLAY is set and there is no explicit
/// Wayland session indicator.
bool isX11Session() {
  if (!Platform.isLinux) return false;

  final display = Platform.environment['DISPLAY'];
  final waylandDisplay = Platform.environment['WAYLAND_DISPLAY'];
  final xdgSessionType = Platform.environment['XDG_SESSION_TYPE'];

  final hasDisplay = display != null && display.isNotEmpty;
  final hasWaylandDisplay = waylandDisplay != null && waylandDisplay.isNotEmpty;
  final isWaylandSession = xdgSessionType == 'wayland' || hasWaylandDisplay;

  return hasDisplay && !isWaylandSession;
}
