/// AFK Shared — protocol codecs, DTOs, and crypto primitives.
///
/// This is a pure-Dart package with no Flutter dependency. It contains
/// the protocol layer shared between the mobile client and desktop host:
///
/// - **Protocol:** chunked message codec, envelope authenticator, canonical JSON
/// - **DTOs:** WindowInfo, WindowBounds, PairedDevice, WindowIconData,
///   TerminalMouseState
/// - **Crypto:** Ed25519 key generation, signing, verification
/// - **Constants:** size limits and message type strings
/// - **Tunnel:** multiplexed preview and clipboard streams
/// - **Clipboard:** negotiated formats, item validation and PNG transfers
library;

export 'src/crypto.dart'
    show
        generateKeyPair,
        deriveUserId,
        signPayload,
        verifySignature,
        extractPublicKeyBytes,
        extractPrivateKeyBytes,
        toBase64,
        fromBase64;

export 'src/protocol/canonical_json.dart' show canonicalJsonEncode;

export 'src/protocol/channel_diagnostics.dart';

export 'src/protocol/chunked_codec.dart'
    show
        ChunkEnvelope,
        ChunkLimitExceeded,
        InvalidChunkEnvelope,
        MessageReassembler,
        buildChunkEnvelope,
        needsChunking,
        reassembleChunks,
        splitIntoChunks;

export 'src/protocol/clipboard.dart';

export 'src/protocol/constants.dart'
    show
        kChunkSize,
        kMaxChunksPerMessage,
        kMaxChunkPayloadBytes,
        kMaxMessageBytes,
        kMaxMsgIdLength,
        kMaxPendingMessages,
        kMaxPendingBytes,
        kAssemblyTimeout,
        kCleanupInterval,
        kMaxSignalingPayloadSize,
        kMaxTerminalFrameBytes;

export 'src/protocol/data_channel_probe.dart' show parseDataChannelProbeId;

export 'src/protocol/dtos.dart'
    show PairedDevice, WindowBounds, WindowIconData, WindowInfo;

export 'src/protocol/envelope.dart'
    show
        EnvelopeSignatureVerifier,
        PairedKeyLookup,
        authenticateSignalingEnvelope;

export 'src/protocol/ice_path.dart'
    show IcePathKind, IceStatsEntry, describeIcePath;

export 'src/protocol/ice_servers.dart'
    show kMaxIceServerEntries, hasTurnServer, mergeIceServers, parseIceServers;

export 'src/protocol/incremental_utf8_decoder.dart' show IncrementalUtf8Decoder;

export 'src/protocol/terminal_frame.dart'
    show splitTerminalFrames, terminalFrameCount;

export 'src/protocol/terminal_mouse_state.dart' show TerminalMouseState;

export 'src/protocol/message_types.dart';

export 'src/protocol/preview.dart';

export 'src/protocol/protocol_log.dart' show ProtocolLogSink;

export 'src/protocol/pairing.dart'
    show
        PairingClientResult,
        PairingErrorResponse,
        PairingHostResult,
        PairingInvitation,
        PairingJoinRequest;

export 'src/protocol/tunnel.dart';

export 'src/protocol/wire_message.dart' show WireMessage, WireMessageCodec;
