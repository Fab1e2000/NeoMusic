#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef AVAudioFrameCount (^SpatialAudioRenderPullBlock)(
    AVAudioFrameCount frameCount,
    AudioBufferList * _Nonnull outBuffers,
    AVAudioFramePosition * _Nullable outEngineSampleTime
);

@interface SpatialAudioOutputRenderer : NSObject

@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) AVAudioFrameCount maximumFramesPerSlice;
@property (nonatomic, readonly) double bufferedLeadSeconds;
@property (nonatomic, readonly) AVAudioSpatializationFormats allowedAudioSpatializationFormats;
@property (nonatomic, readonly) BOOL delaysRateChangeUntilHasSufficientMediaData;
@property (nonatomic, readonly) BOOL isRunning;
@property (nonatomic, readonly) BOOL isHoldingPausedBuffer;
@property (nonatomic) float volume;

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

- (uint64_t)audibleHostTimeForEngineSampleTime:(AVAudioFramePosition)engineSampleTime;
- (AVAudioFramePosition)engineSampleTimeForHostTime:(uint64_t)targetHostTime;

@end

NS_ASSUME_NONNULL_END
