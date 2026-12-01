#import "AudioSpectrumAnalyzer.h"
#import <MediaToolbox/MediaToolbox.h>
#import <Accelerate/Accelerate.h>
#import <stdatomic.h>
#define N 2048
typedef struct {
    FFTSetup fft;
    float window[N], input[N], work[N], real[N/2], imag[N/2], power[N/2];
    float ceiling, displayed[5];
    int hop;
    int filled;
    double rate;
    BOOL supported;
    _Atomic(unsigned int) consumers;
    _Atomic(unsigned long) generation, displayedGeneration;
    _Atomic(float) levels[5];
    _Atomic(unsigned long) samples;
} Analysis;
static void initializeWindow(Analysis *s) {
    vDSP_hann_window(s->window,N,vDSP_HANN_NORM);
    s->ceiling=-20;
    s->hop=MAX(1,MIN(N,(int)lround(s->rate/120)));
}
// Only the audio writer resets the non-atomic window and smoothing state.
static void beginSubscribedBuffer(Analysis *s) {
    unsigned long generation = atomic_load(&s->generation);
    if (generation == atomic_load(&s->displayedGeneration)) return;
    s->filled = 0;
    s->ceiling = -20;
    memset(s->displayed, 0, sizeof(s->displayed));
    for (int i = 0; i < 5; i++) atomic_store(&s->levels[i], 0);
    atomic_store(&s->displayedGeneration, generation);
}
static void analyze(Analysis *s) {
    vDSP_vmul(s->input,1,s->window,1,s->work,1,N);
    DSPSplitComplex z={s->real,s->imag};
    vDSP_ctoz((DSPComplex *)s->work,2,&z,1,N/2);
    vDSP_fft_zrip(s->fft,&z,1,11,FFT_FORWARD);
    s->imag[0]=0;
    vDSP_zvmags(&z,1,s->power,1,N/2);
    const float edges[]={20,120,300,900,3000,12000};
    float db[5], loudest=-140;
    for(int b=0;b<5;b++) {
        int lo=MAX(1,(int)floor(edges[b]*N/s->rate));
        int hi=MIN(N/2-1,(int)ceil(edges[b+1]*N/s->rate));
        float sum=0;
        for(int k=lo;k<=hi;k++) sum+=s->power[k];
        db[b]=20*log10f(fmaxf(sqrtf(sum)/N,1e-7f));
        loudest=fmaxf(loudest,db[b]);
    }
    float dt=(float)s->hop/s->rate;
    s->ceiling=fmaxf(-35,fmaxf(loudest,s->ceiling-dt*3));
    for(int b=0;b<5;b++) {
        float target=db[b]<-65 ? 0 : powf(fmaxf(0,(db[b]-s->ceiling+24)/32),1.6f);
        target=fminf(1,target);
        float tau=target>s->displayed[b] ? 0.025f : 0.170f;
        float alpha=1-expf(-dt/tau);
        s->displayed[b]+=(target-s->displayed[b])*alpha;
        atomic_store(&s->levels[b],s->displayed[b]);
    }
}
static void initTap(MTAudioProcessingTapRef tap, void *client, void **storage) {*storage=client;}
static void finalizeTap(MTAudioProcessingTapRef tap) {
    Analysis *s=MTAudioProcessingTapGetStorage(tap);
    vDSP_destroy_fftsetup(s->fft); free(s);
}
static void prepareTap(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *f) {
    Analysis *s=MTAudioProcessingTapGetStorage(tap);
    s->rate=f->mSampleRate;
    s->supported=f->mFormatID==kAudioFormatLinearPCM && (f->mFormatFlags & kAudioFormatFlagIsFloat) && f->mBitsPerChannel==32;
    s->filled=0;
    s->hop=MAX(1,MIN(N,(int)lround(s->rate/120)));
    s->ceiling=-20;
    memset(s->displayed,0,sizeof(s->displayed));
    for(int i=0;i<5;i++) atomic_store(&s->levels[i],0);
}
static void processTap(MTAudioProcessingTapRef tap, CMItemCount frames, MTAudioProcessingTapFlags flags, AudioBufferList *buffers, CMItemCount *outFrames, MTAudioProcessingTapFlags *outFlags) {
    if(MTAudioProcessingTapGetSourceAudio(tap,frames,buffers,outFlags,NULL,outFrames)!=noErr) { *outFrames=0; return; }
    Analysis *s=MTAudioProcessingTapGetStorage(tap);
    if(!atomic_load_explicit(&s->consumers, memory_order_relaxed) || !s->supported || !buffers->mNumberBuffers) return;
    beginSubscribedBuffer(s);
    for(int i=0;i<*outFrames;i++) {
        float mono=0;
        int count=0;
        for (UInt32 b=0;b<buffers->mNumberBuffers;b++) {
            const AudioBuffer *buffer=&buffers->mBuffers[b];
            const float *data=buffer->mData;
            if (!data) continue;
            for (UInt32 c=0;c<buffer->mNumberChannels;c++) {
                mono+=data[i*buffer->mNumberChannels+c]; count++;
            }
        }
        s->input[s->filled++]=count ? mono/count : 0;
        if(s->filled==N) {
            analyze(s);
            memmove(s->input,s->input+s->hop,(N-s->hop)*sizeof(float));
            s->filled=N-s->hop;
        }
    }
    atomic_fetch_add(&s->samples,*outFrames);
}
@implementation AudioSpectrumAnalyzer {
    MTAudioProcessingTapRef _tap;
    Analysis *_state;
}
// Both realtime setup and one-shot analysis use the same fallible allocation.
+ (void *)allocateAnalysisStorage { return calloc(1, sizeof(Analysis)); }
+ (FFTSetup)createAnalysisFFT { return vDSP_create_fftsetup(11, kFFTRadix2); }
+ (Analysis *)allocateAnalysis {
    Analysis *s = [self allocateAnalysisStorage];
    if (!s) return NULL;
    s->fft = [self createAnalysisFFT];
    if (!s->fft) { free(s); return NULL; }
    return s;
}
- (instancetype)init {
    if ((self = [super init])) {
        _state = [[self class] allocateAnalysis];
        if (!_state) return nil;
        _state->rate = 44100;
        initializeWindow(_state);
    }
    return self;
}
- (void)addConsumer {
    if (_state) atomic_fetch_add_explicit(&_state->consumers, 1, memory_order_relaxed);
}
- (void)removeConsumer {
    if (!_state) return;
    unsigned int consumers = atomic_load(&_state->consumers);
    while (consumers > 0) {
        if (atomic_compare_exchange_weak(&_state->consumers, &consumers, consumers - 1)) {
            if (consumers == 1) atomic_fetch_add(&_state->generation, 1);
            return;
        }
    }
}
- (void)consumeBuffer:(AVAudioPCMBuffer *)buffer {
    [self consumePCMBufferList:buffer.audioBufferList frameCount:buffer.frameLength format:buffer.format];
}
- (void)consumePCMBufferList:(const AudioBufferList *)buffers frameCount:(AVAudioFrameCount)frameCount
                     format:(AVAudioFormat *)format {
    Analysis *s = _state;
    if (!s || !atomic_load_explicit(&s->consumers, memory_order_relaxed) || _tap || format.commonFormat != AVAudioPCMFormatFloat32) return;
    beginSubscribedBuffer(s);
    double rate = format.sampleRate;
    if (rate <= 0) return;
    if (s->rate != rate) {
        s->rate = rate; s->filled = 0;
        initializeWindow(s);
    }
    for (AVAudioFrameCount i = 0; i < frameCount; i++) {
        float mono = 0; UInt32 channels = 0;
        for (UInt32 b = 0; b < buffers->mNumberBuffers; b++) {
            const AudioBuffer *input = &buffers->mBuffers[b];
            const float *data = input->mData;
            if (!data) continue;
            for (UInt32 c = 0; c < input->mNumberChannels; c++) {
                mono += data[i * input->mNumberChannels + c]; channels++;
            }
        }
        s->input[s->filled++] = channels ? mono / channels : 0;
        if (s->filled == N) {
            analyze(s);
            memmove(s->input, s->input + s->hop, (N - s->hop) * sizeof(float));
            s->filled = N - s->hop;
        }
    }
    atomic_fetch_add(&s->samples, frameCount);
}
- (BOOL)attachToItem:(AVPlayerItem *)item track:(AVAssetTrack *)track {
    if(_tap || item.audioMix != nil) return NO;
    Analysis *s = [[self class] allocateAnalysis];
    if (!s) return NO;
    atomic_init(&s->consumers, atomic_load(&_state->consumers));
    initializeWindow(s);
    MTAudioProcessingTapCallbacks callbacks={kMTAudioProcessingTapCallbacksVersion_0,s,initTap,finalizeTap,prepareTap,NULL,processTap};
    if(MTAudioProcessingTapCreate(kCFAllocatorDefault,&callbacks,kMTAudioProcessingTapCreationFlag_PostEffects,&_tap)!=noErr) {
        vDSP_destroy_fftsetup(s->fft); free(s); return NO;
    }
    if (_state) { vDSP_destroy_fftsetup(_state->fft); free(_state); }
    _state=s;
    AVMutableAudioMixInputParameters *parameters=[AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
    parameters.audioTapProcessor=_tap;
    AVMutableAudioMix *mix=[AVMutableAudioMix audioMix]; mix.inputParameters=@[parameters]; item.audioMix=mix;
    return YES;
}
- (float)levelAtIndex:(NSInteger)i {
    if (!_state || i < 0 || i >= 5 || atomic_load(&_state->generation) != atomic_load(&_state->displayedGeneration)) return 0;
    return atomic_load(&_state->levels[i]);
}
- (unsigned long)sampleCount { return _state?atomic_load(&_state->samples):0; }
+ (NSArray<NSNumber *> *)levelsForPCM:(NSData *)pcm sampleRate:(double)rate {
    if (!isfinite(rate) || rate <= 0 || pcm.length < N*sizeof(float)) return @[@0,@0,@0,@0,@0];
    Analysis *s = [self allocateAnalysis];
    if (!s) return @[@0,@0,@0,@0,@0];
    s->rate=rate;
    initializeWindow(s);
    memcpy(s->input,pcm.bytes,N*sizeof(float)); analyze(s);
    NSArray *result=@[@(atomic_load(&s->levels[0])),@(atomic_load(&s->levels[1])),@(atomic_load(&s->levels[2])),@(atomic_load(&s->levels[3])),@(atomic_load(&s->levels[4]))];
    vDSP_destroy_fftsetup(s->fft); free(s); return result;
}
- (void)dealloc {
    if (_tap) CFRelease(_tap);
    else if (_state) { vDSP_destroy_fftsetup(_state->fft); free(_state); }
}
@end
