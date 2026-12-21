//
//  ScreenCapturerSwizzle.m
//  Runner
//
//  Swizzles flutter_webrtc's getDisplayMedia to use ScreenCaptureKit with
//  showsCursor = NO. This hides the system cursor from screen capture,
//  allowing the client to render its own virtual cursor.
//
//  On macOS 13+, always supplies a system-audio track for one-time negotiation.
//  Shared audio intent controls SCK buffers routed into SystemAudioDevice; the
//  track is dormant when disabled and Dart separately controls track.enabled.
//
//  Capture lifecycle recovery replaces only SCStream, preserving the WebRTC
//  source/track across display sleep, refresh, and shared video pause requests.
//  No connected peers means dormant tracks and no SCK stream. With a peer,
//  paused video releases SCK capture, except a minimal audio-only stream when
//  system audio is requested. Display sleep fences video but keeps healthy audio;
//  transient SCK failures use bounded backoff, never waking a sleeping system.
//  This patch doesn't require forking flutter_webrtc.
//

#import "ScreenCapturerSwizzle.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <WebRTC/WebRTC.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

#import "SystemAudioDevice.h"

#pragma mark - SCKCursorHiddenCapturer

NS_ASSUME_NONNULL_BEGIN

/// ScreenCaptureKit-based video capturer that hides the system cursor.
API_AVAILABLE(macos(12.3))
@interface SCKCursorHiddenCapturer : RTCVideoCapturer <SCStreamDelegate, SCStreamOutput>
- (instancetype)initWithDelegate:(id<RTCVideoCapturerDelegate>)delegate;
- (void)startCaptureWithFPS:(NSInteger)fps captureAudio:(BOOL)captureAudio;
- (void)stopCaptureWithCompletionHandler:(nullable void (^)(void))completionHandler;
- (BOOL)requestRefresh;
- (void)applyCaptureDemand;
- (void)applyAudioIntent;
@end

// Only desired/live capturers participate. Never hold this lock while entering
// a capturer's serial queue; a snapshot temporarily retains objects safely.
static NSHashTable *SCKLiveCapturers(void) {
    static NSHashTable *capturers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ capturers = [NSHashTable weakObjectsHashTable]; });
    return capturers;
}
// Protected by the registry lock, including registration at asynchronous start.
// Negotiating tracks must not start SCK, even when system audio is enabled.
static BOOL SCKHasConnectedClient = NO;
static BOOL SCKVideoPaused = YES;
static _Atomic(uint32_t) SCKDisplayID;
// Constraints remain the fallback only until the first explicit audio intent.
static BOOL SCKAudioConfigured = NO;
static BOOL SCKAudioEnabled = NO;

static BOOL SCKDesiredAudio(BOOL constraintAudio) {
    if (@available(macOS 13.0, *)) {
        NSHashTable *registry = SCKLiveCapturers();
        @synchronized (registry) { return SCKAudioConfigured ? SCKAudioEnabled : constraintAudio; }
    }
    return NO;
}

static const void *SCKVideoQueueKey = &SCKVideoQueueKey;

// WebRTC's receiver can request a keyframe after three seconds without video.
// A 5 FPS idle cadence keeps sparse SCK capture below that timeout and avoids
// long cadence gaps without duplicating active video at its capture rate.
static const int64_t SCKIdleIntervalNs = NSEC_PER_SEC / 5;

static int64_t SCKMonotonicTimeNs(void) {
    return CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()),
                              NSEC_PER_SEC, kCMTimeRoundingMethod_Default).value;
}

API_AVAILABLE(macos(12.3))
@implementation SCKCursorHiddenCapturer {
    // Lifecycle, screen callbacks and replay all run on this serial queue.
    dispatch_queue_t _videoQueue;
    SCStream *_stream;
    BOOL _captureRequested; // Desired state: errors/sleep do not clear this.
    BOOL _isCapturing;      // Active state of the current stream only.
    BOOL _captureAudio;
    BOOL _hasConnectedClient;
    BOOL _videoPaused;
    NSInteger _fps;
    BOOL _displayAsleep;
    BOOL _systemAsleep;
    BOOL _streamSuspended;
    BOOL _startupPending;
    BOOL _recoveryPending;
    BOOL _recoveryReady;
    BOOL _recoveryIsRetry;
    NSUInteger _retryAttempts;
    BOOL _requiresExplicitResume; // User stops must not be undone by sleep/wake.
    int64_t _healthySinceNs;
    BOOL _streamHasVideo; // Actual SCK output, independent of logical video intent.
    dispatch_source_t _recoveryTimer;
    SCStream *_startingStream;
    NSMutableSet<SCStream *> *_retiringStreams;
    NSMutableArray<id> *_workspaceObservers;
    NSMutableArray<void (^)(void)> *_stopCompletions;
    NSUInteger _generation;
    dispatch_source_t _idleTimer;
    dispatch_source_t _freshRetryTimer;
    BOOL _freshRetryNeeded;
    int64_t _freshRetryIntervalNs;
    id<RTCVideoFrameBuffer> _cachedBuffer;
    int64_t _lastFreshTimeNs;
    int64_t _lastFreshTimestampNs;
    int64_t _lastOutputTimestampNs;
    int64_t _lastOutputTimeNs;
    // Audio remains on its own serial queue. Its stream identity is protected
    // by @synchronized so teardown also fences an in-flight audio callback.
    dispatch_queue_t _audioQueue;
    SCStream *_audioStream;
    __weak id<RTCVideoCapturerDelegate> _captureDelegate;
}

- (instancetype)initWithDelegate:(id<RTCVideoCapturerDelegate>)delegate {
    self = [super initWithDelegate:delegate];
    if (self) {
        _captureDelegate = delegate;
        _videoQueue = dispatch_queue_create("app.afk.host.video-capture", DISPATCH_QUEUE_SERIAL);
        _audioQueue = dispatch_queue_create("app.afk.host.audio-capture", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_videoQueue, SCKVideoQueueKey, (__bridge void *)self, NULL);
        _retiringStreams = [NSMutableSet set];
        _workspaceObservers = [NSMutableArray array];
        _stopCompletions = [NSMutableArray array];
        __weak SCKCursorHiddenCapturer *weakSelf = self;
        NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
        for (NSString *name in @[NSWorkspaceScreensDidSleepNotification, NSWorkspaceWillSleepNotification,
                                 NSWorkspaceScreensDidWakeNotification, NSWorkspaceDidWakeNotification]) {
            BOOL asleep = [name isEqualToString:NSWorkspaceScreensDidSleepNotification] ||
                          [name isEqualToString:NSWorkspaceWillSleepNotification];
            BOOL systemSleep = [name isEqualToString:NSWorkspaceWillSleepNotification] ||
                               [name isEqualToString:NSWorkspaceDidWakeNotification];
            id token = [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                SCKCursorHiddenCapturer *capturer = weakSelf;
                if (!capturer) return;
                dispatch_async(capturer->_videoQueue, ^{
                    [capturer displaySleepChanged:asleep systemSleep:systemSleep];
                });
            }];
            [_workspaceObservers addObject:token];
        }
        _lastOutputTimestampNs = -1;
        _freshRetryIntervalNs = 35 * NSEC_PER_MSEC;
    }
    return self;
}

- (void)dealloc {
    if (_idleTimer) dispatch_source_cancel(_idleTimer);
    if (_freshRetryTimer) dispatch_source_cancel(_freshRetryTimer);
    if (_recoveryTimer) dispatch_source_cancel(_recoveryTimer);
    for (id token in _workspaceObservers) {
        [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:token];
    }
}

- (void)clearReplay {
    if (_idleTimer) {
        dispatch_source_cancel(_idleTimer);
        _idleTimer = nil;
    }
    if (_freshRetryTimer) {
        dispatch_source_cancel(_freshRetryTimer);
        _freshRetryTimer = nil;
    }
    _freshRetryNeeded = NO;
    _cachedBuffer = nil;
}

// Invalidate only active state. Desired capture survives SCK errors and sleep.
// A pending start must finish before we stop it; no replacement starts until
// every retiring stream's stop completion has arrived.
- (void)invalidateCapture {
    ++_generation;
    _startupPending = NO;
    _isCapturing = NO;
    _healthySinceNs = 0;
    _streamHasVideo = NO;
    _streamSuspended = NO;
    SCStream *stream = _stream;
    _stream = nil;
    @synchronized (self) { _audioStream = nil; }
    [self clearReplay];
    if (stream) {
        [_retiringStreams addObject:stream];
        if (stream != _startingStream) [self stopRetiredStream:stream completion:nil];
    }
}

- (void)stopRetiredStream:(SCStream *)stream completion:(nullable void (^)(void))handler {
    [_retiringStreams addObject:stream];
    int64_t startedNs = SCKMonotonicTimeNs();
    [stream stopCaptureWithCompletionHandler:^(NSError *error) {
        double elapsedMs = (SCKMonotonicTimeNs() - startedNs) / (double)NSEC_PER_MSEC;
        if (error) {
            NSLog(@"[SCKCursorHiddenCapturer] stopCapture failed after %.1f ms: %@", elapsedMs, error);
        } else {
            NSLog(@"[SCKCursorHiddenCapturer] stopCapture completed in %.1f ms", elapsedMs);
        }
        dispatch_async(self->_videoQueue, ^{
            [self->_retiringStreams removeObject:stream];
            [self completeStopIfReady];
            [self beginRecoveryIfReady];
            if (handler) handler();
        });
    }];
}

- (void)completeStopIfReady {
    if (_startingStream || _retiringStreams.count) return;
    NSArray<void (^)(void)> *completions = [_stopCompletions copy];
    [_stopCompletions removeAllObjects];
    for (void (^completion)(void) in completions) completion();
}

- (void)cancelRecovery {
    if (_recoveryTimer) {
        dispatch_source_cancel(_recoveryTimer);
        _recoveryTimer = nil;
    }
    _recoveryPending = NO;
    _recoveryReady = NO;
    _recoveryIsRetry = NO;
}

- (BOOL)wantsVideoOutput {
    return !_videoPaused && !_displayAsleep;
}

- (BOOL)canRunStream {
    // Audio-only capture can survive screen sleep, but not system sleep.
    return _captureRequested && _hasConnectedClient && !_requiresExplicitResume &&
           (!_videoPaused || _captureAudio) && !_systemAsleep &&
           (!_displayAsleep || _captureAudio);
}

- (void)beginRecoveryIfReady {
    if (![self canRunStream] || !_recoveryPending || !_recoveryReady ||
        _startingStream || _retiringStreams.count) return;
    _recoveryPending = NO;
    _recoveryReady = NO;
    _recoveryIsRetry = NO;
    _startupPending = YES;
    NSLog(@"[SCKCursorHiddenCapturer] Starting capture generation %lu", (unsigned long)_generation);
    [self startCaptureAsyncWithFPS:_fps generation:_generation];
}

- (void)queueRecovery {
    if (!_captureRequested || _recoveryPending || _startupPending) return;
    [self invalidateCapture];
    [self scheduleRecovery];
}

// Permission/configuration failures and user stops stay dormant. Only known
// transient SC-domain failures may replace a stream without explicit activity.
- (BOOL)isRetryableError:(nullable NSError *)error {
    if (![error.domain isEqualToString:SCStreamErrorDomain]) return NO;
    if (@available(macOS 15.0, *)) {
        if (error.code == SCStreamErrorSystemStoppedStream) return YES;
    }
    if (@available(macOS 13.0, *)) {
        if (error.code == SCStreamErrorFailedToStartAudioCapture) return _captureAudio;
    }
    switch (error.code) {
        case SCStreamErrorInternalError:
        case SCStreamErrorFailedApplicationConnectionInvalid:
        case SCStreamErrorFailedApplicationConnectionInterrupted:
        case SCStreamErrorFailedToStart:
            return YES;
        default:
            return NO;
    }
}

- (void)captureFailedWithError:(nullable NSError *)error {
    // Successful startup alone cannot replenish the budget: rapid system-stop
    // loops keep backoff. A sustained healthy run (including audio-only) can.
    if (_healthySinceNs && SCKMonotonicTimeNs() - _healthySinceNs >= (int64_t)(30 * NSEC_PER_SEC)) {
        _retryAttempts = 0;
    }
    if ([error.domain isEqualToString:SCStreamErrorDomain] &&
        (error.code == SCStreamErrorUserStopped || error.code == SCStreamErrorUserDeclined)) {
        _requiresExplicitResume = YES;
    }
    [self cancelRecovery];
    [self invalidateCapture];
    if (![self isRetryableError:error] || ![self canRunStream]) return;
    if (_retryAttempts >= 5) {
        NSLog(@"[SCKCursorHiddenCapturer] Transient recovery exhausted; awaiting wake or explicit refresh");
        return;
    }
    int64_t delayNs = (500 * NSEC_PER_MSEC) << _retryAttempts++;
    NSLog(@"[SCKCursorHiddenCapturer] Transient recovery attempt %lu/5 in %.1fs",
          (unsigned long)_retryAttempts, (double)delayNs / NSEC_PER_SEC);
    _recoveryIsRetry = YES;
    [self scheduleRecoveryAfterDelayNs:delayNs];
}

- (void)scheduleRecovery {
    [self scheduleRecoveryAfterDelayNs:300 * NSEC_PER_MSEC];
}

- (void)scheduleRecoveryAfterDelayNs:(int64_t)delayNs {
    if (!_captureRequested || !_hasConnectedClient || (_videoPaused && !_captureAudio)) return;
    _recoveryPending = YES;
    _recoveryReady = NO;
    if (![self canRunStream]) return; // Queue intent only; never wake/retry while asleep.
    NSUInteger generation = _generation;
    _recoveryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _videoQueue);
    __weak SCKCursorHiddenCapturer *weakSelf = self;
    dispatch_source_set_event_handler(_recoveryTimer, ^{
        SCKCursorHiddenCapturer *capturer = weakSelf;
        if (!capturer || capturer->_generation != generation) return;
        dispatch_source_cancel(capturer->_recoveryTimer);
        capturer->_recoveryTimer = nil;
        capturer->_recoveryReady = YES;
        [capturer beginRecoveryIfReady];
    });
    // Wake/demand uses a short hardware grace period; transient errors back off.
    dispatch_source_set_timer(_recoveryTimer, dispatch_time(DISPATCH_TIME_NOW, delayNs),
                              DISPATCH_TIME_FOREVER, 10 * NSEC_PER_MSEC);
    dispatch_resume(_recoveryTimer);
}

- (void)displaySleepChanged:(BOOL)asleep systemSleep:(BOOL)systemSleep {
    BOOL couldRun = [self canRunStream];
    if (systemSleep) _systemAsleep = asleep;
    else _displayAsleep = asleep;
    if (asleep) [self clearReplay]; // Never replay pre-sleep pixels with live audio.
    else _retryAttempts = 0; // Wake is recovery activity, never an auto wake.
    if (![self canRunStream]) {
        [self cancelRecovery];
        [self invalidateCapture];
    } else if (asleep) {
        // Preserve healthy audio, including when SCK suspended screen frames
        // before the workspace notification. Sleep itself must neither revive
        // a user-stopped stream nor bypass an exhausted retry budget. A pending
        // transient retry can still run audio-only while the display sleeps.
        return;
    } else {
        // Intent queued during sleep waits here without a retry timer. Separate
        // screen/system notifications cannot revive paused video or stop healthy
        // audio-only capture just because the display slept/woke.
        if (_recoveryPending && !_recoveryTimer && !_recoveryReady) [self cancelRecovery];
        if (!asleep && [self wantsVideoOutput] && _stream && !_streamHasVideo) {
            // Restore video after an audio-only replacement during display sleep.
            // Duplicate wakes of healthy AV must not restart that stream.
            [self cancelRecovery];
            [self invalidateCapture];
            [self scheduleRecovery];
        } else if (!couldRun || (!_isCapturing && !_startupPending) || _streamSuspended) {
            [self queueRecovery];
        }
    }
}

- (void)applyCaptureDemand {
    void (^apply)(void) = ^{
        NSHashTable *registry = SCKLiveCapturers();
        BOOL connected, paused;
        @synchronized (registry) {
            connected = SCKHasConnectedClient;
            paused = SCKVideoPaused;
        }
        if (!self->_captureRequested ||
            (self->_hasConnectedClient == connected && self->_videoPaused == paused)) return;
        BOOL firstViewer = !self->_hasConnectedClient && connected && !paused;
        self->_hasConnectedClient = connected;
        self->_videoPaused = paused;
        if (firstViewer) [self wakeDisplayForInitialCapture];
        self->_retryAttempts = 0;
        self->_requiresExplicitResume = NO;
        // Invalidate pending starts/replay before changing stream mode. Reuse
        // the existing stop barrier so old starts cannot race their replacement.
        [self cancelRecovery];
        [self invalidateCapture];
        [self scheduleRecovery];
    };
    if (dispatch_get_specific(SCKVideoQueueKey) == (__bridge void *)self) apply();
    else dispatch_sync(_videoQueue, apply);
}

- (void)applyAudioIntent {
    void (^apply)(void) = ^{
        BOOL enabled = SCKDesiredAudio(self->_captureAudio);
        if (!self->_captureRequested || self->_captureAudio == enabled) return;
        self->_captureAudio = enabled;
        self->_retryAttempts = 0;
        self->_requiresExplicitResume = NO;
        // Fences audio callbacks under their identity lock before returning.
        // Pending starts must retire through the same generation/stop barrier
        // as video mode changes; paused+disabled schedules no replacement.
        [self cancelRecovery];
        [self invalidateCapture];
        [self scheduleRecovery];
    };
    if (dispatch_get_specific(SCKVideoQueueKey) == (__bridge void *)self) apply();
    else dispatch_sync(_videoQueue, apply);
}

- (BOOL)requestRefresh {
    __block BOOL live = NO;
    void (^request)(void) = ^{
        live = self->_captureRequested;
        if (live) {
            self->_retryAttempts = 0;
            self->_requiresExplicitResume = NO;
            if (self->_recoveryIsRetry && self->_recoveryPending) {
                [self cancelRecovery];
                [self scheduleRecovery];
            } else [self queueRecovery];
        }
    };
    if (dispatch_get_specific(SCKVideoQueueKey) == (__bridge void *)self) request();
    else dispatch_sync(_videoQueue, request);
    return live;
}

- (void)armIdleTimer {
    if (_videoPaused || _displayAsleep || !_streamHasVideo || !_isCapturing || !_cachedBuffer) return;
    if (!_idleTimer) {
        _idleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _videoQueue);
        __weak SCKCursorHiddenCapturer *weakSelf = self;
        NSUInteger generation = _generation;
        dispatch_source_set_event_handler(_idleTimer, ^{
            SCKCursorHiddenCapturer *capturer = weakSelf;
            if (capturer && capturer->_generation == generation) {
                [capturer replayIfIdleAtTimeNs:SCKMonotonicTimeNs()];
            }
        });
        dispatch_resume(_idleTimer);
    }
    // One-shot timers never catch up in a burst after the queue was blocked.
    dispatch_source_set_timer(_idleTimer, dispatch_time(DISPATCH_TIME_NOW, SCKIdleIntervalNs),
                              DISPATCH_TIME_FOREVER, 20 * NSEC_PER_MSEC);
}

- (void)forwardBuffer:(id<RTCVideoFrameBuffer>)buffer timestampNs:(int64_t)timestampNs {
    if (_videoPaused || _displayAsleep || !_streamHasVideo || !_captureRequested) return;
    // SCK's raw PTS is mapped by RTCVideoSource's TimestampAligner. Extend that
    // same domain for repeats, rather than mixing in WebRTC/wall-clock time.
    // A fresh callback may have been queued before a repeat. The encoder uses
    // millisecond capture stamps, so increasing only microseconds is not enough.
    int64_t nowNs = SCKMonotonicTimeNs();
    if (_lastOutputTimestampNs >= 0) {
        // Late SCK PTS must not leave subsequent active frames pinned behind a
        // synthetic heartbeat. Advance in the same domain by real elapsed time.
        if (timestampNs <= _lastOutputTimestampNs) {
            timestampNs = _lastOutputTimestampNs + MAX((int64_t)0, nowNs - _lastOutputTimeNs);
        }
        int64_t nextMillisecondNs = (_lastOutputTimestampNs / NSEC_PER_MSEC + 1) * NSEC_PER_MSEC;
        timestampNs = MAX(timestampNs, nextMillisecondNs);
    }
    _lastOutputTimestampNs = timestampNs;
    _lastOutputTimeNs = nowNs;
    RTCVideoFrame *frame = [[RTCVideoFrame alloc] initWithBuffer:buffer
                                                        rotation:RTCVideoRotation_0
                                                     timeStampNs:timestampNs];
    [_captureDelegate capturer:self didCaptureVideoFrame:frame];
}

- (void)armFreshRetry {
    if (_videoPaused || _displayAsleep || !_streamHasVideo || !_isCapturing || !_cachedBuffer || !_freshRetryNeeded) return;
    if (!_freshRetryTimer) {
        _freshRetryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _videoQueue);
        __weak SCKCursorHiddenCapturer *weakSelf = self;
        NSUInteger generation = _generation;
        dispatch_source_set_event_handler(_freshRetryTimer, ^{
            SCKCursorHiddenCapturer *capturer = weakSelf;
            if (!capturer || capturer->_generation != generation) return;
            dispatch_source_cancel(capturer->_freshRetryTimer);
            capturer->_freshRetryTimer = nil;
            capturer->_freshRetryNeeded = NO;
            if (capturer->_videoPaused || capturer->_displayAsleep || !capturer->_streamHasVideo ||
                !capturer->_isCapturing || !capturer->_cachedBuffer) return;
            // A source constrained to the capture FPS can drop the immediate
            // frame following a heartbeat. Retry the latest picture once, with
            // both wall time and capture time advanced by a whole frame period.
            int64_t timestampNs = MAX(capturer->_lastFreshTimestampNs +
                                     SCKMonotonicTimeNs() - capturer->_lastFreshTimeNs,
                                     capturer->_lastOutputTimestampNs + capturer->_freshRetryIntervalNs);
            [capturer forwardBuffer:capturer->_cachedBuffer timestampNs:timestampNs];
            [capturer armIdleTimer];
        });
        dispatch_resume(_freshRetryTimer);
    }
    // New pictures replace the pending retry, including its deadline. Active
    // capture therefore never turns this into a continuous duplicate loop.
    dispatch_source_set_timer(_freshRetryTimer,
                              dispatch_time(DISPATCH_TIME_NOW, _freshRetryIntervalNs),
                              DISPATCH_TIME_FOREVER, 0);
}

- (void)replayIfIdleAtTimeNs:(int64_t)nowNs {
    if (_videoPaused || _displayAsleep || !_streamHasVideo || !_isCapturing || !_cachedBuffer) return;
    int64_t elapsedNs = MAX((int64_t)0, nowNs - _lastFreshTimeNs);
    if (elapsedNs >= SCKIdleIntervalNs) {
        // Lazily convert only when capture goes idle. NV12 -> I420 creates
        // owned memory, releasing our SCK surface after at most one interval.
        // Active capture still uses the original zero-copy CVPixelBuffer path.
        if ([_cachedBuffer isKindOfClass:[RTCCVPixelBuffer class]]) {
            _cachedBuffer = [_cachedBuffer toI420];
        }
        if (_cachedBuffer) {
            [self forwardBuffer:_cachedBuffer timestampNs:_lastFreshTimestampNs + elapsedNs];
            _freshRetryNeeded = YES;
        }
    }
    [self armIdleTimer];
}

- (void)startCaptureWithFPS:(NSInteger)fps captureAudio:(BOOL)captureAudio {
    dispatch_async(_videoQueue, ^{
        if (self->_captureRequested) return;
        self->_captureRequested = YES;
        self->_retryAttempts = 0;
        self->_requiresExplicitResume = NO;
        NSHashTable *registry = SCKLiveCapturers();
        @synchronized (registry) {
            self->_captureAudio = SCKDesiredAudio(captureAudio);
            self->_hasConnectedClient = SCKHasConnectedClient;
            self->_videoPaused = SCKVideoPaused;
            [registry addObject:self];
        }
        self->_fps = MIN(MAX(fps, 1), 60);
        NSInteger validFPS = self->_fps;
        // Round up to milliseconds with a small margin for source adaptation.
        self->_freshRetryIntervalNs = ((NSEC_PER_SEC / validFPS + NSEC_PER_MSEC - 1) /
                                       NSEC_PER_MSEC + 1) * NSEC_PER_MSEC;
        if (!self->_videoPaused) [self wakeDisplayForInitialCapture];
        // Initial capture is intentional user activity; recovery never is.
        [self queueRecovery];
    });
}

- (void)wakeDisplayForInitialCapture {
    // Shared intent may have changed after registration but before this call.
    if (IsScreenCaptureVideoPaused()) return;
    IOPMAssertionID assertionID = 0;
    IOPMAssertionDeclareUserActivity(CFSTR("Screen capture"), kIOPMUserActiveLocal, &assertionID);
}

- (void)startCaptureAsyncWithFPS:(NSInteger)fps generation:(NSUInteger)generation {
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                              onScreenWindowsOnly:YES
                                                completionHandler:^(SCShareableContent *content, NSError *error) {
        dispatch_async(self->_videoQueue, ^{
            if (self->_generation != generation || ![self canRunStream]) return;
            if (error || content.displays.count == 0) {
                NSLog(@"[SCKCursorHiddenCapturer] Failed to get displays: %@", error);
                [self captureFailedWithError:error];
                return;
            }
            BOOL videoOutput = [self wantsVideoOutput];
            SCDisplay *display = content.displays.firstObject;
            // Window bounds must match the actual capture, not a thumbnail source.
            SCKDisplayID = display.displayID;
            SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
            // SCK requires a display filter even for audio-only capture. Omit
            // screen output and minimize the compositor's unused video work.
            config.minimumFrameInterval = !videoOutput ? CMTimeMake(1, 1) : CMTimeMake(1, (int32_t)fps);
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            config.scalesToFit = YES;
            config.showsCursor = NO;
            BOOL audioEnabled = NO;
            if (self->_captureAudio) {
                if (@available(macOS 13.0, *)) {
                    config.capturesAudio = YES;
                    config.sampleRate = 48000;
                    config.channelCount = 1;
                    config.excludesCurrentProcessAudio = YES;
                    audioEnabled = YES;
                } else {
                    NSLog(@"[SCKCursorHiddenCapturer] System audio requires macOS 13+, capturing video only");
                }
            }
            SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display
                                                     excludingApplications:@[] exceptingWindows:@[]];
            CGFloat scale = NSScreen.mainScreen.backingScaleFactor;
            if (@available(macOS 14.0, *)) scale = filter.pointPixelScale;
            config.width = !videoOutput ? 2 : (size_t)(display.width * scale);
            config.height = !videoOutput ? 2 : (size_t)(display.height * scale);
            SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
            NSError *addError = nil;
            if (videoOutput && ![stream addStreamOutput:self type:SCStreamOutputTypeScreen
                      sampleHandlerQueue:self->_videoQueue error:&addError]) {
                NSLog(@"[SCKCursorHiddenCapturer] Failed to add stream output: %@", addError);
                [self captureFailedWithError:addError];
                return;
            }
            if (audioEnabled) {
                if (@available(macOS 13.0, *)) {
                    NSError *audioError = nil;
                    if (![stream addStreamOutput:self type:SCStreamOutputTypeAudio
                              sampleHandlerQueue:self->_audioQueue error:&audioError]) {
                        NSLog(@"[SCKCursorHiddenCapturer] Failed to add audio output: %@", audioError);
                        [self captureFailedWithError:audioError];
                        return;
                    }
                }
            }
            if (!videoOutput && !audioEnabled) {
                [self invalidateCapture];
                return; // Never run an output-less stream after audio setup fails.
            }
            self->_streamHasVideo = videoOutput;
            self->_stream = stream;
            self->_startingStream = stream;
            @synchronized (self) { self->_audioStream = audioEnabled ? stream : nil; }
            [stream startCaptureWithCompletionHandler:^(NSError *startError) {
                dispatch_async(self->_videoQueue, ^{
                    [self captureStartedForStream:stream generation:generation error:startError];
                });
            }];
        });
    }];
}

- (void)captureStartedForStream:(SCStream *)stream generation:(NSUInteger)generation error:(nullable NSError *)error {
    if (_startingStream == stream) _startingStream = nil;
    if (_generation != generation || _stream != stream || ![self canRunStream]) {
        // stopCapture may have raced an outstanding SCK start. Stop again once
        // that start actually completes, never resurrecting the old stream.
        [self stopRetiredStream:stream completion:nil];
        return;
    }
    _startupPending = NO;
    if (error) {
        NSLog(@"[SCKCursorHiddenCapturer] Failed to start capture: %@", error);
        [self captureFailedWithError:error];
        return;
    }
    _isCapturing = YES;
    _healthySinceNs = SCKMonotonicTimeNs();
    BOOL audioActive;
    @synchronized (self) { audioActive = _audioStream == stream; }
    NSString *mode = !_streamHasVideo ? @"audio-only" : (audioActive ? @"video+audio" : @"video");
    NSLog(@"[SCKCursorHiddenCapturer] Capture active generation %lu mode=%@",
          (unsigned long)_generation, mode);
    [self armIdleTimer];
}

- (void)stopCaptureWithCompletionHandler:(nullable void (^)(void))handler {
    dispatch_async(_videoQueue, ^{
        self->_captureRequested = NO;
        NSHashTable *registry = SCKLiveCapturers();
        @synchronized (registry) { [registry removeObject:self]; }
        [self cancelRecovery];
        [self invalidateCapture];
        // A start already in flight must finish and be stopped before reporting
        // teardown complete. Clearing desired state above prevents resurrection.
        if (handler) {
            id completion = [handler copy];
            if (completion) [self->_stopCompletions addObject:completion];
        }
        [self completeStopIfReady];
    });
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    dispatch_async(_videoQueue, ^{
        if (self->_stream != stream) return;
        NSLog(@"[SCKCursorHiddenCapturer] Stream stopped with error: %@", error);
        [self captureFailedWithError:error];
    });
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    if (@available(macOS 13.0, *)) {
        if (type == SCStreamOutputTypeAudio) {
            @synchronized (self) {
                // Shared intent also fences callbacks while the setter waits
                // for a busy video queue to retire this stream.
                if (stream == _audioStream && SCKDesiredAudio(YES)) {
                    [[SystemAudioDevice sharedInstance] processAudioSampleBuffer:sampleBuffer];
                }
            }
            return;
        }
    }
    // ScreenCaptureKit invokes this on _videoQueue; audio never touches video
    // cadence state. Ignore callbacks from streams that are stopping/replaced.
    if (type != SCStreamOutputTypeScreen || stream != _stream || !_captureRequested ||
        _videoPaused || _displayAsleep || !_streamHasVideo) return;
    if (!CMSampleBufferIsValid(sampleBuffer) || !CMSampleBufferDataIsReady(sampleBuffer)) return;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    NSDictionary *info = attachments && CFArrayGetCount(attachments) > 0
        ? (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0) : nil;
    NSNumber *status = info[SCStreamFrameInfoStatus];
    if (!status) return;
    if (status.integerValue != SCFrameStatusComplete) {
        // Never replay a screen that SCK has declared blank/suspended/stopped.
        if (status.integerValue != SCFrameStatusIdle) [self clearReplay];
        if (status.integerValue == SCFrameStatusSuspended || status.integerValue == SCFrameStatusStopped) {
            _streamSuspended = YES;
            _healthySinceNs = 0;
        }
        return;
    }
    if (_streamSuspended && _isCapturing) _healthySinceNs = SCKMonotonicTimeNs();
    _streamSuspended = NO;
    CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (!imageBuffer || !CMTIME_IS_NUMERIC(pts) || pts.epoch != 0) return;
    CMTime ptsNs = CMTimeConvertScale(pts, NSEC_PER_SEC, kCMTimeRoundingMethod_Default);
    if (!CMTIME_IS_NUMERIC(ptsNs) || ptsNs.value < 0) return;
    int64_t timestampNs = ptsNs.value;
    _cachedBuffer = [[RTCCVPixelBuffer alloc] initWithPixelBuffer:imageBuffer];
    _lastFreshTimeNs = SCKMonotonicTimeNs();
    _lastFreshTimestampNs = timestampNs;
    [self forwardBuffer:_cachedBuffer timestampNs:timestampNs];
    [self armFreshRetry];
    [self armIdleTimer];
}

@end

NS_ASSUME_NONNULL_END

BOOL RefreshScreenCapture(void) {
    if (@available(macOS 12.3, *)) {
        NSHashTable *registry = SCKLiveCapturers();
        NSArray *snapshot;
        @synchronized (registry) { snapshot = registry.allObjects; }
        BOOL queued = NO;
        for (SCKCursorHiddenCapturer *capturer in snapshot) {
            if ([capturer requestRefresh]) queued = YES;
        }
        return queued;
    }
    return NO;
}

uint32_t ScreenCaptureDisplayID(void) {
    return SCKDisplayID;
}

BOOL IsScreenCaptureVideoPaused(void) {
    NSHashTable *registry = SCKLiveCapturers();
    @synchronized (registry) { return SCKVideoPaused; }
}

BOOL SetScreenCaptureDemand(BOOL connected, BOOL videoPaused) {
    if (@available(macOS 12.3, *)) {
        NSHashTable *registry = SCKLiveCapturers();
        NSArray *snapshot;
        @synchronized (registry) {
            SCKHasConnectedClient = connected;
            SCKVideoPaused = !connected || videoPaused;
            snapshot = registry.allObjects;
        }
        // Do not hold the registry lock while synchronizing with video queues.
        // Each capturer reads latest intent, avoiding reordered concurrent sets.
        for (SCKCursorHiddenCapturer *capturer in snapshot) [capturer applyCaptureDemand];
        if (!connected) SCKDisplayID = 0;
        return YES; // Accepted even before getDisplayMedia has queued its start.
    }
    return NO;
}

BOOL SetScreenCaptureAudioEnabled(BOOL enabled) {
    if (@available(macOS 13.0, *)) {
        NSHashTable *registry = SCKLiveCapturers();
        NSArray *snapshot;
        @synchronized (registry) {
            SCKAudioConfigured = YES;
            SCKAudioEnabled = enabled;
            snapshot = registry.allObjects;
        }
        // Read latest intent on each queue, never revive stopped capturers.
        for (SCKCursorHiddenCapturer *capturer in snapshot) [capturer applyAudioIntent];
        return YES;
    }
    return NO;
}

#pragma mark - Method Swizzling

static IMP _originalGetDisplayMedia = NULL;

/// Creates a cursor-hidden screen capture using ScreenCaptureKit.
static void getDisplayMediaWithCursorHidden(id self, NSDictionary *constraints, void (^result)(id)) {
    if (@available(macOS 12.3, *)) {
        RTCPeerConnectionFactory *factory = [self valueForKey:@"peerConnectionFactory"];
        if (!factory) {
            // The plugin fallback would start capturing during negotiation.
            result(@{@"error": @"WebRTC factory unavailable"});
            return;
        }
        
        NSString *mediaStreamId = [[NSUUID UUID] UUIDString];
        RTCMediaStream *mediaStream = [factory mediaStreamWithStreamId:mediaStreamId];
        RTCVideoSource *videoSource = [factory videoSourceForScreenCast:YES];
        NSString *trackUUID = [[NSUUID UUID] UUIDString];
        
        // Parse FPS from constraints (default 30)
        NSInteger fps = 30;
        id videoConstraints = constraints[@"video"];
        if ([videoConstraints isKindOfClass:[NSDictionary class]]) {
            id mandatory = videoConstraints[@"mandatory"];
            if ([mandatory isKindOfClass:[NSDictionary class]]) {
                id frameRate = mandatory[@"frameRate"];
                if ([frameRate isKindOfClass:[NSNumber class]]) {
                    fps = [frameRate integerValue];
                }
            }
        }

        // Parse audio request (boolean or constraints dictionary)
        BOOL wantsAudio = NO;
        id audioConstraint = constraints[@"audio"];
        if ([audioConstraint isKindOfClass:[NSNumber class]]) {
            wantsAudio = [audioConstraint boolValue];
        } else if ([audioConstraint isKindOfClass:[NSDictionary class]]) {
            wantsAudio = YES;
        }
        if (wantsAudio) {
            if (@available(macOS 13.0, *)) {
                // supported
            } else {
                wantsAudio = NO;
            }
        }

        // Create cursor-hidden capturer
        SCKCursorHiddenCapturer *capturer = [[SCKCursorHiddenCapturer alloc] initWithDelegate:videoSource];
        [capturer startCaptureWithFPS:fps captureAudio:wantsAudio];
        
        // Store stop handler for cleanup
        NSMutableDictionary *stopHandlers = [self valueForKey:@"videoCapturerStopHandlers"];
        if (stopHandlers) {
            stopHandlers[trackUUID] = ^(void (^handler)(void)) {
                [capturer stopCaptureWithCompletionHandler:handler];
            };
        }
        
        // Create and configure video track
        RTCVideoTrack *videoTrack = [factory videoTrackWithSource:videoSource trackId:trackUUID];
        [mediaStream addVideoTrack:videoTrack];

        // Always create a track on supported systems, even for audio:false.
        // Peers negotiate it once; later changes reuse this exact source/track.
        // The audio source pulls from the factory's
        // ADM, which is SystemAudioDevice (see PeerConnectionFactorySwizzle),
        // fed by the SCK audio output above. Voice processing is disabled:
        // system audio is not speech into a microphone.
        if (@available(macOS 13.0, *)) {
            RTCMediaConstraints *audioSourceConstraints = [[RTCMediaConstraints alloc]
                initWithMandatoryConstraints:@{
                    @"googEchoCancellation": @"false",
                    @"googAutoGainControl": @"false",
                    @"googNoiseSuppression": @"false",
                    @"googHighpassFilter": @"false",
                }
                         optionalConstraints:nil];
            RTCAudioSource *audioSource = [factory audioSourceWithConstraints:audioSourceConstraints];
            NSString *audioTrackUUID = [[NSUUID UUID] UUIDString];
            RTCAudioTrack *audioTrack = [factory audioTrackWithSource:audioSource
                                                              trackId:audioTrackUUID];
            audioTrack.isEnabled = SCKDesiredAudio(wantsAudio);
            [mediaStream addAudioTrack:audioTrack];
        }

        // Store local stream
        NSMutableDictionary *localStreams = [self valueForKey:@"localStreams"];
        if (localStreams) {
            localStreams[mediaStreamId] = mediaStream;
        }

        // Store local tracks with LocalVideoTrack/LocalAudioTrack wrappers
        // (required by flutter_webrtc)
        NSMutableDictionary *localTracks = [self valueForKey:@"localTracks"];
        if (localTracks) {
            id (*initWithTrackIMP)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
            Class LocalVideoTrackClass = NSClassFromString(@"LocalVideoTrack");
            if (LocalVideoTrackClass) {
                id localVideoTrack = initWithTrackIMP([LocalVideoTrackClass alloc],
                                                       sel_registerName("initWithTrack:"),
                                                       videoTrack);
                if (localVideoTrack) {
                    localTracks[trackUUID] = localVideoTrack;
                }
            }
            Class LocalAudioTrackClass = NSClassFromString(@"LocalAudioTrack");
            if (LocalAudioTrackClass) {
                for (RTCAudioTrack *track in mediaStream.audioTracks) {
                    id localAudioTrack = initWithTrackIMP([LocalAudioTrackClass alloc],
                                                          sel_registerName("initWithTrack:"),
                                                          track);
                    if (localAudioTrack) {
                        localTracks[track.trackId] = localAudioTrack;
                    }
                }
            }
        }

        // Build result matching flutter_webrtc's expected format
        NSMutableArray *videoTracks = [NSMutableArray array];
        for (RTCVideoTrack *track in mediaStream.videoTracks) {
            [videoTracks addObject:@{
                @"id": track.trackId,
                @"kind": track.kind,
                @"label": track.trackId,
                @"enabled": @(track.isEnabled),
                @"remote": @(YES),
                @"readyState": @"live"
            }];
        }

        NSMutableArray *audioTracks = [NSMutableArray array];
        for (RTCAudioTrack *track in mediaStream.audioTracks) {
            [audioTracks addObject:@{
                @"id": track.trackId,
                @"kind": track.kind,
                @"label": track.trackId,
                @"enabled": @(track.isEnabled),
                @"remote": @(YES),
                @"readyState": @"live"
            }];
        }

        result(@{
            @"streamId": mediaStreamId,
            @"audioTracks": audioTracks,
            @"videoTracks": videoTracks
        });
    }
}

/// Swizzled replacement for getDisplayMedia:result: that uses cursor-hidden capture.
static void swizzled_getDisplayMedia(id self, SEL _cmd, NSDictionary *constraints, void (^result)(id)) {
    // Use ScreenCaptureKit with cursor hidden on macOS 12.3+
    if (@available(macOS 12.3, *)) {
        getDisplayMediaWithCursorHidden(self, constraints, result);
        return;
    }
    
    // Fall back to original for older macOS
    ((void (*)(id, SEL, NSDictionary*, void(^)(id)))_originalGetDisplayMedia)(self, _cmd, constraints, result);
}

#pragma mark - Installation

void InstallScreenCapturerSwizzle(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class pluginClass = NSClassFromString(@"FlutterWebRTCPlugin");
        if (!pluginClass) {
            // Plugin not loaded yet, retry after delay
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), 
                          dispatch_get_main_queue(), ^{
                InstallScreenCapturerSwizzle();
            });
            return;
        }
        
        SEL originalSelector = sel_registerName("getDisplayMedia:result:");
        Method originalMethod = class_getInstanceMethod(pluginClass, originalSelector);
        
        if (!originalMethod) {
            NSLog(@"[ScreenCapturerSwizzle] getDisplayMedia:result: method not found");
            return;
        }
        
        _originalGetDisplayMedia = method_getImplementation(originalMethod);
        method_setImplementation(originalMethod, (IMP)swizzled_getDisplayMedia);
    });
}

// Auto-install on app launch
__attribute__((constructor))
static void AutoInstallScreenCapturerSwizzle(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), 
                  dispatch_get_main_queue(), ^{
        InstallScreenCapturerSwizzle();
    });
}
