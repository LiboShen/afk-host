//
//  SystemAudioDevice.h
//  Runner
//
//  Custom WebRTC audio device that sources "recorded" audio from
//  ScreenCaptureKit system-audio sample buffers instead of a microphone.
//  Injected into RTCPeerConnectionFactory (see PeerConnectionFactorySwizzle),
//  so local audio tracks created by flutter_webrtc carry the Mac's system
//  audio. Playout is stubbed out: the host never receives remote audio.
//

#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

#import "RTCAudioDeviceShim.h"

NS_ASSUME_NONNULL_BEGIN

@interface SystemAudioDevice : NSObject <RTCAudioDevice>

+ (instancetype)sharedInstance;

/// Feed a ScreenCaptureKit audio sample buffer (Linear PCM) into WebRTC.
/// Must always be called from the same serial queue. Buffers are dropped
/// when WebRTC has not started recording.
- (void)processAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer;

@end

NS_ASSUME_NONNULL_END
