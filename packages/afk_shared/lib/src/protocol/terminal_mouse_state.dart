/// Terminal mouse-mode checkpoints for restoring a viewer independently of history.
///
/// Checkpoint offsets count only PTY output bytes. Restoring emulator modes is
/// a local operation and must not advance those offsets.
library;

/// Mouse modes enabled at an absolute position in the PTY output byte stream.
class TerminalMouseState {
  /// Supported DEC private mouse tracking and encoding modes, in canonical order.
  static const supportedModes = [9, 1000, 1002, 1003, 1005, 1006, 1015, 1016];

  static const _trackingModes = [9, 1000, 1002, 1003];
  static const _encodingModes = [1005, 1006, 1015, 1016];

  /// Absolute PTY output byte position, excluding synthetic restoration input.
  final int offset;

  /// Unique enabled modes in [supportedModes] order, stored immutably.
  final List<int> enabledModes;

  /// Effective native tracking mode, or 0 for none; null in legacy checkpoints.
  final int? trackingMode;

  /// Effective native encoding mode, or 0 for X10; null in legacy checkpoints.
  final int? encodingMode;

  /// Creates a checkpoint, rejecting negative offsets and unsupported modes.
  ///
  /// Effective modes must both be provided or both omitted, and must describe
  /// a VT-reachable state. Invalid values throw [FormatException]. Duplicate
  /// modes are deduplicated.
  TerminalMouseState({
    required this.offset,
    required List<int> enabledModes,
    this.trackingMode,
    this.encodingMode,
  }) : enabledModes = _normalizeModes(enabledModes) {
    if (offset < 0) {
      throw const FormatException('offset must be a nonnegative integer');
    }
    if ((trackingMode == null) != (encodingMode == null)) {
      throw const FormatException('effective modes must be provided together');
    }
    if (trackingMode != null) {
      _validateEffectiveMode(trackingMode!, _trackingModes);
      _validateEffectiveMode(encodingMode!, _encodingModes);
    }
  }

  /// Parses a checkpoint without coercing numeric or string values.
  ///
  /// Missing fields, invalid types, negative offsets, and unsupported modes
  /// throw [FormatException].
  factory TerminalMouseState.fromJson(Map<String, dynamic> json) {
    final offset = json['offset'];
    if (offset is! int || offset < 0) {
      throw const FormatException('offset must be a nonnegative integer');
    }
    final rawModes = json['enabledModes'];
    if (rawModes is! List) {
      throw const FormatException('enabledModes must be a list of mode IDs');
    }
    final modes = <int>[];
    for (final mode in rawModes) {
      if (mode is! int) {
        throw const FormatException(
          'enabledModes must contain integer mode IDs',
        );
      }
      modes.add(mode);
    }
    final hasEffectiveModes =
        json.containsKey('trackingMode') || json.containsKey('encodingMode');
    final trackingMode = json['trackingMode'];
    final encodingMode = json['encodingMode'];
    if (hasEffectiveModes && (trackingMode is! int || encodingMode is! int)) {
      throw const FormatException('effective modes must both be integers');
    }
    return TerminalMouseState(
      offset: offset,
      enabledModes: modes,
      trackingMode: hasEffectiveModes ? trackingMode as int : null,
      encodingMode: hasEffectiveModes ? encodingMode as int : null,
    );
  }

  static List<int> _normalizeModes(List<int> modes) {
    for (final mode in modes) {
      if (!supportedModes.contains(mode)) {
        throw FormatException('Unsupported terminal mouse mode: $mode');
      }
    }
    return List<int>.unmodifiable(supportedModes.where(modes.contains));
  }

  // Native effective state is separate from flags: resetting a disabled sibling
  // selects none/default without changing the enabled flags on that axis.
  void _validateEffectiveMode(int mode, List<int> axis) {
    if (mode == 0
        ? axis.every(enabledModes.contains)
        : !axis.contains(mode) || !enabledModes.contains(mode)) {
      throw FormatException('Unreachable effective terminal mouse mode: $mode');
    }
  }

  String _restoreEffectiveMode(int mode, List<int> axis) => mode == 0
      ? '\x1b[?${axis.firstWhere((mode) => !enabledModes.contains(mode))}l'
      : '\x1b[?${mode}h';

  /// Serializes the checkpoint using canonical mode order.
  Map<String, dynamic> toJson() => {
    'offset': offset,
    'enabledModes': enabledModes,
    if (trackingMode != null) 'trackingMode': trackingMode,
    if (encodingMode != null) 'encodingMode': encodingMode,
  };

  /// Initialize an untouched emulator, before replay, using real VT commands.
  /// Clear all modes before enabling any: clearing another tracking/format
  /// mode can change the native encoder's effective state, not only its flag.
  /// When present, reassert effective modes last without changing the flags.
  /// These synthetic bytes are not PTY history and must not advance offsets.
  String get restoreSequence => [
    for (final mode in supportedModes) '\x1b[?${mode}l',
    for (final mode in enabledModes) '\x1b[?${mode}h',
    if (trackingMode != null)
      _restoreEffectiveMode(trackingMode!, _trackingModes),
    if (encodingMode != null)
      _restoreEffectiveMode(encodingMode!, _encodingModes),
  ].join();
}
