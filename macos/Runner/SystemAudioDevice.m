//
//  SystemAudioDevice.m
//  Runner
//
//  RTCAudioDevice implementation backed by ScreenCaptureKit system audio.
//  ScreenCapturerSwizzle pushes SCK audio CMSampleBuffers in via
//  processAudioSampleBuffer:; this class converts them to 16-bit mono PCM
//  and hands them to WebRTC's ADM through deliverRecordedData. The native
//  ADM slices arbitrary chunk sizes into 10ms frames internally, so no
//  ring buffer is needed here.
//

#import "SystemAudioDevice.h"

#import <mach/mach_time.h>

// Must match the sample rate configured on SCStreamConfiguration.
static const double kSystemAudioSampleRate = 48000.0;
// SCK typically delivers ~1024-frame buffers at 48kHz (~21ms).
static const NSTimeInterval kIOBufferDuration = 0.02;
static const size_t kMaxFramesPerBuffer = 8192;

@implementation SystemAudioDevice {
  id<RTCAudioDeviceDelegate> _delegate;
  BOOL _initialized;
  BOOL _playoutInitialized;
  BOOL _recordingInitialized;
  BOOL _playing;
  // Read on the SCK audio queue, written on the ADM thread.
  _Atomic(BOOL) _recording;
  int16_t *_scratch;
  double _sampleTime;
  BOOL _loggedFormatWarning;
  BOOL _loggedExtractionWarning;
}

+ (instancetype)sharedInstance {
  static SystemAudioDevice *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[SystemAudioDevice alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _scratch = calloc(kMaxFramesPerBuffer, sizeof(int16_t));
  }
  return self;
}

- (void)dealloc {
  free(_scratch);
}

#pragma mark - RTCAudioDevice properties

- (double)deviceInputSampleRate {
  return kSystemAudioSampleRate;
}

- (NSTimeInterval)inputIOBufferDuration {
  return kIOBufferDuration;
}

- (NSInteger)inputNumberOfChannels {
  return 1;
}

- (NSTimeInterval)inputLatency {
  return 0;
}

- (double)deviceOutputSampleRate {
  return kSystemAudioSampleRate;
}

- (NSTimeInterval)outputIOBufferDuration {
  return kIOBufferDuration;
}

- (NSInteger)outputNumberOfChannels {
  return 2;
}

- (NSTimeInterval)outputLatency {
  return 0;
}

- (BOOL)isInitialized {
  return _initialized;
}

#pragma mark - Lifecycle

- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate {
  _delegate = delegate;
  _initialized = YES;
  return YES;
}

- (BOOL)terminateDevice {
  _delegate = nil;
  _initialized = NO;
  _playoutInitialized = NO;
  _recordingInitialized = NO;
  _playing = NO;
  _recording = NO;
  return YES;
}

#pragma mark - Playout (stubbed: host never plays remote audio)

- (BOOL)isPlayoutInitialized {
  return _playoutInitialized;
}

- (BOOL)initializePlayout {
  _playoutInitialized = YES;
  return YES;
}

- (BOOL)isPlaying {
  return _playing;
}

- (BOOL)startPlayout {
  _playing = YES;
  return YES;
}

- (BOOL)stopPlayout {
  _playing = NO;
  return YES;
}

#pragma mark - Recording

- (BOOL)isRecordingInitialized {
  return _recordingInitialized;
}

- (BOOL)initializeRecording {
  _recordingInitialized = YES;
  return YES;
}

- (BOOL)isRecording {
  return _recording;
}

- (BOOL)startRecording {
  NSLog(@"[SystemAudioDevice] startRecording");
  _recording = YES;
  return YES;
}

- (BOOL)stopRecording {
  NSLog(@"[SystemAudioDevice] stopRecording");
  _recording = NO;
  return YES;
}

#pragma mark - ScreenCaptureKit input

- (void)processAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer {
  if (!_recording) {
    return;
  }
  id<RTCAudioDeviceDelegate> delegate = _delegate;
  if (!delegate) {
    return;
  }

  CMItemCount frames = CMSampleBufferGetNumSamples(sampleBuffer);
  if (frames <= 0 || (size_t)frames > kMaxFramesPerBuffer) {
    return;
  }

  CMAudioFormatDescriptionRef formatDesc =
      (CMAudioFormatDescriptionRef)CMSampleBufferGetFormatDescription(sampleBuffer);
  const AudioStreamBasicDescription *asbd =
      formatDesc ? CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) : NULL;
  if (!asbd || !(asbd->mFormatFlags & kAudioFormatFlagIsFloat)) {
    if (!_loggedFormatWarning) {
      _loggedFormatWarning = YES;
      NSLog(@"[SystemAudioDevice] Unexpected audio format (flags: %u), dropping audio",
            asbd ? (unsigned)asbd->mFormatFlags : 0);
    }
    return;
  }

  // SCK delivers Float32, planar when multi-channel. Room for 2 buffers.
  // CoreMedia rejects a bufferListSize larger than the exact needed size with
  // kCMSampleBufferError_ArrayTooSmall, so the size must be queried first.
  char ablStorage[sizeof(AudioBufferList) + sizeof(AudioBuffer)];
  AudioBufferList *abl = (AudioBufferList *)ablStorage;
  size_t ablSize = 0;
  OSStatus status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer, &ablSize, NULL, 0, NULL, NULL,
      kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, NULL);
  if (status != noErr || ablSize > sizeof(ablStorage)) {
    if (!_loggedExtractionWarning) {
      _loggedExtractionWarning = YES;
      NSLog(@"[SystemAudioDevice] Cannot extract audio buffer list "
            @"(status: %d, size: %zu), dropping audio",
            (int)status, ablSize);
    }
    return;
  }
  CMBlockBufferRef blockBuffer = NULL;
  status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer, NULL, abl, ablSize, NULL, NULL,
      kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &blockBuffer);
  if (status != noErr) {
    return;
  }

  // Convert Float32 (mono, planar stereo, or interleaved stereo) to
  // interleaved mono int16 as required by deliverRecordedData.
  if (abl->mNumberBuffers == 1 && abl->mBuffers[0].mNumberChannels == 1) {
    const float *src = (const float *)abl->mBuffers[0].mData;
    for (CMItemCount i = 0; i < frames; i++) {
      _scratch[i] = (int16_t)fmaxf(-32768.0f, fminf(32767.0f, src[i] * 32767.0f));
    }
  } else if (abl->mNumberBuffers == 2) {
    const float *left = (const float *)abl->mBuffers[0].mData;
    const float *right = (const float *)abl->mBuffers[1].mData;
    for (CMItemCount i = 0; i < frames; i++) {
      float mixed = (left[i] + right[i]) * 0.5f;
      _scratch[i] = (int16_t)fmaxf(-32768.0f, fminf(32767.0f, mixed * 32767.0f));
    }
  } else if (abl->mNumberBuffers == 1 && abl->mBuffers[0].mNumberChannels == 2) {
    const float *src = (const float *)abl->mBuffers[0].mData;
    for (CMItemCount i = 0; i < frames; i++) {
      float mixed = (src[i * 2] + src[i * 2 + 1]) * 0.5f;
      _scratch[i] = (int16_t)fmaxf(-32768.0f, fminf(32767.0f, mixed * 32767.0f));
    }
  } else {
    CFRelease(blockBuffer);
    return;
  }

  AudioBufferList outList;
  outList.mNumberBuffers = 1;
  outList.mBuffers[0].mNumberChannels = 1;
  outList.mBuffers[0].mDataByteSize = (UInt32)(frames * sizeof(int16_t));
  outList.mBuffers[0].mData = _scratch;

  AudioTimeStamp timestamp = {0};
  timestamp.mSampleTime = _sampleTime;
  timestamp.mHostTime = mach_absolute_time();
  timestamp.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
  _sampleTime += frames;

  AudioUnitRenderActionFlags actionFlags = 0;
  delegate.deliverRecordedData(&actionFlags, &timestamp, 1, (UInt32)frames,
                               &outList, NULL, NULL);

  CFRelease(blockBuffer);
}

@end
