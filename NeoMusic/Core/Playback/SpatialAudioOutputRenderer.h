#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef AVAudioFrameCount (^SpatialAudioRenderPullBlock)(
    AVAudioFrameCount frameCount,
    AudioBufferList * _Nonnull outBuffers,
    AVAudioFramePosition * _Nullable outEngineSampleTime
);

typedef void (^SpatialAudioDiagnosticLogBlock)(NSString * _Nonnull message);
typedef void (^SpatialAudioRecoveryStartedBlock)(void);

@interface SpatialAudioOutputRenderer : NSObject

@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) AVAudioFrameCount maximumFramesPerSlice;
@property (nonatomic, readonly) double bufferedLeadSeconds;
@property (nonatomic, readonly) AVAudioSpatializationFormats allowedAudioSpatializationFormats;
@property (nonatomic, readonly) BOOL delaysRateChangeUntilHasSufficientMediaData;
@property (nonatomic, readonly) BOOL isRunning;
@property (nonatomic, readonly) BOOL isHoldingPausedBuffer;
@property (nonatomic, readonly) BOOL isAwaitingPostRecoveryAdvance;
@property (nonatomic) float volume;
@property (atomic, copy, nullable) SpatialAudioDiagnosticLogBlock diagnosticLogHandler;
@property (atomic, copy, nullable) SpatialAudioRecoveryStartedBlock recoveryStartedHandler;

- (instancetype)initWithSampleRate:(double)sampleRate
             maximumFramesPerSlice:(AVAudioFrameCount)maxFrames
                         pullBlock:(SpatialAudioRenderPullBlock)pullBlock NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (BOOL)startAndReturnError:(NSError * _Nullable * _Nullable)outError;
- (BOOL)pauseHoldingBuffer;
- (BOOL)resumeHoldingBuffer;
- (void)pauseWithTailDrain:(BOOL)drainTail;
- (void)flush;
- (void)stop;

- (void)noteRenderedFrames:(AVAudioFrameCount)frames;
- (uint64_t)audibleHostTimeForEngineSampleTime:(AVAudioFramePosition)engineSampleTime;
- (AVAudioFramePosition)engineSampleTimeForHostTime:(uint64_t)targetHostTime;

@end

NS_ASSUME_NONNULL_END
