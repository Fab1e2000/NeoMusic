#import "SpatialAudioOutputRenderer.h"

#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <mach/mach_time.h>
#import <math.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

static const double kMaxQueuedLeadSeconds = 0.55;
static const int kPrimeChunkCount = 50;
static const AVAudioFrameCount kTargetEnqueueFrames = 2048;
static const uint64_t kPumpIntervalNanos = 12ULL * NSEC_PER_MSEC;
static const uint64_t kPumpLeewayNanos = 2ULL * NSEC_PER_MSEC;
static const AVAudioFrameCount kFadeInFramesAfterReset = 864; // ~18ms at 48kHz for start/seek
static const AVAudioFrameCount kFadeInFramesAfterSpatialReset = 9600; // 200ms at 48kHz for spatial mode switch/rebuild
static const void * const kPumpQueueKey = &kPumpQueueKey;

@implementation SpatialAudioOutputRenderer {
    double _sampleRate;
    int32_t _timescale;
    AVAudioFrameCount _maxFrames;
    AVAudioFrameCount _enqueueChunkFrames;
    SpatialAudioRenderPullBlock _pullBlock;

    dispatch_queue_t _pumpQueue;
    dispatch_source_t _pumpTimer;

    AVSampleBufferRenderSynchronizer *_synchronizer;
    AVSampleBufferAudioRenderer *_renderer;
    CMAudioFormatDescriptionRef _formatDescription;
    id<NSObject> _autoFlushObserver;

    float *_leftScratch;
    float *_rightScratch;

    // Pump queue only. Absolute PTS indexes the ring; manual rendering advances
    // one engine sample per stereo frame. Replay never advances the engine.
    DSPComplex *_history;
    int64_t _historyCapacity;
    int64_t _historyEnd;
    AVAudioFramePosition _engineEnd;
    CMTime _resumeTime;
    int64_t _enqueuedFrames;
    AVAudioFrameCount _fadeInTotalFrames;
    AVAudioFrameCount _fadeInAppliedFrames;
    BOOL _running;
    BOOL _pausedHoldingBuffer;
    BOOL _drainingTail;
    BOOL _requestingMediaData;
    uint64_t _stateEpoch;

    double _secondsPerHostTick;
    double _hostTicksPerSecond;

    _Atomic(uint64_t) _anchorSeq;
    _Atomic(int64_t) _anchorSampleTime;
    _Atomic(uint64_t) _anchorHostTime;
    _Atomic(uint8_t) _anchorValid;

    _Atomic(int64_t) _atomicEnqueuedFrames;
    _Atomic(int64_t) _atomicResumeFrames;
    _Atomic(int64_t) _atomicAudibleHighWaterFrames;
    _Atomic(int64_t) _atomicRecoverCursorFrames;
    _Atomic(uint8_t) _atomicRecoveringAwaitingAdvance;
    _Atomic(uint8_t) _atomicRunning;
    _Atomic(uint8_t) _atomicHoldingPausedBuffer;
    _Atomic(uint8_t) _atomicDrainingTail;
    _Atomic(uint64_t) _atomicStateEpoch;
}

- (instancetype)initWithSampleRate:(double)sampleRate
             maximumFramesPerSlice:(AVAudioFrameCount)maxFrames
                         pullBlock:(SpatialAudioRenderPullBlock)pullBlock {
    self = [super init];
    if (!self) {
        return nil;
    }

    _sampleRate = (isfinite(sampleRate) && sampleRate > 0.0) ? sampleRate : 48000.0;
    _timescale = (int32_t)llround(_sampleRate);
    _maxFrames = maxFrames > 0 ? maxFrames : 512;
    _enqueueChunkFrames = MAX(_maxFrames, kTargetEnqueueFrames);
    _pullBlock = [pullBlock copy];

    mach_timebase_info_data_t timebase = {0, 0};
    mach_timebase_info(&timebase);
    double numer = (double)(timebase.numer > 0 ? timebase.numer : 1);
    double denom = (double)(timebase.denom > 0 ? timebase.denom : 1);
    _secondsPerHostTick = (numer / denom) * 1e-9;
    _hostTicksPerSecond = (denom / numer) * 1e9;

    atomic_init(&_anchorSeq, 0);
    atomic_init(&_anchorSampleTime, 0);
    atomic_init(&_anchorHostTime, 0);
    atomic_init(&_anchorValid, 0);
    atomic_init(&_atomicEnqueuedFrames, 0);
    atomic_init(&_atomicResumeFrames, 0);
    atomic_init(&_atomicAudibleHighWaterFrames, 0);
    atomic_init(&_atomicRecoverCursorFrames, 0);
    atomic_init(&_atomicRecoveringAwaitingAdvance, 0);
    atomic_init(&_atomicRunning, 0);
    atomic_init(&_atomicHoldingPausedBuffer, 0);
    atomic_init(&_atomicDrainingTail, 0);
    atomic_init(&_atomicStateEpoch, 0);

    _historyCapacity = MAX((int64_t)ceil(_sampleRate * 0.65), (int64_t)_enqueueChunkFrames * 2);
    _history = calloc((size_t)_historyCapacity, sizeof(*_history));
    _resumeTime = kCMTimeZero;
    _leftScratch = (float *)calloc(_maxFrames, sizeof(float));
    _rightScratch = (float *)calloc(_maxFrames, sizeof(float));

    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL,
        QOS_CLASS_USER_INTERACTIVE,
        0
    );
    _pumpQueue = dispatch_queue_create("com.elsterlee.neomusic.spatial-output-pump", attr);
    dispatch_queue_set_specific(_pumpQueue, kPumpQueueKey, (void *)kPumpQueueKey, NULL);

    [self buildFormatDescription];

    _synchronizer = [[AVSampleBufferRenderSynchronizer alloc] init];
    _synchronizer.delaysRateChangeUntilHasSufficientMediaData = NO;
    [self installFreshRendererLocked];

    return self;
}

- (void)dealloc {
    if (_autoFlushObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_autoFlushObserver];
        _autoFlushObserver = nil;
    }
    if (_pumpTimer) {
        dispatch_source_cancel(_pumpTimer);
        _pumpTimer = nil;
    }
    if (_renderer) {
        [_renderer stopRequestingMediaData];
        [_renderer flush];
    }
    if (_formatDescription) {
        CFRelease(_formatDescription);
        _formatDescription = NULL;
    }
    free(_history);
    free(_leftScratch);
    _leftScratch = NULL;
    free(_rightScratch);
    _rightScratch = NULL;
}

- (void)buildFormatDescription {
    AudioStreamBasicDescription asbd = {0};
    asbd.mSampleRate = _sampleRate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = sizeof(float) * 2;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(float) * 2;
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 32;

    AudioChannelLayout layout = {0};
    layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;

    CMAudioFormatDescriptionRef desc = NULL;
    OSStatus status = CMAudioFormatDescriptionCreate(
        kCFAllocatorDefault,
        &asbd,
        sizeof(layout),
        &layout,
        0,
        NULL,
        NULL,
        &desc
    );
    if (status == noErr && desc != NULL) {
        _formatDescription = desc;
    }
}

- (void)installFreshRendererLocked {
    if (_autoFlushObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_autoFlushObserver];
        _autoFlushObserver = nil;
    }
    if (_renderer) {
        [_renderer stopRequestingMediaData];
        _requestingMediaData = NO;
        [_synchronizer removeRenderer:_renderer atTime:kCMTimeInvalid completionHandler:nil];
    }

    AVSampleBufferAudioRenderer *renderer = [[AVSampleBufferAudioRenderer alloc] init];
    renderer.allowedAudioSpatializationFormats = AVAudioSpatializationFormatMonoStereoAndMultichannel;
    renderer.volume = 1.0f;
    [_synchronizer addRenderer:renderer];
    _renderer = renderer;

    __weak typeof(self) weakSelf = self;
    _autoFlushObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification
                    object:renderer
                     queue:nil
                usingBlock:^(NSNotification * _Nonnull note) {
        id source = note.object;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        uint64_t expectedEpoch = atomic_load_explicit(&strongSelf->_atomicStateEpoch, memory_order_acquire);
        dispatch_async(strongSelf->_pumpQueue, ^{
            BOOL matchesRenderer = (strongSelf->_renderer == source);
            BOOL matchesEpoch = (strongSelf->_stateEpoch == expectedEpoch);
            if (!matchesRenderer || !matchesEpoch) {
                SpatialAudioDiagnosticLogBlock logger = strongSelf.diagnosticLogHandler;
                if (logger) {
                    NSString *msg = [NSString stringWithFormat:@"spatial.auto_flush.ignored renderer_match=%d epoch_match=%d",
                                     matchesRenderer ? 1 : 0, matchesEpoch ? 1 : 0];
                    logger(msg);
                }
                return;
            }
            if (strongSelf->_running && !strongSelf->_drainingTail) {
                SpatialAudioDiagnosticLogBlock logger = strongSelf.diagnosticLogHandler;
                if (logger) {
                    NSString *msg = [NSString stringWithFormat:@"spatial.auto_flush.recover enqueued=%.3f history_end=%.3f",
                                     (double)strongSelf->_enqueuedFrames / strongSelf->_sampleRate,
                                     (double)strongSelf->_historyEnd / strongSelf->_sampleRate];
                    logger(msg);
                }
                [strongSelf recoverOutputLocked:NO];
            } else if (strongSelf->_pausedHoldingBuffer) {
                strongSelf->_pausedHoldingBuffer = NO;
                atomic_store_explicit(&strongSelf->_atomicHoldingPausedBuffer, 0, memory_order_release);
                strongSelf->_resumeTime = kCMTimeZero;
                atomic_store_explicit(&strongSelf->_atomicResumeFrames, 0, memory_order_release);
                [strongSelf setEnqueuedFramesLocked:0];
                [strongSelf clearAnchor];
            }
        });
    }];
}

- (void)runOnPumpQueueSync:(dispatch_block_t)block {
    if (dispatch_get_specific(kPumpQueueKey) == kPumpQueueKey) {
        block();
    } else {
        dispatch_sync(_pumpQueue, block);
    }
}

- (double)sampleRate {
    return _sampleRate;
}

- (AVAudioFrameCount)maximumFramesPerSlice {
    return _maxFrames;
}

- (BOOL)isRunning {
    return atomic_load_explicit(&_atomicRunning, memory_order_acquire) != 0;
}

- (BOOL)isHoldingPausedBuffer {
    __block BOOL holding = NO;
    [self runOnPumpQueueSync:^{
        holding = self->_pausedHoldingBuffer;
    }];
    return holding;
}

- (float)volume {
    __block float value = 1.0f;
    [self runOnPumpQueueSync:^{
        value = self->_renderer ? self->_renderer.volume : 1.0f;
    }];
    return value;
}

- (void)setVolume:(float)volume {
    float clamped = isfinite(volume) ? fminf(fmaxf(volume, 0.0f), 1.0f) : 1.0f;
    [self runOnPumpQueueSync:^{
        if (self->_renderer) {
            self->_renderer.volume = clamped;
        }
    }];
}

- (AVAudioSpatializationFormats)allowedAudioSpatializationFormats {
    __block AVAudioSpatializationFormats formats = AVAudioSpatializationFormatMonoStereoAndMultichannel;
    [self runOnPumpQueueSync:^{
        formats = self->_renderer.allowedAudioSpatializationFormats;
    }];
    return formats;
}

- (BOOL)delaysRateChangeUntilHasSufficientMediaData {
    return _synchronizer.delaysRateChangeUntilHasSufficientMediaData;
}

- (double)currentAudibleSeconds {
    double audible = CMTimeGetSeconds([_synchronizer currentTime]);
    if (!isfinite(audible) || audible < 0.0) {
        return 0.0;
    }
    return audible;
}

- (void)clearRecoveryHoldIfAdvanced:(int64_t)audibleFrames {
    if (atomic_load_explicit(&_atomicRecoveringAwaitingAdvance, memory_order_acquire) == 0) {
        return;
    }
    int64_t cursor = atomic_load_explicit(&_atomicRecoverCursorFrames, memory_order_acquire);
    int64_t threshold = cursor + (int64_t)_maxFrames;
    if (audibleFrames > threshold) {
        if (atomic_exchange_explicit(&_atomicRecoveringAwaitingAdvance, 0, memory_order_acq_rel) != 0) {
            SpatialAudioDiagnosticLogBlock logger = self.diagnosticLogHandler;
            if (logger) {
                NSString *msg = [NSString stringWithFormat:@"spatial.recover.cleared mono_audible=%.3f cursor=%.3f",
                                 (double)audibleFrames / _sampleRate,
                                 (double)cursor / _sampleRate];
                logger(msg);
            }
        }
    }
}

- (BOOL)isAwaitingPostRecoveryAdvance {
    if (atomic_load_explicit(&_atomicRecoveringAwaitingAdvance, memory_order_acquire) == 0) {
        return NO;
    }
    uint8_t active = atomic_load_explicit(&_atomicRunning, memory_order_acquire);
    if (!active) {
        return NO;
    }
    int64_t enqueued = atomic_load_explicit(&_atomicEnqueuedFrames, memory_order_acquire);
    int64_t rawAudible = llround([self currentAudibleSeconds] * _sampleRate);
    int64_t mono = [self monotonicAudibleFramesWithObserved:rawAudible enqueued:enqueued];
    [self clearRecoveryHoldIfAdvanced:mono];
    return atomic_load_explicit(&_atomicRecoveringAwaitingAdvance, memory_order_acquire) != 0;
}

- (int64_t)monotonicAudibleFramesWithObserved:(int64_t)observed enqueued:(int64_t)enqueued {
    int64_t clamped = MAX(0, MIN(observed, enqueued));
    int64_t prev = atomic_load_explicit(&_atomicAudibleHighWaterFrames, memory_order_acquire);
    if (prev > enqueued) {
        prev = enqueued;
    }
    while (clamped > prev) {
        if (atomic_compare_exchange_weak_explicit(
                &_atomicAudibleHighWaterFrames,
                &prev,
                clamped,
                memory_order_acq_rel,
                memory_order_acquire)) {
            return clamped;
        }
        if (prev > enqueued) {
            return enqueued;
        }
    }
    return prev;
}

- (void)noteRenderedFrames:(AVAudioFrameCount)frames {
    if (frames == 0) {
        return;
    }
    atomic_fetch_add_explicit(&_atomicEnqueuedFrames, (int64_t)frames, memory_order_release);
}

- (double)bufferedLeadSeconds {
    uint8_t active = atomic_load_explicit(&_atomicRunning, memory_order_acquire);
    uint8_t holding = atomic_load_explicit(&_atomicHoldingPausedBuffer, memory_order_acquire);
    uint8_t draining = atomic_load_explicit(&_atomicDrainingTail, memory_order_acquire);
    if (!active && !holding && !draining) {
        return 0.0;
    }
    int64_t enqueued = atomic_load_explicit(&_atomicEnqueuedFrames, memory_order_acquire);
    double audible;
    if (holding) {
        audible = (double)atomic_load_explicit(&_atomicResumeFrames, memory_order_acquire) / _sampleRate;
    } else {
        int64_t rawAudible = llround([self currentAudibleSeconds] * _sampleRate);
        int64_t mono = [self monotonicAudibleFramesWithObserved:rawAudible enqueued:enqueued];
        [self clearRecoveryHoldIfAdvanced:mono];
        audible = (double)mono / _sampleRate;
    }
    double lead = ((double)enqueued / _sampleRate) - audible;
    if (!isfinite(lead) || lead < 0.0) {
        return 0.0;
    }
    double maxLead = (double)_historyCapacity / _sampleRate;
    return MIN(lead, maxLead);
}

- (uint64_t)hostTicksFromSeconds:(double)seconds {
    if (!isfinite(seconds) || seconds <= 0.0) {
        return 0;
    }
    double ticks = seconds * _hostTicksPerSecond;
    if (!isfinite(ticks) || ticks <= 0.0) {
        return 0;
    }
    return (uint64_t)llround(ticks);
}

- (double)secondsFromHostTicks:(uint64_t)ticks {
    return (double)ticks * _secondsPerHostTick;
}

- (void)clearAnchor {
    uint64_t seq = atomic_load_explicit(&_anchorSeq, memory_order_relaxed);
    atomic_store_explicit(&_anchorSeq, seq + 1, memory_order_release);
    atomic_store_explicit(&_anchorValid, 0, memory_order_relaxed);
    atomic_store_explicit(&_anchorSampleTime, 0, memory_order_relaxed);
    atomic_store_explicit(&_anchorHostTime, 0, memory_order_relaxed);
    atomic_store_explicit(&_anchorSeq, seq + 2, memory_order_release);
}

- (void)updateAnchorWithEngineSampleTime:(AVAudioFramePosition)sampleTime hostTime:(uint64_t)hostTime {
    uint64_t seq = atomic_load_explicit(&_anchorSeq, memory_order_relaxed);
    atomic_store_explicit(&_anchorSeq, seq + 1, memory_order_release);
    atomic_store_explicit(&_anchorSampleTime, (int64_t)sampleTime, memory_order_relaxed);
    atomic_store_explicit(&_anchorHostTime, hostTime, memory_order_relaxed);
    atomic_store_explicit(&_anchorValid, 1, memory_order_relaxed);
    atomic_store_explicit(&_anchorSeq, seq + 2, memory_order_release);
}

- (BOOL)readAnchorSampleTime:(AVAudioFramePosition *)outSampleTime hostTime:(uint64_t *)outHostTime {
    for (int attempt = 0; attempt < 8; attempt++) {
        uint64_t seq1 = atomic_load_explicit(&_anchorSeq, memory_order_acquire);
        if ((seq1 & 1ULL) != 0ULL) {
            continue;
        }
        uint8_t valid = atomic_load_explicit(&_anchorValid, memory_order_relaxed);
        int64_t sample = atomic_load_explicit(&_anchorSampleTime, memory_order_relaxed);
        uint64_t host = atomic_load_explicit(&_anchorHostTime, memory_order_relaxed);
        uint64_t seq2 = atomic_load_explicit(&_anchorSeq, memory_order_acquire);
        if (seq1 == seq2) {
            if (!valid || host == 0) {
                return NO;
            }
            if (outSampleTime) {
                *outSampleTime = (AVAudioFramePosition)sample;
            }
            if (outHostTime) {
                *outHostTime = host;
            }
            return YES;
        }
    }
    return NO;
}

- (uint64_t)audibleHostTimeForEngineSampleTime:(AVAudioFramePosition)engineSampleTime {
    AVAudioFramePosition anchorSample = 0;
    uint64_t anchorHost = 0;
    if (![self readAnchorSampleTime:&anchorSample hostTime:&anchorHost]) {
        return 0;
    }
    if (engineSampleTime >= anchorSample) {
        double dt = (double)(engineSampleTime - anchorSample) / _sampleRate;
        return anchorHost + [self hostTicksFromSeconds:dt];
    }
    double dt = (double)(anchorSample - engineSampleTime) / _sampleRate;
    uint64_t deltaTicks = [self hostTicksFromSeconds:dt];
    return anchorHost > deltaTicks ? (anchorHost - deltaTicks) : 0;
}

- (AVAudioFramePosition)engineSampleTimeForHostTime:(uint64_t)targetHostTime {
    if (targetHostTime == 0) {
        return -1;
    }
    AVAudioFramePosition anchorSample = 0;
    uint64_t anchorHost = 0;
    if (![self readAnchorSampleTime:&anchorSample hostTime:&anchorHost]) {
        return -1;
    }
    if (targetHostTime >= anchorHost) {
        double dt = [self secondsFromHostTicks:(targetHostTime - anchorHost)];
        return anchorSample + (AVAudioFramePosition)llround(dt * _sampleRate);
    }
    double dt = [self secondsFromHostTicks:(anchorHost - targetHostTime)];
    AVAudioFramePosition delta = (AVAudioFramePosition)llround(dt * _sampleRate);
    return anchorSample > delta ? (anchorSample - delta) : 0;
}

- (uint64_t)bumpStateEpochLocked {
    self->_stateEpoch++;
    atomic_store_explicit(&self->_atomicStateEpoch, self->_stateEpoch, memory_order_release);
    return self->_stateEpoch;
}

- (void)setEnqueuedFramesLocked:(int64_t)frames {
    if (frames == 0) {
        _historyEnd = 0;
        _resumeTime = kCMTimeZero;
        atomic_store_explicit(&_atomicAudibleHighWaterFrames, 0, memory_order_release);
        atomic_store_explicit(&_atomicRecoverCursorFrames, 0, memory_order_release);
        atomic_store_explicit(&_atomicRecoveringAwaitingAdvance, 0, memory_order_release);
    }
    _enqueuedFrames = frames;
    atomic_store_explicit(&_atomicEnqueuedFrames, MAX(frames, _historyEnd), memory_order_release);
}

- (void)setRunningFlagLocked:(BOOL)running {
    _running = running;
    atomic_store_explicit(&_atomicRunning, running ? 1 : 0, memory_order_release);
}

- (void)setDrainingFlagLocked:(BOOL)draining {
    _drainingTail = draining;
    atomic_store_explicit(&_atomicDrainingTail, draining ? 1 : 0, memory_order_release);
}

- (void)stopPumpLocked {
    if (_pumpTimer) {
        dispatch_source_cancel(_pumpTimer);
        _pumpTimer = nil;
    }
    if (_requestingMediaData && _renderer) {
        [_renderer stopRequestingMediaData];
        _requestingMediaData = NO;
    }
}

- (void)startPumpLocked {
    // Do NOT register requestMediaDataWhenReadyOnQueue: alongside a lead cap:
    // returning while isReadyForMoreMediaData == YES triggers a 100% CPU busy-spin loop.
    // The periodic dispatch timer wakes every 12ms, fills up to kMaxQueuedLeadSeconds, and sleeps.
    if (!_pumpTimer) {
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _pumpQueue);
        dispatch_source_set_timer(
            timer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)kPumpIntervalNanos),
            kPumpIntervalNanos,
            kPumpLeewayNanos
        );
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                return;
            }
            [strongSelf pumpLocked];
        });
        _pumpTimer = timer;
        dispatch_resume(timer);
    }
}

- (BOOL)enqueueNextSliceLocked:(double)leadSecondsBeforeEnqueue {
    if (!_renderer || !_formatDescription || !_pullBlock || !_leftScratch || !_rightScratch) {
        return NO;
    }

    size_t bufferListSize = sizeof(AudioBufferList) + sizeof(AudioBuffer);
    uint8_t storage[bufferListSize];
    AudioBufferList *abl = (AudioBufferList *)storage;

    AVAudioFramePosition engineSampleTime = 0;
    const int64_t pending = _historyEnd - _enqueuedFrames;
    const int64_t index = _enqueuedFrames % _historyCapacity;
    const AVAudioFrameCount targetFrames = (pending > 0)
        ? (AVAudioFrameCount)MIN(pending, MIN((int64_t)_enqueueChunkFrames, _historyCapacity - index))
        : _enqueueChunkFrames;
    if (targetFrames == 0) {
        return NO;
    }

    size_t maxByteCount = (size_t)targetFrames * sizeof(float) * 2;
    CMBlockBufferRef blockBuffer = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault,
        NULL,
        maxByteCount,
        kCFAllocatorDefault,
        NULL,
        0,
        maxByteCount,
        kCMBlockBufferAssureMemoryNowFlag,
        &blockBuffer
    );
    if (status != noErr || !blockBuffer) {
        return NO;
    }

    size_t lengthAtOffset = 0;
    size_t totalLength = 0;
    char *dataPtr = NULL;
    status = CMBlockBufferGetDataPointer(blockBuffer, 0, &lengthAtOffset, &totalLength, &dataPtr);
    if (status != noErr || !dataPtr || totalLength < maxByteCount) {
        CFRelease(blockBuffer);
        return NO;
    }

    AVAudioFrameCount produced = 0;
    if (pending > 0) {
        produced = targetFrames;
        engineSampleTime = _engineEnd - pending;
        memcpy(dataPtr, _history + index, (size_t)produced * sizeof(float) * 2);
    } else {
        while (produced < targetFrames) {
            AVAudioFrameCount want = MIN(_maxFrames, targetFrames - produced);
            abl->mNumberBuffers = 2;
            abl->mBuffers[0].mNumberChannels = 1;
            abl->mBuffers[0].mDataByteSize = want * (UInt32)sizeof(float);
            abl->mBuffers[0].mData = _leftScratch;
            abl->mBuffers[1].mNumberChannels = 1;
            abl->mBuffers[1].mDataByteSize = want * (UInt32)sizeof(float);
            abl->mBuffers[1].mData = _rightScratch;

            AVAudioFramePosition sliceSampleTime = 0;
            AVAudioFrameCount subProduced = _pullBlock(want, abl, &sliceSampleTime);
            if (subProduced == 0) {
                break;
            }
            if (subProduced > want) {
                subProduced = want;
            }
            if (produced == 0) {
                engineSampleTime = sliceSampleTime;
            }
            DSPSplitComplex split = { _leftScratch, _rightScratch };
            size_t dstOffsetBytes = (size_t)produced * sizeof(float) * 2;
            vDSP_ztoc(&split, 1, (DSPComplex *)(dataPtr + dstOffsetBytes), 2, (vDSP_Length)subProduced);
            produced += subProduced;
            if (subProduced < want) {
                break;
            }
        }
        if (produced == 0) {
            CFRelease(blockBuffer);
            return NO;
        }
        size_t byteCount = (size_t)produced * sizeof(float) * 2;
        if (_history) {
            size_t first = MIN((int64_t)produced, _historyCapacity - index) * sizeof(*_history);
            memcpy(_history + index, dataPtr, first);
            memcpy(_history, dataPtr + first, byteCount - first);
            _historyEnd = _enqueuedFrames + produced;
            _engineEnd = engineSampleTime + produced;
        }
    }

    size_t byteCount = (size_t)produced * sizeof(float) * 2;
    if (byteCount < maxByteCount) {
        CMBlockBufferRef trimmed = NULL;
        OSStatus trimStatus = CMBlockBufferCreateWithBufferReference(
            kCFAllocatorDefault,
            blockBuffer,
            0,
            byteCount,
            0,
            &trimmed
        );
        CFRelease(blockBuffer);
        if (trimStatus != noErr || !trimmed) {
            return NO;
        }
        blockBuffer = trimmed;
    }

    if (_fadeInAppliedFrames < _fadeInTotalFrames) {
        float *interleaved = (float *)dataPtr;
        float denom = (float)MAX((AVAudioFrameCount)1, _fadeInTotalFrames);
        for (AVAudioFrameCount i = 0; i < produced; i++) {
            AVAudioFrameCount pos = _fadeInAppliedFrames + i;
            if (pos >= _fadeInTotalFrames) {
                break;
            }
            float t = (float)pos / denom;
            float gain = 0.5f * (1.0f - cosf((float)M_PI * t));
            interleaved[i * 2] *= gain;
            interleaved[i * 2 + 1] *= gain;
        }
        _fadeInAppliedFrames = MIN(_fadeInTotalFrames, _fadeInAppliedFrames + produced);
    }

    CMTime pts = CMTimeMake(_enqueuedFrames, _timescale);
    CMSampleBufferRef sampleBuffer = NULL;
    status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        kCFAllocatorDefault,
        blockBuffer,
        _formatDescription,
        (CMItemCount)produced,
        pts,
        NULL,
        &sampleBuffer
    );
    CFRelease(blockBuffer);

    if (status != noErr || !sampleBuffer) {
        return NO;
    }

    [_renderer enqueueSampleBuffer:sampleBuffer];
    CFRelease(sampleBuffer);

    [self setEnqueuedFramesLocked:_enqueuedFrames + (int64_t)produced];

    uint64_t nowHost = mach_absolute_time();
    uint64_t leadTicks = [self hostTicksFromSeconds:MAX(0.0, leadSecondsBeforeEnqueue)];
    [self updateAnchorWithEngineSampleTime:engineSampleTime hostTime:nowHost + leadTicks];
    return YES;
}

- (void)armFadeInWithFramesLocked:(AVAudioFrameCount)frames {
    _fadeInTotalFrames = frames;
    _fadeInAppliedFrames = 0;
}

- (void)recoverOutputLocked:(BOOL)rebuild {
    [self stopPumpLocked];
    int64_t rawAudible = llround([self currentAudibleSeconds] * _sampleRate);
    int64_t audible = [self monotonicAudibleFramesWithObserved:rawAudible enqueued:_historyEnd];
    int64_t first = MAX(0, _historyEnd - _historyCapacity);
    int64_t cursor = MIN(_historyEnd, MAX(first, audible));
    SpatialAudioDiagnosticLogBlock logger = self.diagnosticLogHandler;
    if (logger) {
        NSString *msg = [NSString stringWithFormat:@"spatial.recover rebuild=%d raw_audible=%.3f mono_audible=%.3f cursor=%.3f history_end=%.3f lead_ms=%.1f",
                         rebuild ? 1 : 0,
                         (double)rawAudible / _sampleRate,
                         (double)audible / _sampleRate,
                         (double)cursor / _sampleRate,
                         (double)_historyEnd / _sampleRate,
                         ((double)(_historyEnd - cursor) / _sampleRate) * 1000.0];
        logger(msg);
    }
    _resumeTime = CMTimeMake(cursor, _timescale);
    [_synchronizer setRate:0.0f time:_resumeTime];
    if (rebuild) {
        [self installFreshRendererLocked];
    } else {
        [_renderer flush];
    }
    // Keep the original PTS and the unread suffix across partial primes and repeated flushes.
    _enqueuedFrames = cursor;
    atomic_store_explicit(&_atomicEnqueuedFrames, MAX(cursor, _historyEnd), memory_order_release);
    atomic_store_explicit(&_atomicRecoverCursorFrames, cursor, memory_order_release);
    atomic_store_explicit(&_atomicRecoveringAwaitingAdvance, 1, memory_order_release);
    [self clearAnchor];
    [self armFadeInWithFramesLocked:kFadeInFramesAfterSpatialReset];
    [self primeAndStartSynchronizerIfNeededLocked];
    [self startPumpLocked];
    SpatialAudioRecoveryStartedBlock recoveryHandler = self.recoveryStartedHandler;
    if (recoveryHandler) {
        recoveryHandler();
    }
}

- (void)primeAndStartSynchronizerIfNeededLocked {
    if (!_running || _drainingTail || !_renderer) {
        return;
    }
    int enqueuedChunks = 0;
    for (int i = 0; i < kPrimeChunkCount; i++) {
        if (![_renderer isReadyForMoreMediaData]) {
            break;
        }
        double audible = [self currentAudibleSeconds];
        double lead = ((double)_enqueuedFrames / _sampleRate) - audible;
        if (lead >= kMaxQueuedLeadSeconds) {
            break;
        }
        if (![self enqueueNextSliceLocked:lead]) {
            break;
        }
        enqueuedChunks++;
    }
    if (enqueuedChunks > 0 && _synchronizer.rate == 0.0f) {
        [_synchronizer setRate:1.0f time:_resumeTime];
    }
}

- (void)pumpLocked {
    if (!_running || _drainingTail) {
        return;
    }
    if (_renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [self recoverOutputLocked:YES];
        return;
    }

    int iterations = 0;
    const int maxIterations = (_synchronizer.rate == 0.0f) ? kPrimeChunkCount : 16;
    while (iterations < maxIterations && _running && !_drainingTail && [_renderer isReadyForMoreMediaData]) {
        double audible = [self currentAudibleSeconds];
        double lead = ((double)_enqueuedFrames / _sampleRate) - audible;
        if (lead >= kMaxQueuedLeadSeconds) {
            break;
        }
        if (![self enqueueNextSliceLocked:lead]) {
            break;
        }
        iterations++;
    }

    if (_running && !_drainingTail && _synchronizer.rate == 0.0f && _enqueuedFrames > _resumeTime.value) {
        [_synchronizer setRate:1.0f time:_resumeTime];
    }
}

- (void)refreshAnchorForResumedBufferLocked {
    if (_historyEnd <= 0) {
        [self clearAnchor];
        return;
    }
    double resumeSeconds = CMTimeGetSeconds(_resumeTime);
    if (!isfinite(resumeSeconds) || resumeSeconds < 0.0) {
        resumeSeconds = 0.0;
    }
    double lead = MAX(0.0, ((double)_historyEnd / _sampleRate) - resumeSeconds);
    uint64_t nowHost = mach_absolute_time();
    uint64_t leadTicks = [self hostTicksFromSeconds:lead];
    [self updateAnchorWithEngineSampleTime:_engineEnd hostTime:nowHost + leadTicks];
}

- (BOOL)startAndReturnError:(NSError * _Nullable * _Nullable)outError {
    __block BOOL ok = YES;
    __block NSError *startError = nil;
    [self runOnPumpQueueSync:^{
        if (!self->_formatDescription) {
            ok = NO;
            startError = [NSError errorWithDomain:@"SpatialAudioOutputRenderer"
                                             code:-1
                                         userInfo:@{NSLocalizedDescriptionKey: @"Failed to create stereo audio format description"}];
            return;
        }
        if (self->_running && !self->_drainingTail) {
            [self startPumpLocked];
            [self pumpLocked];
            return;
        }
        if (self->_pausedHoldingBuffer && !self->_drainingTail
            && self->_renderer && self->_renderer.status != AVQueuedSampleBufferRenderingStatusFailed) {
            [self bumpStateEpochLocked];
            self->_pausedHoldingBuffer = NO;
            atomic_store_explicit(&self->_atomicHoldingPausedBuffer, 0, memory_order_release);
            [self setRunningFlagLocked:YES];
            [self->_synchronizer setRate:1.0f time:self->_resumeTime];
            [self refreshAnchorForResumedBufferLocked];
            [self startPumpLocked];
            [self pumpLocked];
            return;
        }
        [self bumpStateEpochLocked];
        self->_pausedHoldingBuffer = NO;
        atomic_store_explicit(&self->_atomicHoldingPausedBuffer, 0, memory_order_release);
        BOOL wasDraining = self->_drainingTail;
        [self setDrainingFlagLocked:NO];
        if (wasDraining) {
            self->_resumeTime = kCMTimeZero;
            [self->_synchronizer setRate:0.0f time:kCMTimeZero];
            [self->_renderer flush];
            [self setEnqueuedFramesLocked:0];
            [self clearAnchor];
        }
        if (self->_renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            [self installFreshRendererLocked];
            self->_resumeTime = kCMTimeZero;
            [self setEnqueuedFramesLocked:0];
            [self clearAnchor];
        }
        [self setRunningFlagLocked:YES];
        if (self->_enqueuedFrames == 0) {
            self->_resumeTime = kCMTimeZero;
            [self->_synchronizer setRate:0.0f time:kCMTimeZero];
            [self armFadeInWithFramesLocked:kFadeInFramesAfterReset];
        }
        [self primeAndStartSynchronizerIfNeededLocked];
        [self startPumpLocked];
    }];
    if (!ok && outError) {
        *outError = startError;
    }
    return ok;
}

- (BOOL)pauseHoldingBuffer {
    __block BOOL held = NO;
    [self runOnPumpQueueSync:^{
        if (!self->_running || self->_drainingTail || !self->_renderer
            || self->_renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            return;
        }
        [self bumpStateEpochLocked];
        [self stopPumpLocked];
        double audible = [self currentAudibleSeconds];
        int64_t audibleFrames = llround(audible * self->_sampleRate);
        int64_t first = MAX(0, self->_historyEnd - self->_historyCapacity);
        int64_t cursor = MIN(self->_historyEnd, MAX(first, audibleFrames));
        self->_resumeTime = CMTimeMake(cursor, self->_timescale);
        atomic_store_explicit(&self->_atomicResumeFrames, cursor, memory_order_release);
        [self setRunningFlagLocked:NO];
        [self setDrainingFlagLocked:NO];
        self->_pausedHoldingBuffer = YES;
        atomic_store_explicit(&self->_atomicHoldingPausedBuffer, 1, memory_order_release);
        atomic_store_explicit(&self->_atomicRecoveringAwaitingAdvance, 0, memory_order_release);
        [self->_synchronizer setRate:0.0f time:self->_resumeTime];
        held = YES;
    }];
    return held;
}

- (BOOL)resumeHoldingBuffer {
    __block BOOL resumed = NO;
    [self runOnPumpQueueSync:^{
        if (!self->_pausedHoldingBuffer || self->_drainingTail || !self->_renderer
            || self->_renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            return;
        }
        [self bumpStateEpochLocked];
        self->_pausedHoldingBuffer = NO;
        atomic_store_explicit(&self->_atomicHoldingPausedBuffer, 0, memory_order_release);
        [self setRunningFlagLocked:YES];
        [self->_synchronizer setRate:1.0f time:self->_resumeTime];
        [self refreshAnchorForResumedBufferLocked];
        [self startPumpLocked];
        [self pumpLocked];
        resumed = YES;
    }];
    return resumed;
}

- (void)pauseWithTailDrain:(BOOL)drainTail {
    [self runOnPumpQueueSync:^{
        uint64_t epoch = [self bumpStateEpochLocked];
        [self stopPumpLocked];
        self->_pausedHoldingBuffer = NO;
        atomic_store_explicit(&self->_atomicHoldingPausedBuffer, 0, memory_order_release);
        atomic_store_explicit(&self->_atomicResumeFrames, 0, memory_order_release);

        if (!drainTail) {
            [self setRunningFlagLocked:NO];
            [self setDrainingFlagLocked:NO];
            self->_resumeTime = kCMTimeZero;
            if (self->_renderer) {
                self->_renderer.volume = 1.0f;
            }
            [self->_synchronizer setRate:0.0f time:kCMTimeZero];
            [self->_renderer flush];
            [self setEnqueuedFramesLocked:0];
            [self clearAnchor];
            return;
        }

        double audible = [self currentAudibleSeconds];
        double lead = MAX(0.0, ((double)self->_enqueuedFrames / self->_sampleRate) - audible);
        if (lead <= 0.001) {
            [self setRunningFlagLocked:NO];
            [self setDrainingFlagLocked:NO];
            self->_resumeTime = kCMTimeZero;
            if (self->_renderer) {
                self->_renderer.volume = 1.0f;
            }
            [self->_synchronizer setRate:0.0f time:kCMTimeZero];
            [self->_renderer flush];
            [self setEnqueuedFramesLocked:0];
            [self clearAnchor];
            return;
        }

        [self setRunningFlagLocked:NO];
        [self setDrainingFlagLocked:YES];
        double delay = MIN(0.65, lead + 0.015);
        __weak typeof(self) weakSelf = self;
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)llround(delay * (double)NSEC_PER_SEC)),
            self->_pumpQueue,
            ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || strongSelf->_stateEpoch != epoch) {
                    return;
                }
                [strongSelf setDrainingFlagLocked:NO];
                strongSelf->_resumeTime = kCMTimeZero;
                if (strongSelf->_renderer) {
                    strongSelf->_renderer.volume = 1.0f;
                }
                [strongSelf->_synchronizer setRate:0.0f time:kCMTimeZero];
                [strongSelf->_renderer flush];
                [strongSelf setEnqueuedFramesLocked:0];
                [strongSelf clearAnchor];
            }
        );
    }];
}

- (void)flush {
    [self runOnPumpQueueSync:^{
        [self bumpStateEpochLocked];
        [self stopPumpLocked];
        self->_pausedHoldingBuffer = NO;
        atomic_store_explicit(&self->_atomicHoldingPausedBuffer, 0, memory_order_release);
        atomic_store_explicit(&self->_atomicResumeFrames, 0, memory_order_release);
        [self setDrainingFlagLocked:NO];
        self->_resumeTime = kCMTimeZero;
        if (self->_renderer) {
            self->_renderer.volume = 1.0f;
        }
        [self->_synchronizer setRate:0.0f time:kCMTimeZero];
        [self->_renderer flush];
        [self setEnqueuedFramesLocked:0];
        [self clearAnchor];
        if (self->_running) {
            [self armFadeInWithFramesLocked:kFadeInFramesAfterReset];
            [self primeAndStartSynchronizerIfNeededLocked];
            [self startPumpLocked];
        }
    }];
}

- (void)stop {
    [self pauseWithTailDrain:NO];
}

@end
