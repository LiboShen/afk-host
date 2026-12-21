//
//  ScreenCapturerSwizzle.h
//  Runner
//
//  Swizzles flutter_webrtc's getDisplayMedia to use ScreenCaptureKit with
//  showsCursor = NO. This hides the system cursor from screen capture,
//  allowing the client to render its own virtual cursor.
//
//  The swizzle auto-installs on app launch via __attribute__((constructor)).
//  Manual installation is available via InstallScreenCapturerSwizzle() if needed.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Installs the screen capturer swizzle if not already installed.
/// Called automatically on app launch; manual call is optional.
void InstallScreenCapturerSwizzle(void);

/// Queues/coalesces SCStream recovery for desired/live capture, without waking
/// the display or replacing the WebRTC source/track. NO when none are live.
BOOL RefreshScreenCapture(void);

/// Atomically gate both SCK outputs on connectivity, preserving negotiated
/// tracks and the system-audio preference while no peer is connected.
BOOL SetScreenCaptureDemand(BOOL connected, BOOL videoPaused);

/// Sets shared system-audio intent, including before getDisplayMedia starts.
/// Disabling releases audio-only capture or restores video-only capture without
/// replacing WebRTC sources/tracks. YES means intent accepted (macOS 13+), not
/// that asynchronous SCK capture succeeded. Dart also controls audio track.enabled.
BOOL SetScreenCaptureAudioEnabled(BOOL enabled);

/// Display selected by SCK for this session, or zero before selection.
uint32_t ScreenCaptureDisplayID(void);

/// Reads shared desired state so explicit display wake also respects a pause.
BOOL IsScreenCaptureVideoPaused(void);

NS_ASSUME_NONNULL_END
