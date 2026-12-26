/// Shared message type constants for AFK protocol.
///
/// Single source of truth for all message type strings used in signaling
/// and data channel communication. Both client and host import this.
library;

// ---------------------------------------------------------------------------
// Signaling message types (WebSocket)
// ---------------------------------------------------------------------------

/// Register a device with the signaling server.
const String kSignalingRegister = 'register';

/// Acknowledgment of successful registration.
const String kSignalingRegisterAck = 'register_ack';

/// Request to connect to another device.
const String kSignalingConnect = 'connect';

/// Acknowledgment of a connection request.
const String kSignalingConnectAck = 'connect_ack';

/// Rejection of a connection request.
const String kSignalingConnectReject = 'connect_reject';

/// Disconnect notification.
const String kSignalingDisconnect = 'disconnect';

/// Ping (keep-alive).
const String kSignalingPing = 'ping';

/// Pong (keep-alive response).
const String kSignalingPong = 'pong';

/// WebRTC SDP offer relay.
const String kSignalingWebrtcOffer = 'webrtc_offer';

/// WebRTC SDP answer relay.
const String kSignalingWebrtcAnswer = 'webrtc_answer';

/// WebRTC ICE candidate relay.
const String kSignalingWebrtcIceCandidate = 'webrtc_ice_candidate';

/// Request WebRTC renegotiation.
const String kSignalingWebrtcRequestRenegotiation =
    'webrtc_request_renegotiation';

/// Error message.
const String kSignalingError = 'error';

// ---------------------------------------------------------------------------
// Data channel message types (client → host  /  host → client)
// ---------------------------------------------------------------------------

/// Liveness request (client → host), only on the chunk-wrapped `data` channel.
const String kDataChannelPing = 'ping';

/// Liveness response (host → client), echoing the request's probe ID on `data`.
const String kDataChannelPong = 'pong';

/// Input: cursor button press/release.
const String kInputCursorButton = 'cursor_button';

/// Input: cursor move.
const String kInputCursorMove = 'cursor_move';

/// Input: cursor scroll.
const String kInputCursorScroll = 'cursor_scroll';

/// Input: keyboard key press/release.
const String kInputKey = 'key_input';

/// Input: voice transcription paste.
const String kInputVoice = 'voice_input';

/// Input: clipboard paste.
const String kInputClipboardPaste = 'clipboard_paste';

/// Input: paste the host's current clipboard without replacing it.
const String kInputPasteCurrent = 'paste_current';

/// Input: legacy touch event.
const String kInputTouch = 'input_touch';

/// Input: legacy scroll event.
const String kInputScroll = 'input_scroll';

/// Control: focus a window by ID (client → host) or focused-window
/// notification (host → client). Same literal in both directions.
const String kControlWindowFocus = 'window_focus';

/// Control: fit a window to the viewport.
const String kControlWindowFit = 'window_fit';

/// Control: request icon data by hash.
const String kControlIconRequest = 'icon_request';

/// Control: pause/resume video for this client.
const String kControlSetVideoPaused = 'set_video_paused';

/// Control: recover host capture without replacing the WebRTC session.
const String kControlRefreshVideo = 'refresh_video';

/// Control: window list from host.
const String kControlWindowList = 'window_list';

/// Control: icon data response (host → client).
const String kControlIconData = 'icon_data';

/// Control: cursor image data (host → client).
const String kControlCursorImage = 'cursor_image';

// ---------------------------------------------------------------------------
// Terminal message types (chunked data channel)
// ---------------------------------------------------------------------------

/// Terminal: create a new PTY session.
const String kTerminalCreate = 'terminal_create';

/// Terminal: destroy a PTY session.
const String kTerminalDestroy = 'terminal_destroy';

/// Terminal: list active sessions.
const String kTerminalList = 'terminal_list';

/// Terminal: resize a PTY session.
const String kTerminalResize = 'terminal_resize';

/// Terminal: client-driven resume attach with byte offset (client → host).
const String kTerminalAttach = 'terminal_attach';

/// Terminal: take control (holdership) of a session (client → host).
const String kTerminalGrab = 'terminal_grab';

/// Value of the `holder` field when the host itself holds a session.
const String kTerminalHolderHost = 'host';

// ---------------------------------------------------------------------------
// Envelope field names
// ---------------------------------------------------------------------------

const String kFieldPayload = 'payload';
const String kFieldSignature = 'sig';
const String kFieldPublicKey = 'publicKey';
const String kFieldType = 'type';
const String kFieldFrom = 'from';
const String kFieldTo = 'to';
const String kFieldData = 'data';
const String kFieldDeviceId = 'deviceId';

// ---------------------------------------------------------------------------
// Payload field names
// ---------------------------------------------------------------------------

const String kFieldSdp = 'sdp';
const String kFieldCandidate = 'candidate';
const String kFieldSdpMid = 'sdpMid';
const String kFieldSdpMLineIndex = 'sdpMLineIndex';
const String kFieldIceServers = 'iceServers';
const String kFieldHostname = 'hostname';
const String kFieldReqId = 'reqId';
const String kFieldProbeId = 'probeId';
const String kFieldFocusedWindowId = 'focused_window_id';
