//
//  PeerConnectionFactorySwizzle.h
//  Runner
//
//  Swizzles flutter_webrtc's plugin initialization so the
//  RTCPeerConnectionFactory is created with SystemAudioDevice, making local
//  audio tracks carry ScreenCaptureKit system audio instead of microphone
//  input. Auto-installs at app launch (see .m).
//

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

void InstallPeerConnectionFactorySwizzle(void);

#ifdef __cplusplus
}
#endif
