//
//  PeerConnectionFactorySwizzle.m
//  Runner
//
//  Swizzles FlutterWebRTCPlugin's initialize:bypassVoiceProcessing:severity:
//  to pre-create the RTCPeerConnectionFactory with SystemAudioDevice via
//  initWithEncoderFactory:decoderFactory:audioDevice:. The plugin's own lazy
//  factory creation is then skipped (it guards on the factory being nil).
//  flutter_webrtc's Dart layer calls `initialize` before every method-channel
//  call, so this runs before any peer connection or track is created.
//
//  Trade-off vs the plugin's normal factory: flutter_webrtc's
//  audioProcessingModule (used for its external audio-processing API) is not
//  wired in, and the networkIgnoreMask options branch is skipped. The host
//  uses neither.
//

#import "PeerConnectionFactorySwizzle.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <WebRTC/WebRTC.h>

#import "SystemAudioDevice.h"

static IMP _originalInitialize = NULL;

static void swizzled_initialize(id self,
                                SEL _cmd,
                                NSArray *networkIgnoreMask,
                                BOOL bypassVoiceProcessing,
                                NSInteger severity) {
  if (![self valueForKey:@"peerConnectionFactory"]) {
    // Mirror the plugin's encoder/decoder factory setup (simulcast wrapper
    // around the default encoder), swapping in the system audio device.
    id decoderFactory = [[NSClassFromString(@"VideoDecoderFactory") alloc] init];
    id encoderFactory = [[NSClassFromString(@"VideoEncoderFactory") alloc] init];
    id finalEncoderFactory = encoderFactory;

    Class simulcastClass = NSClassFromString(@"VideoEncoderFactorySimulcast");
    if (simulcastClass && encoderFactory) {
      id (*initSimulcast)(id, SEL, id, id) = (id (*)(id, SEL, id, id))objc_msgSend;
      id simulcast = initSimulcast([simulcastClass alloc],
                                   sel_registerName("initWithPrimary:fallback:"),
                                   encoderFactory, encoderFactory);
      if (simulcast) {
        finalEncoderFactory = simulcast;
      }
    }

    if (decoderFactory && finalEncoderFactory) {
      RTCPeerConnectionFactory *factory = [[RTCPeerConnectionFactory alloc]
          initWithEncoderFactory:finalEncoderFactory
                  decoderFactory:decoderFactory
                     audioDevice:[SystemAudioDevice sharedInstance]];
      [self setValue:factory forKey:@"peerConnectionFactory"];
      NSLog(@"[PeerConnectionFactorySwizzle] Factory created with system audio device");
    } else {
      NSLog(@"[PeerConnectionFactorySwizzle] flutter_webrtc video factory classes "
            @"not found, falling back to default factory (no system audio)");
    }
  }

  ((void (*)(id, SEL, NSArray *, BOOL, NSInteger))_originalInitialize)(
      self, _cmd, networkIgnoreMask, bypassVoiceProcessing, severity);
}

void InstallPeerConnectionFactorySwizzle(void) {
  Class pluginClass = NSClassFromString(@"FlutterWebRTCPlugin");
  if (!pluginClass) {
    // Plugin not loaded yet, retry after delay
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      InstallPeerConnectionFactorySwizzle();
    });
    return;
  }

  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    SEL originalSelector = sel_registerName("initialize:bypassVoiceProcessing:severity:");
    Method originalMethod = class_getInstanceMethod(pluginClass, originalSelector);

    if (!originalMethod) {
      NSLog(@"[PeerConnectionFactorySwizzle] initialize:bypassVoiceProcessing:severity: not found");
      return;
    }

    _originalInitialize = method_getImplementation(originalMethod);
    method_setImplementation(originalMethod, (IMP)swizzled_initialize);
  });
}

// Auto-install on app launch
__attribute__((constructor))
static void AutoInstallPeerConnectionFactorySwizzle(void) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    InstallPeerConnectionFactorySwizzle();
  });
}
