/// Protocol-level constants for AFK remote desktop.
///
/// All sizes are in bytes unless otherwise noted.
library;

/// Maximum payload size per chunk in bytes.
///
/// Set to 14 KB to leave room for the JSON envelope overhead
/// (~2 KB worst case) within the 16 KB WebRTC data channel limit.
const int kChunkSize = 14000;

/// Maximum number of chunks per message.
///
/// Prevents resource exhaustion from a malicious or buggy sender.
/// At kChunkSize = 14 KB, this gives a max message of ~3.5 MB.
const int kMaxChunksPerMessage = 256;

/// Maximum number of pending reassembly buffers.
const int kMaxPendingMessages = 64;

/// Maximum total bytes buffered across all pending messages.
const int kMaxPendingBytes = 8 * 1024 * 1024; // 8 MB

/// Maximum UTF-8 bytes accepted in a single chunk payload.
///
/// This is the legacy-safe ceiling: peers affected by the pre-fix
/// character-based splitting bug could emit up to ~42 KB per chunk for CJK
/// payloads. New senders stay within [kChunkSize]; receivers accept up to
/// this ceiling so old peers keep working, while still bounding memory.
const int kMaxChunkPayloadBytes = 64 * 1024; // 64 KB

/// Maximum reassembled message size in bytes.
const int kMaxMessageBytes = kMaxChunksPerMessage * kChunkSize; // ~3.5 MB

/// Maximum length of a chunk message ID.
const int kMaxMsgIdLength = 64;

/// Timeout after which an incomplete message assembly is discarded.
const Duration kAssemblyTimeout = Duration(seconds: 30);

/// Interval between stale-assembly cleanup runs.
const Duration kCleanupInterval = Duration(seconds: 10);

/// Maximum signaling payload size in bytes.
const int kMaxSignalingPayloadSize = 64 * 1024; // 64 KB

/// Maximum total bytes in a terminal binary WebRTC message, including the
/// 1-byte sid header. Aligned with [kChunkSize] (14 KB) to stay within the
/// ~16 KB data channel limit with headroom for the binary envelope.
const int kMaxTerminalFrameBytes = kChunkSize; // 14 KB
