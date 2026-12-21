// Permission-free native regressions for SCK cadence, recovery and shared media intent.
// Import the implementation to exercise private queue/lifecycle state without
// adding test-only APIs to the application. See run_screen_capture_tests.sh.
#import "../Runner/ScreenCapturerSwizzle.m"
#import <assert.h>

@interface CaptureSink : NSObject <RTCVideoCapturerDelegate>
@property(nonatomic) NSMutableArray<NSNumber *> *timestamps;
@property(nonatomic) id<RTCVideoFrameBuffer> lastBuffer;
@property(nonatomic) dispatch_semaphore_t delivered;
@property(nonatomic) RTCVideoSource *source;
@end
@implementation CaptureSink
- (instancetype)init {
    if ((self = [super init])) {
        _timestamps = [NSMutableArray array];
        _delivered = dispatch_semaphore_create(0);
    }
    return self;
}
- (void)capturer:(RTCVideoCapturer *)capturer didCaptureVideoFrame:(RTCVideoFrame *)frame {
    [_timestamps addObject:@(frame.timeStampNs)];
    _lastBuffer = frame.buffer;
    [_source capturer:capturer didCaptureVideoFrame:frame];
    dispatch_semaphore_signal(_delivered);
}
@end

// No ScreenCaptureKit permission, display, or physical device is needed.
@interface FakeStream : NSObject
@property(nonatomic) NSUInteger stops;
@property(nonatomic) BOOL deferStop;
@property(nonatomic, copy) void (^pendingStop)(NSError *);
@end
@implementation FakeStream
- (void)stopCaptureWithCompletionHandler:(void (^)(NSError *))handler {
    ++_stops;
    if (_deferStop) _pendingStop = handler;
    else handler(nil);
}
- (void)completeStop {
    void (^handler)(NSError *) = _pendingStop;
    _pendingStop = nil;
    assert(handler);
    handler(nil);
}
@end

@interface SCKCursorHiddenCapturer (Tests)
- (void)testSync:(void (^)(void))block;
- (NSUInteger)testInstallStream:(FakeStream *)stream;
- (void)testReplay;
- (void)testReplayBeforeIdle;
- (BOOL)testHasReplay;
- (BOOL)testIsCapturing;
- (BOOL)testHasFreshRetry;
- (void)testFireRecovery;
- (void)testBeginStream:(FakeStream *)stream;
- (NSUInteger)testGeneration;
- (BOOL)testDesired;
- (BOOL)testRecoveryPending;
- (BOOL)testAudioRequested;
- (BOOL)testVideoPaused;
- (BOOL)testHasTimers;
- (BOOL)testHasAudioStream;
- (FakeStream *)testCurrentStream;
- (FakeStream *)testCurrentAudioStream;
- (dispatch_source_t)testRecoveryTimer;
- (NSUInteger)testRetryAttempts;
- (BOOL)testHasVideoOutput;
- (void)testSustainedHealth;
@end
@implementation SCKCursorHiddenCapturer (Tests)
- (void)testSync:(void (^)(void))block { dispatch_sync(_videoQueue, block); }
- (NSUInteger)testInstallStream:(FakeStream *)stream {
    [self invalidateCapture];
    _hasConnectedClient = YES;
    _captureRequested = YES;
    _isCapturing = YES;
    _streamHasVideo = [self wantsVideoOutput];
    _healthySinceNs = SCKMonotonicTimeNs();
    _stream = (SCStream *)stream;
    @synchronized (self) { _audioStream = _stream; }
    return _generation;
}
- (void)testReplay { [self replayIfIdleAtTimeNs:_lastFreshTimeNs + SCKIdleIntervalNs]; }
- (void)testReplayBeforeIdle { [self replayIfIdleAtTimeNs:_lastFreshTimeNs + SCKIdleIntervalNs - 1]; }
- (BOOL)testHasReplay { return _cachedBuffer != nil || _idleTimer != nil || _freshRetryTimer != nil; }
- (BOOL)testIsCapturing { return _isCapturing; }
- (BOOL)testHasFreshRetry { return _freshRetryTimer != nil; }
- (void)testFireRecovery {
    if (!_recoveryPending || ![self canRunStream]) return;
    if (_recoveryTimer) dispatch_source_cancel(_recoveryTimer);
    _recoveryTimer = nil;
    _recoveryReady = YES;
    [self beginRecoveryIfReady];
}
- (void)testBeginStream:(FakeStream *)stream {
    _streamHasVideo = [self wantsVideoOutput];
    _stream = (SCStream *)stream;
    _startingStream = _stream;
    @synchronized (self) { _audioStream = _captureAudio ? _stream : nil; }
}
- (NSUInteger)testGeneration { return _generation; }
- (BOOL)testDesired { return _captureRequested; }
- (BOOL)testRecoveryPending { return _recoveryPending; }
- (BOOL)testAudioRequested { return _captureAudio; }
- (BOOL)testVideoPaused { return _videoPaused; }
- (BOOL)testHasTimers { return _idleTimer || _freshRetryTimer || _recoveryTimer; }
- (BOOL)testHasAudioStream { @synchronized (self) { return _audioStream != nil; } }
- (FakeStream *)testCurrentStream { return (FakeStream *)_stream; }
- (FakeStream *)testCurrentAudioStream { @synchronized (self) { return (FakeStream *)_audioStream; } }
- (dispatch_source_t)testRecoveryTimer { return _recoveryTimer; }
- (NSUInteger)testRetryAttempts { return _retryAttempts; }
- (BOOL)testHasVideoOutput { return _streamHasVideo; }
- (void)testSustainedHealth { _healthySinceNs = SCKMonotonicTimeNs() - 31 * NSEC_PER_SEC; }
@end

@interface DelayedStartCapturer : SCKCursorHiddenCapturer
@property(nonatomic) NSUInteger starts;
@property(nonatomic) NSInteger observedFPS;
@property(nonatomic) NSUInteger wakes;
@property(nonatomic) BOOL observedPaused;
@end
@implementation DelayedStartCapturer
- (void)wakeDisplayForInitialCapture { ++_wakes; } // Never wake the real display.
- (void)startCaptureAsyncWithFPS:(NSInteger)fps generation:(NSUInteger)generation {
    ++_starts;
    _observedFPS = fps;
    _observedPaused = [self testVideoPaused];
}
@end

@interface RecoveryCapturer : DelayedStartCapturer
@property(nonatomic) FakeStream *latestStream;
@property(nonatomic) BOOL deferStart;
@property(nonatomic) BOOL failLookup;
@property(nonatomic) NSError *lookupError;
@property(nonatomic) NSError *startError;
@property(nonatomic) int64_t recoveryDelayNs;
@end
@implementation RecoveryCapturer
- (void)scheduleRecoveryAfterDelayNs:(int64_t)delayNs {
    _recoveryDelayNs = delayNs;
    [super scheduleRecoveryAfterDelayNs:delayNs];
}
- (void)startCaptureAsyncWithFPS:(NSInteger)fps generation:(NSUInteger)generation {
    [super startCaptureAsyncWithFPS:fps generation:generation];
    if (_failLookup) {
        [self captureFailedWithError:_lookupError]; // Same path as shareable-content/output failure.
        return;
    }
    _latestStream = [FakeStream new];
    [self testBeginStream:_latestStream];
    if (!_deferStart) [self captureStartedForStream:(SCStream *)_latestStream generation:generation error:_startError];
}
@end

static CMSampleBufferRef MakeSample(CVPixelBufferRef pixels, SCFrameStatus status, CMTime pts) {
    CMVideoFormatDescriptionRef format = NULL;
    assert(CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixels, &format) == noErr);
    CMSampleTimingInfo timing = { kCMTimeInvalid, pts, kCMTimeInvalid };
    CMSampleBufferRef sample = NULL;
    assert(CMSampleBufferCreateReadyWithImageBuffer(NULL, pixels, format, &timing, &sample) == noErr);
    CFRelease(format);
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    NSMutableDictionary *info = (__bridge NSMutableDictionary *)CFArrayGetValueAtIndex(attachments, 0);
    info[SCStreamFrameInfoStatus] = @(status);
    return sample;
}

static void Send(SCKCursorHiddenCapturer *capturer, FakeStream *stream,
                 CVPixelBufferRef pixels, SCFrameStatus status, CMTime pts) {
    CMSampleBufferRef sample = MakeSample(pixels, status, pts);
    [capturer testSync:^{
        [capturer stream:(SCStream *)stream didOutputSampleBuffer:sample ofType:SCStreamOutputTypeScreen];
    }];
    CFRelease(sample);
}

// Unlike a delegate-only test, this observes the pinned source's FPS adapter
// and its TimestampAligner, both of which precede the encoder/renderer.
@interface NativeRenderer : NSObject <RTCVideoRenderer>
@property(nonatomic) NSMutableArray<NSNumber *> *timestamps;
@property(nonatomic) NSMutableArray<NSNumber *> *luma;
@property(nonatomic) dispatch_semaphore_t delivered;
@end
@implementation NativeRenderer
- (instancetype)init {
    if ((self = [super init])) {
        _timestamps = [NSMutableArray array];
        _luma = [NSMutableArray array];
        _delivered = dispatch_semaphore_create(0);
    }
    return self;
}
- (void)setSize:(CGSize)size {}
- (void)renderFrame:(RTCVideoFrame *)frame {
    if (!frame) return;
    @synchronized (self) {
        [_timestamps addObject:@(frame.timeStampNs)];
        [_luma addObject:@([frame.buffer toI420].dataY[0])];
    }
    dispatch_semaphore_signal(_delivered);
}
@end

static CVPixelBufferRef MakePixels(uint8_t luma) {
    CVPixelBufferRef pixels = NULL;
    assert(CVPixelBufferCreate(NULL, 64, 48, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              NULL, &pixels) == kCVReturnSuccess);
    CVPixelBufferLockBaseAddress(pixels, 0);
    for (size_t plane = 0; plane < CVPixelBufferGetPlaneCount(pixels); ++plane) {
        memset(CVPixelBufferGetBaseAddressOfPlane(pixels, plane), plane ? 128 : luma,
               CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane));
    }
    CVPixelBufferUnlockBaseAddress(pixels, 0);
    return pixels;
}

static void AssertMillisecondOrder(NSArray<NSNumber *> *timestamps) {
    for (NSUInteger i = 1; i < timestamps.count; ++i) {
        assert(timestamps[i].longLongValue / NSEC_PER_MSEC >
               timestamps[i - 1].longLongValue / NSEC_PER_MSEC);
    }
}

static void TestRealVideoSource(BOOL supersede) {
    RTCPeerConnectionFactory *factory = [RTCPeerConnectionFactory new];
    RTCVideoSource *source = [factory videoSourceForScreenCast:YES];
    [source adaptOutputFormatToWidth:64 height:48 fps:30];
    RTCVideoTrack *track = [factory videoTrackWithSource:source trackId:@"cadence-regression"];
    NativeRenderer *renderer = [NativeRenderer new];
    [track addRenderer:renderer];
    CaptureSink *sink = [CaptureSink new];
    sink.source = source;
    SCKCursorHiddenCapturer *capturer = [[SCKCursorHiddenCapturer alloc] initWithDelegate:sink];
    FakeStream *stream = [FakeStream new];
    [capturer testSync:^{ [capturer testInstallStream:stream]; }];
    CVPixelBufferRef initial = MakePixels(16);
    CVPixelBufferRef superseded = MakePixels(32);
    CVPixelBufferRef latest = MakePixels(64);
    Send(capturer, stream, initial, SCFrameStatusComplete, CMTimeMake(10, 1));
    assert(dispatch_semaphore_wait(renderer.delivered, DISPATCH_TIME_NOW) == 0);
    // Use the real heartbeat timer, not a synthetic future capture timestamp.
    assert(dispatch_semaphore_wait(renderer.delivered, dispatch_time(DISPATCH_TIME_NOW, 1300 * NSEC_PER_MSEC)) == 0);
    @synchronized (renderer) { assert(renderer.timestamps.count == 2); }
    int64_t freshTimeNs = SCKMonotonicTimeNs();
    // Both queued PTS values must precede the heartbeat at any idle cadence;
    // a synthetic future PTS would instead exercise TimestampAligner clipping.
    const int64_t initialPtsNs = 10 * NSEC_PER_SEC;
    Send(capturer, stream, superseded, SCFrameStatusComplete,
         CMTimeMake(initialPtsNs + SCKIdleIntervalNs / 2, NSEC_PER_SEC));
    if (supersede) Send(capturer, stream, latest, SCFrameStatusComplete,
                        CMTimeMake(initialPtsNs + SCKIdleIntervalNs * 3 / 4, NSEC_PER_SEC));
    int expectedLuma = supersede ? 64 : 32;
    // A source may accept the immediate attempt. Otherwise a single retry must
    // deliver the newest pixels in about one frame period, not the next second.
    while (YES) {
        @synchronized (renderer) { if (renderer.luma.lastObject.intValue == expectedLuma) break; }
        assert(dispatch_semaphore_wait(renderer.delivered,
                   dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) == 0);
        assert(SCKMonotonicTimeNs() - freshTimeNs < (int64_t)(100 * NSEC_PER_MSEC));
    }
    int64_t deliveryDelayNs = SCKMonotonicTimeNs() - freshTimeNs;
    assert(deliveryDelayNs < (int64_t)(100 * NSEC_PER_MSEC));
    NSLog(@"[RTCVideoSource regression] %@ latest frame delivered in %.2f ms",
          supersede ? @"superseded" : @"solitary", (double)deliveryDelayNs / NSEC_PER_MSEC);
    [NSThread sleepForTimeInterval:0.1];
    [capturer testSync:^{
        assert(sink.timestamps.count == (supersede ? 5 : 4)); // Exactly ONE retry.
        AssertMillisecondOrder(sink.timestamps);
    }];
    NSUInteger rendered;
    @synchronized (renderer) {
        assert(renderer.luma.lastObject.intValue == expectedLuma);
        AssertMillisecondOrder(renderer.timestamps);
        rendered = renderer.timestamps.count;
    }
    // Resume with another old SCK PTS: output must advance by actual elapsed
    // time, rather than stay clamped near the heartbeat and drop active video.
    Send(capturer, stream, superseded, SCFrameStatusComplete,
         CMTimeMake(initialPtsNs + SCKIdleIntervalNs * 7 / 8, NSEC_PER_SEC));
    @synchronized (renderer) {
        assert(renderer.timestamps.count == rendered + 1);
        assert(renderer.luma.lastObject.intValue == 32);
        AssertMillisecondOrder(renderer.timestamps);
    }
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
    assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    [track removeRenderer:renderer];
    CVPixelBufferRelease(initial);
    CVPixelBufferRelease(superseded);
    CVPixelBufferRelease(latest);
}

static void TestRetryCancellation(void) {
    CaptureSink *sink = [CaptureSink new];
    SCKCursorHiddenCapturer *capturer = [[SCKCursorHiddenCapturer alloc] initWithDelegate:sink];
    FakeStream *stream = [FakeStream new];
    CVPixelBufferRef pixels = MakePixels(16);
    for (NSNumber *status in @[@(SCFrameStatusBlank), @(SCFrameStatusSuspended),
                               @(SCFrameStatusStopped), @(SCFrameStatusStarted), @(-1)]) {
        [capturer testSync:^{ [capturer testInstallStream:stream]; }];
        Send(capturer, stream, pixels, SCFrameStatusComplete, CMTimeMake(10, 1));
        [capturer testSync:^{ [capturer testReplay]; }];
        Send(capturer, stream, pixels, SCFrameStatusComplete, CMTimeMake(105, 10));
        [capturer testSync:^{ assert([capturer testHasFreshRetry]); }];
        if (status.intValue == -1) {
            dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
            [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
            assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
            // A replacement stream must not receive a queued old-stream retry.
            [capturer testSync:^{ [capturer testInstallStream:[FakeStream new]]; }];
        } else {
            Send(capturer, stream, pixels, status.integerValue, CMTimeMake(11, 1));
        }
        __block NSUInteger count;
        [capturer testSync:^{ count = sink.timestamps.count; assert(![capturer testHasReplay]); }];
        [NSThread sleepForTimeInterval:0.06];
        [capturer testSync:^{ assert(sink.timestamps.count == count); }];
    }
    [capturer testSync:^{ [capturer invalidateCapture]; }];
    CVPixelBufferRelease(pixels);
}

static NSUInteger audioSamples = 0;
static void AudioSpy(id self, SEL selector, CMSampleBufferRef sample) { ++audioSamples; }

static void NotifyDisplay(RecoveryCapturer *capturer, NSString *name) {
    [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:name object:nil];
    [capturer testSync:^{}]; // Observer work is already queued.
}

static void TestCaptureRecovery(void) {
    assert(!RefreshScreenCapture());
    CaptureSink *sink = [CaptureSink new];
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    [capturer startCaptureWithFPS:24 captureAudio:YES];
    [capturer testSync:^{
        assert(capturer.starts == 0 && [capturer testRecoveryPending]);
    }];
    assert(RefreshScreenCapture());
    assert(RefreshScreenCapture()); // Coalesce duplicate refreshes during delay.
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    FakeStream *first = capturer.latestStream;
    [capturer testSync:^{
        assert(capturer.starts == 1 && capturer.observedFPS == 24);
        assert([capturer testIsCapturing] && [capturer testAudioRequested]);
    }];
    CVPixelBufferRef pixels = MakePixels(32);
    Send(capturer, first, pixels, SCFrameStatusComplete, CMTimeMake(100, 1));
    Method audioMethod = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
    IMP originalAudio = method_setImplementation(audioMethod, (IMP)AudioSpy);
    CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
    NSUInteger initialAudio = audioSamples;
    [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == initialAudio + 1);

    // Unknown-domain errors preserve desired capture but never retry/wake.
    [capturer stream:(SCStream *)first didStopWithError:[NSError errorWithDomain:@"recovery" code:1 userInfo:nil]];
    [capturer testSync:^{
        assert([capturer testDesired] && ![capturer testIsCapturing]);
        assert(![capturer testHasReplay] && ![capturer testRecoveryPending]);
    }];
    [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == initialAudio + 1);
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification); // Same wake, one replacement.
    assert(RefreshScreenCapture());
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 2); }];
    FakeStream *second = capturer.latestStream;
    Send(capturer, first, pixels, SCFrameStatusComplete, CMTimeMake(200, 1));
    [capturer stream:(SCStream *)first didStopWithError:[NSError errorWithDomain:@"old" code:2 userInfo:nil]];
    [capturer testSync:^{ assert([capturer testIsCapturing] && sink.timestamps.count == 1); }];
    Send(capturer, second, pixels, SCFrameStatusComplete, CMTimeMake(1, 1));
    [capturer testSync:^{ AssertMillisecondOrder(sink.timestamps); assert(sink.timestamps.count == 2); }];
    [capturer stream:(SCStream *)second didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == initialAudio + 2); // Replacement retains audio configuration.
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification); // Late duplicate, already healthy.
    [capturer testSync:^{ assert(capturer.starts == 2 && ![capturer testRecoveryPending]); }];

    // Whole system sleep cancels replay, fences audio, and never auto wakes.
    NotifyDisplay(capturer, NSWorkspaceWillSleepNotification);
    [capturer testSync:^{
        assert([capturer testDesired] && ![capturer testIsCapturing]);
        assert(![capturer testHasReplay] && ![capturer testRecoveryPending]);
    }];
    assert(RefreshScreenCapture()); // Queues intent only until the system wakes.
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 2); }];
    [capturer stream:(SCStream *)second didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == initialAudio + 2);
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 3); }];
    FakeStream *third = capturer.latestStream;

    // SCK can suspend without a stop delegate or a sleep notification. A wake
    // still retires that stream, instead of assuming it will resume callbacks.
    Send(capturer, third, pixels, SCFrameStatusComplete, CMTimeMake(2, 1));
    Send(capturer, third, pixels, SCFrameStatusSuspended, CMTimeMake(2, 1));
    third.deferStop = YES;
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    assert(RefreshScreenCapture());
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 3 && third.stops == 1); // No overlapping SCStreams.
    }];
    [third completeStop];
    [capturer testSync:^{ assert(capturer.starts == 4); }];
    FakeStream *fourth = capturer.latestStream;

    // Unknown-domain start failure requires explicit refresh.
    [capturer testSync:^{
        [capturer captureStartedForStream:(SCStream *)fourth generation:[capturer testGeneration]
                                   error:[NSError errorWithDomain:@"start" code:3 userInfo:nil]];
        assert([capturer testDesired] && ![capturer testRecoveryPending]);
    }];
    [capturer testSync:^{}]; // Drain stop completion before restarting.
    assert(RefreshScreenCapture());
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 5); }];
    // A failed shareable-content lookup has no SCStream to stop. Wake must still
    // retry once with the original FPS/audio intent, rather than end capture.
    capturer.failLookup = YES;
    assert(RefreshScreenCapture());
    [capturer testSync:^{}];
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 6 && [capturer testDesired] && ![capturer testIsCapturing]);
        assert(![capturer testRecoveryPending]);
        capturer.failLookup = NO;
    }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 7 && capturer.observedFPS == 24 && [capturer testAudioRequested]);
    }];
    FakeStream *last = capturer.latestStream;
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
    assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(!RefreshScreenCapture());
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 7 && ![capturer testDesired]); }];
    [capturer stream:(SCStream *)last didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == initialAudio + 2);
    method_setImplementation(audioMethod, originalAudio);
    CFRelease(sample);
    CVPixelBufferRelease(pixels);
}

// Exercise real timer recovery and WebRTC's source adapter together: the same
// renderer/track must receive new pixels even when replacement SCK PTS resets.
static void TestRealSourceWakeRecovery(void) {
    RTCPeerConnectionFactory *factory = [RTCPeerConnectionFactory new];
    RTCVideoSource *source = [factory videoSourceForScreenCast:YES];
    [source adaptOutputFormatToWidth:64 height:48 fps:30];
    RTCVideoTrack *track = [factory videoTrackWithSource:source trackId:@"wake-regression"];
    NativeRenderer *renderer = [NativeRenderer new];
    [track addRenderer:renderer];
    CaptureSink *sink = [CaptureSink new];
    sink.source = source;
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    [capturer startCaptureWithFPS:30 captureAudio:NO];
    [NSThread sleepForTimeInterval:0.4];
    [capturer testSync:^{ assert(capturer.starts == 1 && [capturer testIsCapturing]); }];
    FakeStream *first = capturer.latestStream;
    CVPixelBufferRef initial = MakePixels(16);
    CVPixelBufferRef recovered = MakePixels(64);
    Send(capturer, first, initial, SCFrameStatusComplete, CMTimeMake(100, 1));
    assert(dispatch_semaphore_wait(renderer.delivered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    NotifyDisplay(capturer, NSWorkspaceScreensDidSleepNotification);
    [capturer testSync:^{ assert(![capturer testHasReplay] && ![capturer testIsCapturing]); }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    [NSThread sleepForTimeInterval:0.4];
    [capturer testSync:^{ assert(capturer.starts == 2 && [capturer testIsCapturing]); }];
    FakeStream *second = capturer.latestStream;
    assert(second != first && first.stops == 1);
    Send(capturer, second, recovered, SCFrameStatusComplete, CMTimeMake(1, 1));
    assert(dispatch_semaphore_wait(renderer.delivered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    @synchronized (renderer) {
        assert(renderer.luma.lastObject.intValue == 64);
        assert(renderer.timestamps.count == 2);
        AssertMillisecondOrder(renderer.timestamps);
    }
    [capturer testSync:^{ AssertMillisecondOrder(sink.timestamps); }];
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
    assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    [track removeRenderer:renderer];
    CVPixelBufferRelease(initial);
    CVPixelBufferRelease(recovered);
}

static void TestInFlightWakeAndStop(void) {
    CaptureSink *sink = [CaptureSink new];
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    capturer.deferStart = YES;
    [capturer startCaptureWithFPS:30 captureAudio:YES];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    FakeStream *old = capturer.latestStream;
    __block NSUInteger oldGeneration;
    [capturer testSync:^{ oldGeneration = [capturer testGeneration]; }];
    NotifyDisplay(capturer, NSWorkspaceWillSleepNotification);
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 1 && old.stops == 0); // Must wait for pending start.
        capturer.deferStart = NO;
        [capturer captureStartedForStream:(SCStream *)old generation:oldGeneration error:nil];
        assert(old.stops == 1);
    }];
    [capturer testSync:^{ assert(capturer.starts == 2 && [capturer testIsCapturing]); }];

    // Explicit stop races another pending start: neither a wake nor refresh can
    // re-enable desired state, even when the stale start completes successfully.
    capturer.deferStart = YES;
    assert(RefreshScreenCapture());
    [capturer testSync:^{}];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    FakeStream *pending = capturer.latestStream;
    [capturer testSync:^{ oldGeneration = [capturer testGeneration]; assert(capturer.starts == 3); }];
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
    [capturer testSync:^{}];
    assert(dispatch_semaphore_wait(stopped, DISPATCH_TIME_NOW) != 0); // Waits for actual teardown.
    assert(!RefreshScreenCapture());
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    [capturer testSync:^{
        [capturer captureStartedForStream:(SCStream *)pending generation:oldGeneration error:nil];
        [capturer testFireRecovery];
        assert(pending.stops == 1 && capturer.starts == 3 && ![capturer testIsCapturing]);
    }];
    assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
}

static void TestWeakRegistry(void) {
    __weak RecoveryCapturer *weak;
    @autoreleasepool {
        CaptureSink *sink = [CaptureSink new];
        RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
        weak = capturer;
        [capturer startCaptureWithFPS:30 captureAudio:NO];
        [capturer testSync:^{}];
        assert(RefreshScreenCapture());
        dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
        [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
        assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        [capturer testSync:^{}];
    }
    assert(weak == nil); // Neither canceled timers, observers, nor registry retain it.
    assert(!RefreshScreenCapture());
}

static void StopTestCapture(SCKCursorHiddenCapturer *capturer) {
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
    assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    [capturer testSync:^{}];
}

static void AssertRegistered(SCKCursorHiddenCapturer *capturer) {
    NSHashTable *registry = SCKLiveCapturers();
    @synchronized (registry) { assert([registry containsObject:capturer]); }
}

// Audio-only capture may be active; neither it nor paused video may own replay.
static void AssertPaused(SCKCursorHiddenCapturer *capturer, BOOL audio) {
    [capturer testSync:^{
        assert([capturer testVideoPaused] && [capturer testDesired]);
        assert(![capturer testHasReplay]);
        if (!audio) {
            assert(![capturer testIsCapturing] && ![capturer testRecoveryPending]);
            assert(![capturer testHasTimers]);
        }
    }];
    AssertRegistered(capturer);
}

static void TestSharedVideoPause(void) {
    assert(!IsScreenCaptureVideoPaused() && !RefreshScreenCapture());
    RTCPeerConnectionFactory *factory = [RTCPeerConnectionFactory new];
    RTCVideoSource *source = [factory videoSourceForScreenCast:YES];
    [source adaptOutputFormatToWidth:64 height:48 fps:30];
    RTCVideoTrack *track = [factory videoTrackWithSource:source trackId:@"pause-regression"];
    NativeRenderer *renderer = [NativeRenderer new];
    [track addRenderer:renderer];
    CaptureSink *sink = [CaptureSink new];
    sink.source = source;
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    CaptureSink *otherSink = [CaptureSink new];
    RecoveryCapturer *other = [[RecoveryCapturer alloc] initWithDelegate:otherSink];
    [capturer startCaptureWithFPS:30 captureAudio:NO];
    [other startCaptureWithFPS:24 captureAudio:NO];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    [other testSync:^{ [other testFireRecovery]; }];
    FakeStream *old = capturer.latestStream;
    FakeStream *otherOld = other.latestStream;
    CVPixelBufferRef initial = MakePixels(16);
    CVPixelBufferRef resumed = MakePixels(64);
    Send(capturer, old, initial, SCFrameStatusComplete, CMTimeMake(100, 1));
    assert(dispatch_semaphore_wait(renderer.delivered, DISPATCH_TIME_NOW) == 0);
    assert(dispatch_semaphore_wait(renderer.delivered,
               dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC)) == 0);
    Send(capturer, old, initial, SCFrameStatusComplete, CMTimeMake(1001, 10));
    [capturer testSync:^{ assert([capturer testHasFreshRetry]); }];
    assert(SetScreenCaptureDemand(YES, YES) && IsScreenCaptureVideoPaused());
    AssertPaused(capturer, NO);
    AssertPaused(other, NO); // Shared intent reaches every live capturer.
    assert(old.stops == 1 && otherOld.stops == 1);
    assert(track.source == source && track.isEnabled && sink.source == source);
    assert(track.readyState == RTCMediaStreamTrackStateLive);
    __block NSUInteger delivered;
    [capturer testSync:^{ delivered = sink.timestamps.count; }];
    NSUInteger rendered;
    @synchronized (renderer) { rendered = renderer.timestamps.count; }
    assert(SetScreenCaptureDemand(YES, YES)); // Idempotent, no extra stop/recovery.
    assert(RefreshScreenCapture()); // Paused capturers remain in the live registry.
    NotifyDisplay(capturer, NSWorkspaceScreensDidSleepNotification);
    NotifyDisplay(capturer, NSWorkspaceWillSleepNotification);
    assert(RefreshScreenCapture());
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    Send(capturer, old, resumed, SCFrameStatusComplete, CMTimeMake(101, 1));
    [capturer testSync:^{ [capturer testReplay]; [capturer testFireRecovery]; }];
    [NSThread sleepForTimeInterval:0.45]; // Cross retry, recovery and idle deadlines.
    AssertPaused(capturer, NO);
    AssertPaused(other, NO);
    [capturer testSync:^{ assert(capturer.starts == 1 && sink.timestamps.count == delivered); }];
    [other testSync:^{ assert(other.starts == 1); }];
    @synchronized (renderer) { assert(renderer.timestamps.count == rendered); }
    assert(capturer.wakes == 1 && other.wakes == 1);

    assert(SetScreenCaptureDemand(YES, NO) && !IsScreenCaptureVideoPaused());
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 2); }];
    [other testSync:^{ [other testFireRecovery]; assert(other.starts == 2); }];
    FakeStream *replacement = capturer.latestStream;
    assert(replacement != old && !capturer.observedPaused);
    Send(capturer, old, initial, SCFrameStatusComplete, CMTimeMake(102, 1));
    [capturer testSync:^{ assert(sink.timestamps.count == delivered); }];
    Send(capturer, replacement, resumed, SCFrameStatusComplete, CMTimeMake(1, 1));
    @synchronized (renderer) {
        assert(renderer.timestamps.count == rendered + 1 && renderer.luma.lastObject.intValue == 64);
        AssertMillisecondOrder(renderer.timestamps);
    }
    [capturer testSync:^{ AssertMillisecondOrder(sink.timestamps); }];
    assert(track.source == source && track.isEnabled && sink.source == source);
    assert(track.readyState == RTCMediaStreamTrackStateLive);
    assert(capturer.wakes == 1 && other.wakes == 1); // Resume does not wake hardware.
    StopTestCapture(capturer);
    StopTestCapture(other);
    assert(!RefreshScreenCapture());
    [track removeRenderer:renderer];
    CVPixelBufferRelease(initial);
    CVPixelBufferRelease(resumed);
}

static void TestPauseDuringInitialDelay(void) {
    CaptureSink *sink = [CaptureSink new];
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    [capturer startCaptureWithFPS:30 captureAudio:NO];
    [capturer testSync:^{ assert(capturer.starts == 0 && [capturer testHasTimers]); }];
    assert(SetScreenCaptureDemand(YES, YES));
    [NSThread sleepForTimeInterval:0.4];
    AssertPaused(capturer, NO);
    [capturer testSync:^{ assert(capturer.starts == 0); }];
    assert(SetScreenCaptureDemand(YES, NO));
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 1); }];
    StopTestCapture(capturer);
}

static void TestPauseInFlightStart(void) {
    for (NSNumber *audio in @[@NO, @YES]) {
        CaptureSink *sink = [CaptureSink new];
        RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
        capturer.deferStart = YES;
        [capturer startCaptureWithFPS:24 captureAudio:audio.boolValue];
        __block NSUInteger generation;
        [capturer testSync:^{ [capturer testFireRecovery]; generation = [capturer testGeneration]; }];
        FakeStream *pending = capturer.latestStream;
        pending.deferStop = YES;
        assert(SetScreenCaptureDemand(YES, YES));
        AssertPaused(capturer, audio.boolValue);
        [capturer testSync:^{
            [capturer testFireRecovery];
            assert(capturer.starts == 1 && pending.stops == 0);
            capturer.deferStart = NO;
            [capturer captureStartedForStream:(SCStream *)pending generation:generation error:nil];
            assert(pending.stops == 1 && ![capturer testIsCapturing]);
            [capturer testFireRecovery];
            assert(capturer.starts == 1); // Stale success must await its own stop.
        }];
        CVPixelBufferRef pixels = MakePixels(32);
        Send(capturer, pending, pixels, SCFrameStatusComplete, CMTimeMake(1, 1));
        [capturer testSync:^{ assert(sink.timestamps.count == 0); }];
        [pending completeStop];
        [capturer testSync:^{
            assert(capturer.starts == (audio.boolValue ? 2 : 1));
            assert(!audio.boolValue || (capturer.observedPaused && [capturer testIsCapturing]));
        }];
        AssertPaused(capturer, audio.boolValue);
        assert(SetScreenCaptureDemand(YES, NO));
        [capturer testSync:^{}]; // Drain an audio-only stream's stop completion.
        [capturer testSync:^{
            [capturer testFireRecovery];
            assert(capturer.starts == (audio.boolValue ? 3 : 2));
            assert([capturer testIsCapturing] && !capturer.observedPaused);
        }];
        Send(capturer, capturer.latestStream, pixels, SCFrameStatusComplete, CMTimeMake(1, 1));
        [capturer testSync:^{ assert(sink.timestamps.count == 1); }];
        StopTestCapture(capturer);
        CVPixelBufferRelease(pixels);
    }
}

static void TestPauseInFlightStop(void) {
    CaptureSink *sink = [CaptureSink new];
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    [capturer startCaptureWithFPS:30 captureAudio:NO];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    FakeStream *retiring = capturer.latestStream;
    retiring.deferStop = YES;
    assert(SetScreenCaptureDemand(YES, YES));
    assert(retiring.stops == 1);
    assert(SetScreenCaptureDemand(YES, NO));
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 1); }];
    assert(SetScreenCaptureDemand(YES, YES)); // Latest intent wins before stop returns.
    [retiring completeStop];
    assert(RefreshScreenCapture());
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    AssertPaused(capturer, NO);
    [capturer testSync:^{ assert(capturer.starts == 1 && retiring.stops == 1); }];
    assert(SetScreenCaptureDemand(YES, NO));
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 2); }];
    StopTestCapture(capturer);
}

static void TestPausedStartupAndAudio(void) {
    assert(!RefreshScreenCapture());
    assert(SetScreenCaptureDemand(YES, YES) && IsScreenCaptureVideoPaused());
    CaptureSink *videoSink = [CaptureSink new];
    CaptureSink *audioSink = [CaptureSink new];
    RecoveryCapturer *video = [[RecoveryCapturer alloc] initWithDelegate:videoSink];
    RecoveryCapturer *audio = [[RecoveryCapturer alloc] initWithDelegate:audioSink];
    [video startCaptureWithFPS:30 captureAudio:NO];
    [audio startCaptureWithFPS:24 captureAudio:YES];
    AssertPaused(video, NO);
    [audio testSync:^{ [audio testFireRecovery]; assert(audio.starts == 1 && audio.observedPaused); }];
    AssertPaused(audio, YES);
    assert(video.wakes == 0 && audio.wakes == 0); // Global intent precedes registration.
    FakeStream *first = audio.latestStream;
    CVPixelBufferRef pixels = MakePixels(32);
    CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
    Method audioMethod = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
    IMP originalAudio = method_setImplementation(audioMethod, (IMP)AudioSpy);
    NSUInteger before = audioSamples;
    [audio stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 1);
    Send(audio, first, pixels, SCFrameStatusComplete, CMTimeMake(1, 1));
    NotifyDisplay(audio, NSWorkspaceScreensDidSleepNotification);
    NotifyDisplay(audio, NSWorkspaceScreensDidWakeNotification);
    NotifyDisplay(audio, NSWorkspaceScreensDidSleepNotification);
    [audio testSync:^{ assert(audio.starts == 1 && [audio testIsCapturing] && ![audio testHasTimers]); }];
    assert(first.stops == 0); // Screen sleep alone leaves healthy audio untouched.
    [audio stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 2);
    assert(RefreshScreenCapture()); // Refresh may replace audio, never enable video.
    [audio testSync:^{}];
    [audio testSync:^{ [audio testFireRecovery]; assert(audio.starts == 2 && audio.observedPaused); }];
    FakeStream *refreshed = audio.latestStream;
    assert(refreshed != first && first.stops == 1);
    [audio stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 2);
    [audio stream:(SCStream *)refreshed didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 3);
    Send(audio, refreshed, pixels, SCFrameStatusComplete, CMTimeMake(2, 1));
    AssertPaused(audio, YES);
    NotifyDisplay(audio, NSWorkspaceWillSleepNotification);
    [audio testSync:^{ assert(![audio testIsCapturing] && ![audio testHasTimers]); }];
    assert(RefreshScreenCapture()); // Intent only while the whole system sleeps.
    NotifyDisplay(audio, NSWorkspaceScreensDidWakeNotification);
    [audio testSync:^{ [audio testFireRecovery]; assert(audio.starts == 2 && ![audio testHasTimers]); }];
    [audio stream:(SCStream *)refreshed didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 3); // System sleep fences even audio callbacks.
    NotifyDisplay(audio, NSWorkspaceScreensDidSleepNotification);
    NotifyDisplay(audio, NSWorkspaceDidWakeNotification);
    [audio testSync:^{ [audio testFireRecovery]; assert(audio.starts == 3 && audio.observedPaused); }];
    FakeStream *second = audio.latestStream;
    assert(refreshed != second && refreshed.stops == 1);
    [audio stream:(SCStream *)refreshed didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 3);
    [audio stream:(SCStream *)second didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 4); // Audio can recover while the screen stays asleep.
    Send(audio, second, pixels, SCFrameStatusComplete, CMTimeMake(2, 1));
    AssertPaused(video, NO);
    AssertPaused(audio, YES);
    [audio testSync:^{ assert(audioSink.timestamps.count == 0 && ![audio testHasTimers]); }];
    assert(SetScreenCaptureDemand(YES, NO));
    [audio testSync:^{
        [audio testFireRecovery];
        assert(audio.starts == 4 && ![audio testHasTimers] && ![audio testHasVideoOutput]);
    }];
    [video testSync:^{ [video testFireRecovery]; assert(video.starts == 0 && ![video testHasTimers]); }];
    NotifyDisplay(audio, NSWorkspaceScreensDidWakeNotification);
    [audio testSync:^{ [audio testFireRecovery]; assert(audio.starts == 5 && !audio.observedPaused && [audio testHasVideoOutput]); }];
    [video testSync:^{ [video testFireRecovery]; assert(video.starts == 1 && !video.observedPaused); }];
    assert(audio.wakes == 0 && video.wakes == 0);
    StopTestCapture(video);
    StopTestCapture(audio);
    assert(!RefreshScreenCapture());
    method_setImplementation(audioMethod, originalAudio);
    CFRelease(sample);
    CVPixelBufferRelease(pixels);
}

// Unconfigured audio must remain distinguishable from an explicit disable.
// Never reset intent while a live fixture could observe it.
static void ResetSharedIntent(void) {
    NSHashTable *registry = SCKLiveCapturers();
    @synchronized (registry) {
        assert(registry.allObjects.count == 0);
        SCKHasConnectedClient = YES;
        SCKVideoPaused = NO;
        SCKAudioConfigured = NO;
        SCKAudioEnabled = NO;
    }
}

static void RunIsolatedTest(void (*test)(void)) {
    ResetSharedIntent();
    test();
    ResetSharedIntent();
}

// Exercise the cold process default before the connected fixtures reset intent.
static void TestPendingConnection(void) {
    assert(IsScreenCaptureVideoPaused());
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
    [capturer startCaptureWithFPS:30 captureAudio:YES];
    AssertPaused(capturer, NO);
    assert(SetScreenCaptureAudioEnabled(NO));
    assert(SetScreenCaptureAudioEnabled(YES));
    assert(RefreshScreenCapture());
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 0 && capturer.wakes == 0 && ![capturer testHasTimers]);
    }];

    assert(SetScreenCaptureDemand(YES, YES));
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 1 && capturer.wakes == 0);
        assert([capturer testHasAudioStream] && ![capturer testHasVideoOutput]);
    }];
    // A replacement peer can reuse tracks, not the departing peer's audio.
    assert(SetScreenCaptureDemand(NO, YES));
    AssertPaused(capturer, NO);
    assert(capturer.latestStream.stops == 1);
    assert(SetScreenCaptureDemand(YES, NO));
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 2 && capturer.wakes == 1);
        assert([capturer testHasAudioStream] && [capturer testHasVideoOutput]);
    }];
    assert(SetScreenCaptureDemand(NO, YES));
    AssertPaused(capturer, NO);
    StopTestCapture(capturer);
    ResetSharedIntent();
}

static void TestAudioIntentBeforeStartup(void) {
    for (NSNumber *enabled in @[@NO, @YES]) {
        ResetSharedIntent();
        assert(SetScreenCaptureDemand(YES, YES));
        CaptureSink *sink = [CaptureSink new];
        RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
        // Queue startup, then set intent before registration can execute. The
        // explicit native choice must override the opposite audio constraint.
        [capturer testSync:^{
            [capturer startCaptureWithFPS:24 captureAudio:!enabled.boolValue];
            assert(SetScreenCaptureAudioEnabled(enabled.boolValue));
        }];
        [capturer testSync:^{
            assert([capturer testAudioRequested] == enabled.boolValue);
            [capturer testFireRecovery];
            assert(capturer.starts == (enabled.boolValue ? 1 : 0));
            assert([capturer testHasAudioStream] == enabled.boolValue);
        }];
        AssertPaused(capturer, enabled.boolValue);
        assert(capturer.wakes == 0);
        StopTestCapture(capturer);
    }
}

static void TestLiveAudioIntent(void) {
    CaptureSink *sink = [CaptureSink new];
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    RecoveryCapturer *other = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
    assert(SetScreenCaptureAudioEnabled(YES));
    [capturer startCaptureWithFPS:30 captureAudio:NO];
    [other startCaptureWithFPS:24 captureAudio:NO];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    [other testSync:^{ [other testFireRecovery]; }];
    FakeStream *first = capturer.latestStream;
    FakeStream *otherFirst = other.latestStream;
    CVPixelBufferRef pixels = MakePixels(32);
    CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
    Method audioMethod = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
    IMP originalAudio = method_setImplementation(audioMethod, (IMP)AudioSpy);
    NSUInteger before = audioSamples;
    [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 1);

    // Fence even before a busy video queue can process the setter. The setter
    // itself waits for invalidation before reporting intent accepted.
    dispatch_semaphore_t disabled = dispatch_semaphore_create(0);
    [capturer testSync:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            assert(SetScreenCaptureAudioEnabled(NO));
            dispatch_semaphore_signal(disabled);
        });
        int64_t deadline = SCKMonotonicTimeNs() + NSEC_PER_SEC;
        while (SCKDesiredAudio(YES)) {
            assert(SCKMonotonicTimeNs() < deadline);
            [NSThread sleepForTimeInterval:0.001];
        }
        [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == before + 1);
    }];
    assert(dispatch_semaphore_wait(disabled, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    [capturer testSync:^{
        assert(![capturer testAudioRequested] && ![capturer testHasAudioStream]);
        [capturer testFireRecovery];
        assert(capturer.starts == 2 && [capturer testIsCapturing] && !capturer.observedPaused);
    }];
    [other testSync:^{
        [other testFireRecovery];
        assert(other.starts == 2 && ![other testAudioRequested] && ![other testHasAudioStream]);
    }];
    assert(first.stops == 1 && otherFirst.stops == 1);
    FakeStream *videoOnly = capturer.latestStream;
    Send(capturer, videoOnly, pixels, SCFrameStatusComplete, CMTimeMake(1, 1));
    [capturer testSync:^{ assert(sink.timestamps.count == 1); }];
    [capturer stream:(SCStream *)videoOnly didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 1);
    assert(SetScreenCaptureAudioEnabled(NO)); // Idempotent video-only request.
    [capturer testSync:^{ assert(capturer.starts == 2 && ![capturer testRecoveryPending]); }];
    assert(SetScreenCaptureAudioEnabled(YES));
    [capturer testSync:^{}];
    [other testSync:^{}];
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 3 && [capturer testHasAudioStream] && !capturer.observedPaused);
    }];
    [other testSync:^{ [other testFireRecovery]; assert(other.starts == 3 && [other testHasAudioStream]); }];
    [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    [capturer stream:(SCStream *)videoOnly didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 1);
    [capturer stream:(SCStream *)capturer.latestStream didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 2);
    assert(capturer.wakes == 1 && other.wakes == 1);
    StopTestCapture(capturer);
    StopTestCapture(other);
    assert(SetScreenCaptureAudioEnabled(NO) && SetScreenCaptureAudioEnabled(YES));
    // A snapshot retained by a concurrent setter must not restart a stopped
    // capturer, even when its cached audio demand differs from current intent.
    [capturer applyAudioIntent];
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 3 && ![capturer testDesired]); }];
    method_setImplementation(audioMethod, originalAudio);
    CFRelease(sample);
    CVPixelBufferRelease(pixels);
}

static void TestAudioDisableInFlight(void) {
    for (NSNumber *paused in @[@NO, @YES]) {
        ResetSharedIntent();
        assert(SetScreenCaptureDemand(YES, paused.boolValue));
        assert(SetScreenCaptureAudioEnabled(YES));
        RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
        capturer.deferStart = YES;
        [capturer startCaptureWithFPS:24 captureAudio:NO];
        __block NSUInteger generation;
        [capturer testSync:^{ [capturer testFireRecovery]; generation = [capturer testGeneration]; }];
        FakeStream *pending = capturer.latestStream;
        pending.deferStop = YES;
        assert(SetScreenCaptureAudioEnabled(NO));
        [capturer testSync:^{
            assert(![capturer testAudioRequested] && ![capturer testHasAudioStream]);
            [capturer testFireRecovery];
            assert(capturer.starts == 1 && pending.stops == 0);
            capturer.deferStart = NO;
            [capturer captureStartedForStream:(SCStream *)pending generation:generation error:nil];
            assert(pending.stops == 1 && ![capturer testIsCapturing]);
            [capturer testFireRecovery];
            assert(capturer.starts == 1); // Must wait for the old start's stop.
        }];
        [pending completeStop];
        [capturer testSync:^{
            assert(capturer.starts == (paused.boolValue ? 1 : 2));
            assert(![capturer testHasAudioStream]);
            assert([capturer testIsCapturing] == !paused.boolValue);
        }];
        if (paused.boolValue) {
            AssertPaused(capturer, NO);
            assert(RefreshScreenCapture());
            NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
            NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
            [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 1); }];
            AssertPaused(capturer, NO);
        }
        assert(SetScreenCaptureAudioEnabled(YES));
        [capturer testSync:^{}];
        [capturer testSync:^{
            [capturer testFireRecovery];
            assert(capturer.starts == (paused.boolValue ? 2 : 3));
            assert([capturer testHasAudioStream] && [capturer testIsCapturing]);
            assert(capturer.observedPaused == paused.boolValue);
        }];
        StopTestCapture(capturer);
    }
}

// Exercise the real getDisplayMedia track construction with fake SCK startup.
// No peer connection is created, so neither screen nor microphone permission
// is requested. Only SCStream is replaced, never the negotiated audio source.
@interface DisplayMediaFixture : NSObject
@property(nonatomic) RTCPeerConnectionFactory *peerConnectionFactory;
@property(nonatomic) NSMutableDictionary *videoCapturerStopHandlers;
@property(nonatomic) NSMutableDictionary *localStreams;
@property(nonatomic) NSMutableDictionary *localTracks;
@end
@implementation DisplayMediaFixture
@end

static SCKCursorHiddenCapturer *observedDisplayCapturer;
static IMP originalDisplayStart;
static void ObserveDisplayStart(id self, SEL selector, NSInteger fps, BOOL audio) {
    observedDisplayCapturer = self;
    ((void (*)(id, SEL, NSInteger, BOOL))originalDisplayStart)(self, selector, fps, audio);
}
static void FakeDisplayStart(id self, SEL selector, NSInteger fps, NSUInteger generation) {
    FakeStream *stream = [FakeStream new];
    [self testBeginStream:stream];
    [self captureStartedForStream:(SCStream *)stream generation:generation error:nil];
}

static void TestDormantAudioTrack(void) {
    Method start = class_getInstanceMethod([SCKCursorHiddenCapturer class], @selector(startCaptureWithFPS:captureAudio:));
    Method asyncStart = class_getInstanceMethod([SCKCursorHiddenCapturer class], @selector(startCaptureAsyncWithFPS:generation:));
    originalDisplayStart = method_setImplementation(start, (IMP)ObserveDisplayStart);
    IMP originalAsync = method_setImplementation(asyncStart, (IMP)FakeDisplayStart);
    // Constraint, configured, desired. Both fallback and explicit intent are
    // reflected in the result's initial enabled state, including audio:false.
    for (NSArray<NSNumber *> *choice in @[@[@NO, @NO, @NO], @[@YES, @NO, @YES],
                                         @[@YES, @YES, @NO], @[@NO, @YES, @YES]]) {
        ResetSharedIntent();
        assert(SetScreenCaptureDemand(NO, YES));
        if (choice[1].boolValue) assert(SetScreenCaptureAudioEnabled(choice[2].boolValue));
        DisplayMediaFixture *plugin = [DisplayMediaFixture new];
        plugin.peerConnectionFactory = [RTCPeerConnectionFactory new];
        plugin.videoCapturerStopHandlers = [NSMutableDictionary dictionary];
        plugin.localStreams = [NSMutableDictionary dictionary];
        plugin.localTracks = [NSMutableDictionary dictionary];
        __block NSDictionary *response;
        getDisplayMediaWithCursorHidden(plugin, @{@"audio": choice[0]}, ^(id value) { response = value; });
        SCKCursorHiddenCapturer *capturer = observedDisplayCapturer;
        assert(capturer && response);
        RTCMediaStream *stream = plugin.localStreams[response[@"streamId"]];
        assert(stream.audioTracks.count == 1 && stream.videoTracks.count == 1);
        RTCAudioTrack *track = stream.audioTracks.firstObject;
        RTCAudioSource *source = track.source;
        NSString *trackID = track.trackId;
        assert(track.isEnabled == choice[2].boolValue);
        assert([response[@"audioTracks"][0][@"enabled"] boolValue] == choice[2].boolValue);
        AssertPaused(capturer, NO); // Both tracks exist before either output may start.
        assert(SetScreenCaptureDemand(YES, YES));
        __block FakeStream *initialStream;
        [capturer testSync:^{ [capturer testFireRecovery]; initialStream = [capturer testCurrentStream]; }];
        assert((initialStream != nil) == choice[2].boolValue);
        assert(SetScreenCaptureAudioEnabled(NO));
        assert(!initialStream || initialStream.stops == 1);
        track.isEnabled = NO; // Dart's side of the two-part toggle.
        AssertPaused(capturer, NO);
        assert(SetScreenCaptureAudioEnabled(NO));
        assert(RefreshScreenCapture());
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceScreensDidWakeNotification object:nil];
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceDidWakeNotification object:nil];
        [capturer testSync:^{ [capturer testFireRecovery]; }];
        [NSThread sleepForTimeInterval:0.35];
        AssertPaused(capturer, NO); // No audio-only restart from wake/refresh.
        assert(SetScreenCaptureAudioEnabled(YES));
        assert(!track.isEnabled); // Native intent does not change Dart's track gate.
        track.isEnabled = YES;
        __block FakeStream *audioOnly;
        [capturer testSync:^{
            [capturer testFireRecovery];
            assert([capturer testIsCapturing] && [capturer testHasAudioStream]);
            audioOnly = [capturer testCurrentStream];
        }];
        AssertPaused(capturer, YES);
        Method audioMethod = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
        IMP originalAudio = method_setImplementation(audioMethod, (IMP)AudioSpy);
        CVPixelBufferRef pixels = MakePixels(32);
        CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
        // Exercise both actual getDisplayMedia track identities across errors,
        // including audio delivered by replacement streams into the same ADM.
        for (NSNumber *paused in @[@YES, @NO]) {
            assert(SetScreenCaptureDemand(YES, paused.boolValue));
            [capturer testSync:^{}];
            [capturer testSync:^{ [capturer testFireRecovery]; audioOnly = [capturer testCurrentStream]; }];
            NSInteger code = SCStreamErrorInternalError;
            if (@available(macOS 15.0, *)) code = SCStreamErrorSystemStoppedStream;
            [capturer stream:(SCStream *)audioOnly didStopWithError:
                [NSError errorWithDomain:SCStreamErrorDomain code:code userInfo:nil]];
            [capturer testSync:^{}];
            [capturer testSync:^{ [capturer testFireRecovery]; }];
            __block FakeStream *replacement;
            [capturer testSync:^{
                replacement = [capturer testCurrentStream];
                assert(replacement && replacement != audioOnly && [capturer testIsCapturing]);
                assert([capturer testHasVideoOutput] == !paused.boolValue);
            }];
            NSUInteger before = audioSamples;
            [capturer stream:(SCStream *)audioOnly didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
            assert(audioSamples == before);
            [capturer stream:(SCStream *)replacement didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
            assert(audioSamples == before + 1);
            assert(stream.audioTracks.firstObject == track && track.source == source);
            assert(stream.audioTracks.count == 1 && stream.videoTracks.count == 1);
        }
        assert(SetScreenCaptureDemand(YES, YES));
        [capturer testSync:^{}];
        [capturer testSync:^{ [capturer testFireRecovery]; audioOnly = [capturer testCurrentStream]; }];
        method_setImplementation(audioMethod, originalAudio);
        CFRelease(sample);
        CVPixelBufferRelease(pixels);
        assert(stream.audioTracks.firstObject == track && track.source == source);
        assert([track.trackId isEqualToString:trackID] && track.readyState == RTCMediaStreamTrackStateLive);
        assert(SetScreenCaptureAudioEnabled(NO));
        AssertPaused(capturer, NO); // Disabling a live audio-only stream fully stops it.
        assert(audioOnly.stops == 1);
        StopTestCapture(capturer);
        observedDisplayCapturer = nil;
    }
    method_setImplementation(start, originalDisplayStart);
    method_setImplementation(asyncStart, originalAsync);
}

static NSError *SCError(NSInteger code) {
    return [NSError errorWithDomain:SCStreamErrorDomain code:code userInfo:nil];
}

static NSError *SystemStopError(void) {
    if (@available(macOS 15.0, *)) return SCError(SCStreamErrorSystemStoppedStream);
    return SCError(SCStreamErrorInternalError);
}

static void StopWithError(RecoveryCapturer *capturer, NSError *error) {
    [capturer stream:(SCStream *)capturer.latestStream didStopWithError:error];
    [capturer testSync:^{}];
    [capturer testSync:^{}]; // Drain the retirement barrier too.
}

static void TestAutomaticSystemStopRecovery(void) {
    for (NSNumber *paused in @[@NO, @YES]) {
        ResetSharedIntent();
        assert(SetScreenCaptureDemand(YES, paused.boolValue));
        CaptureSink *sink = [CaptureSink new];
        RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
        [capturer startCaptureWithFPS:24 captureAudio:YES];
        [capturer testSync:^{ [capturer testFireRecovery]; }];
        FakeStream *first = capturer.latestStream;
        CVPixelBufferRef pixels = MakePixels(32);
        CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
        Method method = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
        IMP original = method_setImplementation(method, (IMP)AudioSpy);
        NSUInteger before = audioSamples;
        [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        StopWithError(capturer, SystemStopError());
        [capturer testSync:^{
            assert([capturer testRecoveryPending] && ![capturer testHasReplay]);
            assert(capturer.recoveryDelayNs == 500 * NSEC_PER_MSEC);
        }];
        [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == before + 1);
        // No wake, refresh, or synthetic timer firing: exercise the real timer.
        [NSThread sleepForTimeInterval:0.65];
        [capturer testSync:^{
            assert(capturer.starts == 2 && [capturer testIsCapturing]);
            assert([capturer testHasVideoOutput] == !paused.boolValue);
            assert([capturer testVideoPaused] == paused.boolValue);
        }];
        FakeStream *replacement = capturer.latestStream;
        assert(replacement != first && first.stops == 1);
        [capturer stream:(SCStream *)replacement didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == before + 2);
        [capturer stream:(SCStream *)first didStopWithError:SystemStopError()];
        [capturer testSync:^{ assert(![capturer testRecoveryPending] && [capturer testIsCapturing]); }];
        assert(capturer.wakes == (paused.boolValue ? 0 : 1));
        StopTestCapture(capturer);
        method_setImplementation(method, original);
        CFRelease(sample);
        CVPixelBufferRelease(pixels);
    }
}

static void TestUserStopRequiresExplicitRefresh(void) {
    for (NSNumber *code in @[@(SCStreamErrorUserStopped), @(SCStreamErrorUserDeclined)]) {
        RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
        [capturer startCaptureWithFPS:24 captureAudio:YES];
        [capturer testSync:^{ [capturer testFireRecovery]; }];
        FakeStream *first = capturer.latestStream;
        CVPixelBufferRef pixels = MakePixels(32);
        CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
        Method method = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
        IMP original = method_setImplementation(method, (IMP)AudioSpy);
        NSUInteger before = audioSamples;
        [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == before + 1);
        StopWithError(capturer, SCError(code.integerValue));
        [capturer testSync:^{ assert(![capturer testHasTimers] && ![capturer testRecoveryPending]); }];
        [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == before + 1);
        // Neither passive sleep nor either kind of wake may undo user intent.
        for (NSString *notification in @[NSWorkspaceScreensDidSleepNotification,
                                         NSWorkspaceScreensDidWakeNotification, NSWorkspaceWillSleepNotification,
                                         NSWorkspaceDidWakeNotification]) {
            NotifyDisplay(capturer, notification);
            [capturer testSync:^{
                [capturer testFireRecovery];
                assert([capturer testDesired] && ![capturer testIsCapturing]);
                assert(![capturer testHasAudioStream] && ![capturer testHasTimers]);
                assert(![capturer testRecoveryPending] && capturer.starts == 1 && capturer.wakes == 1);
            }];
            [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
            assert(audioSamples == before + 1 && first.stops == 1);
        }
        assert(RefreshScreenCapture());
        [capturer testSync:^{
            [capturer testFireRecovery];
            assert(capturer.starts == 2 && [capturer testIsCapturing]);
            assert([capturer testHasAudioStream] && [capturer testRetryAttempts] == 0);
        }];
        FakeStream *replacement = capturer.latestStream;
        assert(replacement != first);
        [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == before + 1);
        [capturer stream:(SCStream *)replacement didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == before + 2);
        StopTestCapture(capturer);
        method_setImplementation(method, original);
        CFRelease(sample);
        CVPixelBufferRelease(pixels);
    }
}

static void TestTransientFailureBudget(void) {
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
    [capturer startCaptureWithFPS:30 captureAudio:YES];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    // Every retry starts successfully and then fails again. Startup must NOT
    // reset the budget or turn this into an endless 500ms restart loop.
    for (NSUInteger attempt = 0; attempt < 5; ++attempt) {
        StopWithError(capturer, SystemStopError());
        [capturer testSync:^{
            assert([capturer testRetryAttempts] == attempt + 1);
            assert(capturer.recoveryDelayNs == (int64_t)((500 * NSEC_PER_MSEC) << attempt));
            [capturer testFireRecovery];
            assert(capturer.starts == attempt + 2 && [capturer testIsCapturing]);
        }];
    }
    StopWithError(capturer, SystemStopError());
    [capturer testSync:^{
        assert(![capturer testRecoveryPending] && ![capturer testHasTimers]);
        [capturer testFireRecovery];
        assert(capturer.starts == 6 && [capturer testRetryAttempts] == 5);
    }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidSleepNotification);
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 6 && [capturer testRetryAttempts] == 5);
        assert(![capturer testRecoveryPending] && ![capturer testHasTimers]);
        assert(![capturer testIsCapturing] && ![capturer testHasAudioStream]);
    }]; // Screen sleep must not grant a sixth transient retry, even for audio.
    assert(RefreshScreenCapture());
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert(capturer.starts == 7 && [capturer testRetryAttempts] == 0);
        assert([capturer testIsCapturing] && ![capturer testHasVideoOutput]);
    }];
    StopWithError(capturer, SystemStopError());
    [capturer testSync:^{
        assert(capturer.recoveryDelayNs == 500 * NSEC_PER_MSEC);
        [capturer testFireRecovery];
        [capturer testSustainedHealth]; // Virtual elapsed time; no 30s wall wait.
    }];
    StopWithError(capturer, SystemStopError());
    [capturer testSync:^{ assert([capturer testRetryAttempts] == 1 && capturer.recoveryDelayNs == 500 * NSEC_PER_MSEC); }];
    StopTestCapture(capturer);

    // Failures of lookup/start during recovery must advance the same budget.
    for (NSNumber *lookup in @[@YES, @NO]) {
        capturer = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
        capturer.failLookup = lookup.boolValue;
        capturer.lookupError = SCError(SCStreamErrorFailedApplicationConnectionInterrupted);
        capturer.startError = SCError(SCStreamErrorFailedToStartAudioCapture);
        [capturer startCaptureWithFPS:24 captureAudio:YES];
        for (NSUInteger attempt = 0; attempt < 6; ++attempt) {
            [capturer testSync:^{}];
            [capturer testSync:^{
                [capturer testFireRecovery];
                assert(capturer.starts == attempt + 1);
                assert([capturer testRecoveryPending] == (attempt < 5));
                assert([capturer testRetryAttempts] == MIN(attempt + 1, 5UL));
            }];
        }
        assert(RefreshScreenCapture());
        capturer.failLookup = NO;
        capturer.startError = nil;
        [capturer testSync:^{ [capturer testFireRecovery]; assert([capturer testIsCapturing]); }];
        StopTestCapture(capturer);
    }
}

static void TestRetryAllowlistAndCancellation(void) {
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
    [capturer startCaptureWithFPS:30 captureAudio:YES];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    NSArray<NSError *> *permanent = @[
        SCError(SCStreamErrorUserStopped), SCError(SCStreamErrorUserDeclined),
        SCError(SCStreamErrorMissingEntitlements), SCError(SCStreamErrorInvalidParameter),
        SCError(-9999), [NSError errorWithDomain:@"other" code:-3821 userInfo:nil]];
    for (NSError *error in permanent) {
        StopWithError(capturer, error);
        [capturer testSync:^{ assert(![capturer testRecoveryPending] && ![capturer testHasTimers]); }];
        assert(RefreshScreenCapture());
        [capturer testSync:^{ [capturer testFireRecovery]; }];
    }
    for (NSNumber *code in @[@(SCStreamErrorInternalError), @(SCStreamErrorFailedToStart),
                             @(SCStreamErrorFailedApplicationConnectionInvalid),
                             @(SCStreamErrorFailedApplicationConnectionInterrupted),
                             @(SCStreamErrorFailedToStartAudioCapture)]) {
        StopWithError(capturer, SCError(code.integerValue));
        [capturer testSync:^{ assert([capturer testRecoveryPending]); [capturer testFireRecovery]; }];
    }
    assert(RefreshScreenCapture());
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    StopWithError(capturer, SystemStopError());
    NotifyDisplay(capturer, NSWorkspaceWillSleepNotification);
    [capturer testSync:^{ assert(![capturer testHasTimers] && ![capturer testRecoveryPending]); }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    [capturer testSync:^{ [capturer testFireRecovery]; assert(![capturer testHasTimers] && ![capturer testIsCapturing]); }];
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    [capturer testSync:^{ [capturer testFireRecovery]; assert([capturer testIsCapturing] && [capturer testRetryAttempts] == 0); }];
    StopWithError(capturer, SystemStopError());
    assert(SetScreenCaptureDemand(YES, YES));
    assert(SetScreenCaptureAudioEnabled(NO));
    [capturer testSync:^{
        assert(![capturer testHasTimers] && ![capturer testRecoveryPending]);
        [capturer testFireRecovery];
        assert(![capturer testIsCapturing]);
    }];
    assert(SetScreenCaptureAudioEnabled(YES));
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    StopWithError(capturer, SystemStopError());
    StopTestCapture(capturer);
    [NSThread sleepForTimeInterval:0.6];
    [capturer testSync:^{ assert(![capturer testHasTimers] && ![capturer testIsCapturing]); }];
}

// Replace only the content lookup; this exercises the production asynchronous
// lookup failure handler (rather than the RecoveryCapturer's fake startup).
static NSUInteger failedLookupCalls;
static void FailShareableLookup(id self, SEL selector, BOOL excludeDesktop, BOOL onScreen,
                               void (^completion)(SCShareableContent *, NSError *)) {
    ++failedLookupCalls;
    completion(nil, SCError(SCStreamErrorFailedApplicationConnectionInvalid));
}

static void TestProductionLookupRetries(void) {
    Method lookup = class_getClassMethod([SCShareableContent class],
        @selector(getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:));
    IMP original = method_setImplementation(lookup, (IMP)FailShareableLookup);
    // Global video pause prevents even the initial user-activity assertion.
    assert(SetScreenCaptureDemand(YES, YES));
    SCKCursorHiddenCapturer *capturer = [[SCKCursorHiddenCapturer alloc] initWithDelegate:[CaptureSink new]];
    [capturer startCaptureWithFPS:24 captureAudio:YES];
    NSUInteger before = failedLookupCalls;
    for (NSUInteger attempt = 0; attempt < 6; ++attempt) {
        [capturer testSync:^{ [capturer testFireRecovery]; }];
        [capturer testSync:^{
            assert(failedLookupCalls == before + attempt + 1);
            assert([capturer testRetryAttempts] == MIN(attempt + 1, 5UL));
            assert([capturer testRecoveryPending] == (attempt < 5));
        }];
    }
    StopTestCapture(capturer);
    method_setImplementation(lookup, original);
}

static void TestErrorDuringPendingStart(void) {
    // Stale start succeeds, fails, or races explicit shutdown after didStop.
    for (NSNumber *mode in @[@0, @1, @2]) {
        RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:[CaptureSink new]];
        capturer.deferStart = YES;
        [capturer startCaptureWithFPS:30 captureAudio:YES];
        __block NSUInteger generation;
        [capturer testSync:^{ [capturer testFireRecovery]; generation = [capturer testGeneration]; }];
        FakeStream *pending = capturer.latestStream;
        pending.deferStop = YES;
        StopWithError(capturer, SystemStopError());
        [capturer stream:(SCStream *)pending didStopWithError:SystemStopError()];
        dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
        if (mode.intValue == 2) {
            [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
            [capturer testSync:^{}];
            assert(dispatch_semaphore_wait(stopped, DISPATCH_TIME_NOW) != 0);
        }
        [capturer testSync:^{
            [capturer testFireRecovery];
            assert(capturer.starts == 1 && pending.stops == 0 && [capturer testRetryAttempts] == 1);
            capturer.deferStart = NO;
            [capturer captureStartedForStream:(SCStream *)pending generation:generation
                                       error:mode.intValue == 1 ? SCError(SCStreamErrorFailedToStart) : nil];
            assert(pending.stops == 1 && capturer.starts == 1);
        }];
        [pending completeStop];
        if (mode.intValue == 2) {
            assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
            [capturer testSync:^{
                assert(capturer.starts == 1 && ![capturer testIsCapturing] && ![capturer testHasTimers]);
            }];
        } else {
            [capturer testSync:^{ assert(capturer.starts == 2 && [capturer testIsCapturing] && [capturer testRetryAttempts] == 1); }];
            StopTestCapture(capturer);
        }
    }
}

static void TestSuspendedAVDisplaySleep(void) {
    CaptureSink *sink = [CaptureSink new];
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    [capturer startCaptureWithFPS:24 captureAudio:YES];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    FakeStream *first = capturer.latestStream;
    CVPixelBufferRef pixels = MakePixels(32);
    CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
    Method method = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
    IMP original = method_setImplementation(method, (IMP)AudioSpy);
    Send(capturer, first, pixels, SCFrameStatusComplete, CMTimeMake(10, 1));
    Send(capturer, first, pixels, SCFrameStatusSuspended, CMTimeMake(10, 1));
    [capturer testSync:^{
        assert([capturer testIsCapturing] && [capturer testCurrentAudioStream] == first);
        assert(capturer.starts == 1 && first.stops == 0 && ![capturer testHasReplay]);
    }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidSleepNotification);
    NotifyDisplay(capturer, NSWorkspaceScreensDidSleepNotification); // Duplicate notifications are harmless.
    [capturer testSync:^{
        [capturer testFireRecovery];
        assert([capturer testIsCapturing] && [capturer testCurrentStream] == first);
        assert([capturer testCurrentAudioStream] == first && capturer.starts == 1 && first.stops == 0);
        assert(![capturer testHasTimers] && ![capturer testRecoveryPending]);
    }];
    NSUInteger before = audioSamples;
    [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 1); // Suspended video is not evidence of dead audio.
    Send(capturer, first, pixels, SCFrameStatusComplete, CMTimeMake(11, 1));
    [capturer testSync:^{ assert(sink.timestamps.count == 1 && ![capturer testHasReplay]); }];
    StopTestCapture(capturer);
    method_setImplementation(method, original);
    CFRelease(sample);
    CVPixelBufferRelease(pixels);
}

static void TestActiveAVDisplaySleep(void) {
    CaptureSink *sink = [CaptureSink new];
    RecoveryCapturer *capturer = [[RecoveryCapturer alloc] initWithDelegate:sink];
    [capturer startCaptureWithFPS:24 captureAudio:YES];
    [capturer testSync:^{ [capturer testFireRecovery]; }];
    FakeStream *first = capturer.latestStream;
    CVPixelBufferRef pixels = MakePixels(32);
    CMSampleBufferRef sample = MakeSample(pixels, SCFrameStatusIdle, CMTimeMake(1, 1));
    Method method = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
    IMP original = method_setImplementation(method, (IMP)AudioSpy);
    Send(capturer, first, pixels, SCFrameStatusComplete, CMTimeMake(10, 1));
    NotifyDisplay(capturer, NSWorkspaceScreensDidSleepNotification);
    [capturer testSync:^{ assert([capturer testIsCapturing] && ![capturer testHasReplay] && first.stops == 0); }];
    NSUInteger before = audioSamples;
    [capturer stream:(SCStream *)first didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 1);
    Send(capturer, first, pixels, SCFrameStatusComplete, CMTimeMake(11, 1));
    [capturer testSync:^{ [capturer testReplay]; assert(sink.timestamps.count == 1 && ![capturer testHasReplay]); }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    [capturer testSync:^{ assert(capturer.starts == 1 && first.stops == 0); }];
    StopWithError(capturer, SystemStopError());
    __block dispatch_source_t pendingRetry;
    __block NSUInteger retryGeneration;
    [capturer testSync:^{
        pendingRetry = [capturer testRecoveryTimer];
        retryGeneration = [capturer testGeneration];
        assert(pendingRetry && [capturer testRecoveryPending] && [capturer testRetryAttempts] == 1);
        assert(capturer.recoveryDelayNs == 500 * NSEC_PER_MSEC);
    }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidSleepNotification);
    [capturer testSync:^{
        assert([capturer testRecoveryTimer] == pendingRetry && [capturer testRecoveryPending]);
        assert([capturer testGeneration] == retryGeneration && [capturer testRetryAttempts] == 1);
        assert(capturer.starts == 1 && first.stops == 1);
        [capturer testFireRecovery];
        assert(capturer.starts == 2 && [capturer testIsCapturing]);
        assert(![capturer testVideoPaused] && ![capturer testHasVideoOutput]);
    }];
    FakeStream *audioOnly = capturer.latestStream;
    [capturer stream:(SCStream *)audioOnly didOutputSampleBuffer:sample ofType:SCStreamOutputTypeAudio];
    assert(audioSamples == before + 2);
    Send(capturer, audioOnly, pixels, SCFrameStatusComplete, CMTimeMake(12, 1));
    [capturer testSync:^{ assert(sink.timestamps.count == 1 && ![capturer testHasReplay]); }];
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    NotifyDisplay(capturer, NSWorkspaceDidWakeNotification);
    [capturer testSync:^{ [capturer testFireRecovery]; assert(capturer.starts == 3 && [capturer testHasVideoOutput]); }];
    assert(audioOnly.stops == 1);
    NotifyDisplay(capturer, NSWorkspaceScreensDidWakeNotification);
    [capturer testSync:^{ assert(capturer.starts == 3 && ![capturer testRecoveryPending]); }];
    Send(capturer, capturer.latestStream, pixels, SCFrameStatusComplete, CMTimeMake(1, 1));
    [capturer testSync:^{ assert(sink.timestamps.count == 2); AssertMillisecondOrder(sink.timestamps); }];
    assert(capturer.wakes == 1);
    StopTestCapture(capturer);
    method_setImplementation(method, original);
    CFRelease(sample);
    CVPixelBufferRelease(pixels);
}

int main(void) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {} else { return 77; }
        TestPendingConnection();
        CaptureSink *sink = [CaptureSink new];
        SCKCursorHiddenCapturer *capturer = [[SCKCursorHiddenCapturer alloc] initWithDelegate:sink];
        FakeStream *stream = [FakeStream new];
        __block NSUInteger generation;
        [capturer testSync:^{ generation = [capturer testInstallStream:stream]; }];
        CVPixelBufferRef pixels = NULL;
        assert(CVPixelBufferCreate(NULL, 64, 48, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  NULL, &pixels) == kCVReturnSuccess);
        // Initialize NV12 so conversion is deterministic and sanitizer-friendly.
        CVPixelBufferLockBaseAddress(pixels, 0);
        for (size_t plane = 0; plane < CVPixelBufferGetPlaneCount(pixels); ++plane) {
            memset(CVPixelBufferGetBaseAddressOfPlane(pixels, plane), plane ? 128 : 16,
                   CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane));
        }
        CVPixelBufferUnlockBaseAddress(pixels, 0);

        assert(SCKIdleIntervalNs == 200 * NSEC_PER_MSEC); // 5 FPS idle cadence.
        CMTime pts = CMTimeMake(10000000000LL, NSEC_PER_SEC);
        Send(capturer, stream, pixels, SCFrameStatusComplete, pts);
        [capturer testSync:^{
            assert(sink.timestamps.count == 1); // Fresh frames don't wait for timer.
            assert(sink.timestamps.lastObject.longLongValue == pts.value);
            assert([sink.lastBuffer isKindOfClass:[RTCCVPixelBuffer class]]);
        }];
        Send(capturer, stream, pixels, SCFrameStatusIdle, pts);
        [capturer testSync:^{
            assert(sink.timestamps.count == 1); // Idle SCK samples aren't pictures.
            [capturer testReplayBeforeIdle];
            assert(sink.timestamps.count == 1); // Not a continuous duplicate loop.
            [capturer testReplay];
            assert(sink.timestamps.count == 2);
            assert(sink.timestamps.lastObject.longLongValue == pts.value + SCKIdleIntervalNs);
            assert(![sink.lastBuffer isKindOfClass:[RTCCVPixelBuffer class]]);
            assert(sink.lastBuffer.width == 64 && sink.lastBuffer.height == 48);
            assert([sink.lastBuffer toI420].dataY[0] == 16);
            assert([sink.lastBuffer toI420].dataU[0] == 128);
            // The cache/replayed frame no longer owns the SCK pool surface.
            assert(CFGetRetainCount(pixels) == 1);
        }];
        // A late fresh PTS immediately follows the replay, still strictly
        // increasing after the encoder truncates timestamps to milliseconds.
        Send(capturer, stream, pixels, SCFrameStatusComplete,
             CMTimeMake(pts.value + SCKIdleIntervalNs / 2, NSEC_PER_SEC));
        [capturer testSync:^{
            assert(sink.timestamps.count == 3);
            assert(sink.timestamps.lastObject.longLongValue / NSEC_PER_MSEC >
                   (pts.value + SCKIdleIntervalNs) / NSEC_PER_MSEC);
        }];
        Send(capturer, stream, pixels, SCFrameStatusComplete, kCMTimeInvalid);
        Send(capturer, stream, pixels, SCFrameStatusComplete, CMTimeMake(-1, 1));
        CMSampleBufferRef invalid = MakeSample(pixels, SCFrameStatusComplete, pts);
        CMSampleBufferInvalidate(invalid);
        [capturer testSync:^{
            [capturer stream:(SCStream *)stream didOutputSampleBuffer:invalid ofType:SCStreamOutputTypeScreen];
            assert(sink.timestamps.count == 3);
        }];
        CFRelease(invalid);
        CMSampleBufferRef missingStatus = MakeSample(pixels, SCFrameStatusComplete, pts);
        CFArrayRef infoArray = CMSampleBufferGetSampleAttachmentsArray(missingStatus, false);
        [(__bridge NSMutableDictionary *)CFArrayGetValueAtIndex(infoArray, 0) removeObjectForKey:SCStreamFrameInfoStatus];
        [capturer testSync:^{
            [capturer stream:(SCStream *)stream didOutputSampleBuffer:missingStatus ofType:SCStreamOutputTypeScreen];
            assert(sink.timestamps.count == 3);
        }];
        CFRelease(missingStatus);
        for (NSNumber *status in @[@(SCFrameStatusBlank), @(SCFrameStatusSuspended),
                                    @(SCFrameStatusStopped), @(SCFrameStatusStarted)]) {
            Send(capturer, stream, pixels, status.integerValue, pts);
            [capturer testSync:^{
                assert(![capturer testHasReplay]);
                [capturer testReplay];
                assert(sink.timestamps.count == 3);
            }];
            if (status.integerValue != SCFrameStatusStarted) {
                Send(capturer, stream, pixels, SCFrameStatusComplete, pts);
                [capturer testSync:^{ [sink.timestamps removeLastObject]; }];
            }
        }

        // Audio delivery is independent of the video cadence/status filter.
        Method audioMethod = class_getInstanceMethod([SystemAudioDevice class], @selector(processAudioSampleBuffer:));
        IMP originalAudio = method_setImplementation(audioMethod, (IMP)AudioSpy);
        CMSampleBufferRef audioSample = MakeSample(pixels, SCFrameStatusIdle, pts);
        [capturer stream:(SCStream *)stream didOutputSampleBuffer:audioSample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == 1);

        // The real timer continues at 5 FPS, not just on the first idle tick.
        while (dispatch_semaphore_wait(sink.delivered, DISPATCH_TIME_NOW) == 0) {}
        Send(capturer, stream, pixels, SCFrameStatusComplete, CMTimeMake(12000000000LL, NSEC_PER_SEC));
        assert(dispatch_semaphore_wait(sink.delivered, DISPATCH_TIME_NOW) == 0);
        for (NSUInteger tick = 0; tick < 2; ++tick) {
            assert(dispatch_semaphore_wait(sink.delivered,
                   dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC)) == 0);
            [capturer testSync:^{ assert(sink.timestamps.count == 5 + tick); }];
        }

        dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
        [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
        assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        [capturer testSync:^{
            assert(![capturer testHasReplay] && ![capturer testIsCapturing]);
            assert(stream.stops == 1);
            // Completion of a start that was still in flight must stop again.
            [capturer captureStartedForStream:(SCStream *)stream generation:generation error:nil];
            assert(stream.stops == 2 && ![capturer testIsCapturing]);
        }];
        Send(capturer, stream, pixels, SCFrameStatusComplete, pts);
        [capturer stream:(SCStream *)stream didOutputSampleBuffer:audioSample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == 1);
        assert(dispatch_semaphore_wait(sink.delivered, dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC)) != 0);
        [capturer testSync:^{ assert(sink.timestamps.count == 6); }]; // No timer after stop.

        FakeStream *replacement = [FakeStream new];
        [capturer testSync:^{ generation = [capturer testInstallStream:replacement]; }];
        [capturer stream:(SCStream *)stream didStopWithError:[NSError errorWithDomain:@"test" code:1 userInfo:nil]];
        [capturer testSync:^{
            assert([capturer testIsCapturing]);
            [capturer captureStartedForStream:(SCStream *)stream generation:generation - 1 error:nil];
            assert([capturer testIsCapturing] && replacement.stops == 0);
        }];
        Send(capturer, stream, pixels, SCFrameStatusComplete, pts);
        [capturer testSync:^{ assert(sink.timestamps.count == 6); }];
        [capturer stream:(SCStream *)replacement didOutputSampleBuffer:audioSample ofType:SCStreamOutputTypeAudio];
        assert(audioSamples == 2);
        Send(capturer, replacement, pixels, SCFrameStatusComplete, pts);
        [capturer stream:(SCStream *)replacement didStopWithError:[NSError errorWithDomain:@"test" code:2 userInfo:nil]];
        [capturer testSync:^{ assert(![capturer testHasReplay] && ![capturer testIsCapturing]); }];
        [capturer testSync:^{
            generation = [capturer testInstallStream:replacement];
            [capturer captureStartedForStream:(SCStream *)replacement generation:generation
                                       error:[NSError errorWithDomain:@"test" code:3 userInfo:nil]];
            assert(![capturer testHasReplay] && ![capturer testIsCapturing]);
        }];
        method_setImplementation(audioMethod, originalAudio);
        CFRelease(audioSample);
        CVPixelBufferRelease(pixels);

        // Stop during the display-wake delay must not start capture afterwards.
        DelayedStartCapturer *delayed = [[DelayedStartCapturer alloc] initWithDelegate:sink];
        [delayed startCaptureWithFPS:0 captureAudio:NO];
        [delayed stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
        assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        [NSThread sleepForTimeInterval:0.4];
        [delayed testSync:^{ assert(delayed.starts == 0); }];
        [delayed startCaptureWithFPS:0 captureAudio:NO];
        [delayed startCaptureWithFPS:30 captureAudio:YES]; // Duplicate while starting.
        [NSThread sleepForTimeInterval:0.4];
        [delayed testSync:^{ assert(delayed.starts == 1 && delayed.observedFPS == 1); }];
        [delayed stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
        assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        [delayed startCaptureWithFPS:NSIntegerMax captureAudio:NO];
        [NSThread sleepForTimeInterval:0.4];
        [delayed testSync:^{ assert(delayed.starts == 2 && delayed.observedFPS == 60); }];
        [delayed stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
        assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        // Notification tests must not recover this manually installed fixture
        // through real ScreenCaptureKit after its error-path assertions.
        [capturer stopCaptureWithCompletionHandler:^{ dispatch_semaphore_signal(stopped); }];
        assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        TestRealVideoSource(NO); // A solitary fresh update.
        TestRealVideoSource(YES); // Latest wins when another frame supersedes it.
        RunIsolatedTest(TestRetryCancellation);
        RunIsolatedTest(TestCaptureRecovery);
        RunIsolatedTest(TestRealSourceWakeRecovery);
        RunIsolatedTest(TestInFlightWakeAndStop);
        RunIsolatedTest(TestWeakRegistry);
        RunIsolatedTest(TestSharedVideoPause);
        RunIsolatedTest(TestPauseDuringInitialDelay);
        RunIsolatedTest(TestPauseInFlightStart);
        RunIsolatedTest(TestPauseInFlightStop);
        RunIsolatedTest(TestPausedStartupAndAudio);
        RunIsolatedTest(TestAudioIntentBeforeStartup);
        RunIsolatedTest(TestLiveAudioIntent);
        RunIsolatedTest(TestAudioDisableInFlight);
        RunIsolatedTest(TestDormantAudioTrack);
        RunIsolatedTest(TestAutomaticSystemStopRecovery);
        RunIsolatedTest(TestUserStopRequiresExplicitRefresh);
        RunIsolatedTest(TestTransientFailureBudget);
        RunIsolatedTest(TestRetryAllowlistAndCancellation);
        RunIsolatedTest(TestProductionLookupRetries);
        RunIsolatedTest(TestErrorDuringPendingStart);
        RunIsolatedTest(TestSuspendedAVDisplaySleep);
        RunIsolatedTest(TestActiveAVDisplaySleep);
        NSLog(@"PASS: native cadence, RTCVideoSource handoff, timestamps, ownership, wake/refresh recovery, generation/stream fences, explicit stop, weak registry, shared video pause/resume, audio-only sleep recovery, live audio toggles, pre-start intent, in-flight audio fences, dormant negotiated audio track/source identity, bounded transient retries, startup/lookup retries, retry cancellation, pending-start system stops, AV display-sleep audio continuity and isolated shared intent");
    }
    return 0;
}
