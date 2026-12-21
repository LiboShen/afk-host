/// Binary terminal frame utilities for splitting large replay payloads into
/// safe-sized WebRTC data channel messages.
///
/// Terminal output is an ordered byte stream; each frame is independently
/// consumable by the receiving emulator. No reassembly is needed — this
/// splitter simply ensures that no single WebRTC message exceeds the safe
/// size configured in [kMaxTerminalFrameBytes].
library;

import 'dart:math';
import 'dart:typed_data';

import 'constants.dart';

/// Splits a terminal payload (bytes to send for [sid]) into one or more
/// binary frames, each ≤ [maxFrameBytes] (default [kMaxTerminalFrameBytes]).
///
/// Each returned frame has the format `[sid:1][payload:N]`. The split is a
/// simple partition — terminal bytes are a continuous stream and the client
/// applies them incrementally without reassembly.
///
/// If [bytes] is empty, returns a single frame containing only the sid byte.
List<Uint8List> splitTerminalFrames(
  int sid,
  Uint8List bytes, {
  int maxFrameBytes = kMaxTerminalFrameBytes,
}) {
  if (maxFrameBytes < 2) {
    throw ArgumentError.value(
      maxFrameBytes,
      'maxFrameBytes',
      'must be at least 2 (1 byte for sid + 1 byte payload)',
    );
  }
  assert(sid >= 0 && sid <= 255, 'sid must fit in one byte');

  final maxPayload = maxFrameBytes - 1; // 1 byte for sid
  if (bytes.isEmpty) {
    return [
      Uint8List.fromList([sid]),
    ];
  }

  final frames = <Uint8List>[];
  for (var offset = 0; offset < bytes.length; offset += maxPayload) {
    final end = min(offset + maxPayload, bytes.length);
    final frame = Uint8List(1 + (end - offset));
    frame[0] = sid;
    frame.setRange(1, frame.length, bytes, offset);
    frames.add(frame);
  }
  return frames;
}

/// Returns the number of frames [splitTerminalFrames] would produce for the
/// given payload length. Useful for diagnostics without materializing frames.
int terminalFrameCount(
  int byteLength, {
  int maxFrameBytes = kMaxTerminalFrameBytes,
}) {
  final maxPayload = maxFrameBytes - 1;
  if (byteLength == 0) return 1;
  return (byteLength + maxPayload - 1) ~/ maxPayload;
}
