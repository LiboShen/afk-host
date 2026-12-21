/// Streaming observer for terminal-native working and prompt lifecycle signals.
///
/// Recognizes OSC 9;4 progress reports and OSC 133 semantic prompt markers
/// without consuming or rewriting the PTY byte stream. The parser owns only
/// the small amount of state needed to normalize those protocols into
/// [TerminalTurnState].
library;

import 'dart:typed_data';

/// The terminal's best-known relationship to its next user input.
enum TerminalTurnState { unknown, running, waiting }

/// Observes arbitrary PTY chunks and reports terminal turn-state transitions.
class TerminalTurnStatusParser {
  static const int _escape = 0x1b;
  static const int _osc = 0x9d;
  static const int _stringTerminator = 0x9c;
  static const int _bell = 0x07;
  static const int _rightBracket = 0x5d;
  static const int _backslash = 0x5c;

  /// Status payloads are tiny. Bounding capture prevents an unterminated or
  /// hostile OSC command from retaining arbitrary output.
  static const int _maxPayloadBytes = 64;

  final void Function(TerminalTurnState state) _onStateChanged;
  final List<int> _payload = <int>[];

  _ParserMode _mode = _ParserMode.ground;
  TerminalTurnState _state = TerminalTurnState.unknown;
  bool _progressAuthoritative = false;

  TerminalTurnStatusParser({
    required void Function(TerminalTurnState state) onStateChanged,
  }) : _onStateChanged = onStateChanged;

  TerminalTurnState get state => _state;

  /// Observe the next unmodified PTY output chunk.
  void add(Uint8List bytes) {
    for (final byte in bytes) {
      switch (_mode) {
        case _ParserMode.ground:
          if (byte == _escape) {
            _mode = _ParserMode.escape;
          } else if (byte == _osc) {
            _beginOsc();
          }
          break;
        case _ParserMode.escape:
          if (byte == _rightBracket) {
            _beginOsc();
          } else {
            // A second ESC may itself begin the next 7-bit OSC introducer.
            _mode = byte == _escape ? _ParserMode.escape : _ParserMode.ground;
          }
          break;
        case _ParserMode.osc:
          if (byte == _bell || byte == _stringTerminator) {
            _finishOsc();
          } else if (byte == _escape) {
            _mode = _ParserMode.oscEscape;
          } else {
            _capture(byte);
          }
          break;
        case _ParserMode.oscEscape:
          if (byte == _backslash) {
            _finishOsc();
          } else if (byte == _escape) {
            // Keep waiting for ESC \\ without retaining repeated ESC bytes.
            _capture(_escape);
          } else {
            _capture(_escape);
            if (_mode != _ParserMode.discardOsc) {
              _capture(byte);
            }
            if (_mode != _ParserMode.discardOsc) {
              _mode = _ParserMode.osc;
            }
          }
          break;
        case _ParserMode.discardOsc:
          if (byte == _bell || byte == _stringTerminator) {
            _reset();
          } else if (byte == _escape) {
            _mode = _ParserMode.discardOscEscape;
          }
          break;
        case _ParserMode.discardOscEscape:
          if (byte == _backslash) {
            _reset();
          } else {
            _mode = byte == _escape
                ? _ParserMode.discardOscEscape
                : _ParserMode.discardOsc;
          }
          break;
      }
    }
  }

  void _beginOsc() {
    _payload.clear();
    _mode = _ParserMode.osc;
  }

  void _capture(int byte) {
    if (_payload.length >= _maxPayloadBytes) {
      _payload.clear();
      _mode = _ParserMode.discardOsc;
      return;
    }
    _payload.add(byte);
  }

  void _finishOsc() {
    final payload = String.fromCharCodes(_payload);
    _reset();
    _parsePayload(payload);
  }

  void _reset() {
    _payload.clear();
    _mode = _ParserMode.ground;
  }

  void _parsePayload(String payload) {
    final fields = payload.split(';');
    if (fields.length == 3 || fields.length == 4) {
      if (fields[0] == '9' && fields[1] == '4') {
        final progressState = int.tryParse(fields[2]);
        // Claude Code emits a trailing separator without a percentage
        // (`9;4;3;`). Treat that as omitted, alongside Pi's `9;4;3` and the
        // fully populated `9;4;3;50` form.
        final progressValid =
            fields.length == 3 ||
            fields[3].isEmpty ||
            int.tryParse(fields[3]) != null;
        if (progressState != null &&
            progressState >= 0 &&
            progressState <= 4 &&
            progressValid) {
          _progressAuthoritative = true;
          _setState(
            progressState == 0
                ? TerminalTurnState.waiting
                : TerminalTurnState.running,
          );
          return;
        }
      }
    }

    if (fields.length < 2 || fields[0] != '133') return;
    switch (fields[1]) {
      case 'D':
        // The enclosing shell command has ended. Its future OSC 133 markers
        // may drive state again after an OSC 9;4-aware TUI exits.
        _progressAuthoritative = false;
        _setState(TerminalTurnState.waiting);
        return;
      case 'A':
      case 'B':
        if (!_progressAuthoritative) _setState(TerminalTurnState.waiting);
        return;
      case 'C':
        if (!_progressAuthoritative) _setState(TerminalTurnState.running);
        return;
    }
  }

  void _setState(TerminalTurnState next) {
    if (next == _state) return;
    _state = next;
    _onStateChanged(next);
  }
}

enum _ParserMode {
  ground,
  escape,
  osc,
  oscEscape,
  discardOsc,
  discardOscEscape,
}
