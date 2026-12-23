#import "AudioSpectrumAnalyzer.h"
#import <MediaToolbox/MediaToolbox.h>
#import <Accelerate/Accelerate.h>
#import <stdatomic.h>
#define N 2048
typedef struct {
    FFTSetup fft;
    float window[N], input[N], work[N], real[N/2], imag[N/2], power[N/2], temp[N];
    float ceiling, displayed[5];
    int bandLo[5], bandHi[5];
    float dt, alphaAttack, alphaRelease;
    int hop;
    int writeIndex;
    int totalFilled;
    int sinceHop;
    double rate;
    BOOL supported;
    _Atomic(unsigned int) consumers;
    _Atomic(unsigned long) generation, displayedGeneration;
    _Atomic(float) levels[5];
    _Atomic(unsigned long) samples;
} Analysis;

static void configureRate(Analysis *s) {
    s->ceiling = -20;
    s->hop = MAX(1, MIN(N, (int)lround(s->rate / 60.0)));
    s->dt = (float)s->hop / (float)s->rate;
    s->alphaAttack = 1.0f - expf(-s->dt / 0.025f);
    s->alphaRelease = 1.0f - expf(-s->dt / 0.170f);
    const float edges[6] = {20, 120, 300, 900, 3000, 12000};
    for (int b = 0; b < 5; b++) {
        s->bandLo[b] = MAX(1, (int)floor(edges[b] * N / s->rate));
        s->bandHi[b] = MIN(N / 2 - 1, (int)ceil(edges[b + 1] * N / s->rate));
    }
}

static void initializeWindow(Analysis *s) {
    vDSP_hann_window(s->window, N, vDSP_HANN_NORM);
    configureRate(s);
}

static void resetRing(Analysis *s) {
    s->writeIndex = 0;
    s->totalFilled = 0;
    s->sinceHop = 0;
}

static void beginSubscribedBuffer(Analysis *s) {
    unsigned long generation = atomic_load_explicit(&s->generation, memory_order_relaxed);
    if (generation == atomic_load_explicit(&s->displayedGeneration, memory_order_relaxed)) return;
    resetRing(s);
    s->ceiling = -20;
    memset(s->displayed, 0, sizeof(s->displayed));
    for (int i = 0; i < 5; i++) atomic_store_explicit(&s->levels[i], 0, memory_order_relaxed);
    atomic_store_explicit(&s->displayedGeneration, generation, memory_order_relaxed);
}

static void analyze(Analysis *s) {
    int start = s->writeIndex;
    int firstLen = N - start;
    if (firstLen == N) {
        vDSP_vmul(s->input, 1, s->window, 1, s->work, 1, N);
    } else {
        vDSP_vmul(s->input + start, 1, s->window, 1, s->work, 1, (vDSP_Length)firstLen);
        vDSP_vmul(s->input, 1, s->window + firstLen, 1, s->work + firstLen, 1, (vDSP_Length)start);
    }
    DSPSplitComplex z = {s->real, s->imag};
    vDSP_ctoz((DSPComplex *)s->work, 2, &z, 1, N / 2);
    vDSP_fft_zrip(s->fft, &z, 1, 11, FFT_FORWARD);
    s->imag[0] = 0;
    vDSP_zvmags(&z, 1, s->power, 1, N / 2);

    float db[5], loudest = -140;
    const float invN = 1.0f / (float)N;
    for (int b = 0; b < 5; b++) {
        int lo = s->bandLo[b];
        int hi = s->bandHi[b];
        float sum = 0;
        if (hi >= lo) {
            vDSP_sve(s->power + lo, 1, &sum, (vDSP_Length)(hi - lo + 1));
        }
        db[b] = 20.0f * log10f(fmaxf(sqrtf(sum) * invN, 1e-7f));
        loudest = fmaxf(loudest, db[b]);
    }
    s->ceiling = fmaxf(-35.0f, fmaxf(loudest, s->ceiling - s->dt * 3.0f));
    for (int b = 0; b < 5; b++) {
        float target = db[b] < -65.0f ? 0.0f : powf(fmaxf(0.0f, (db[b] - s->ceiling + 24.0f) / 32.0f), 1.6f);
        target = fminf(1.0f, target);
        float alpha = target > s->displayed[b] ? s->alphaAttack : s->alphaRelease;
        s->displayed[b] += (target - s->displayed[b]) * alpha;
        atomic_store_explicit(&s->levels[b], s->displayed[b], memory_order_relaxed);
    }
}

static void pushMonoSamples(Analysis *s, const float *mono, int count) {
    int offset = 0;
    while (offset < count) {
        int untilTrigger = (s->totalFilled < N) ? (N - s->totalFilled) : (s->hop - s->sinceHop);
        if (untilTrigger <= 0) untilTrigger = 1;
        int spaceToWrap = N - s->writeIndex;
        int chunk = count - offset;
        if (chunk > untilTrigger) chunk = untilTrigger;
        if (chunk > spaceToWrap) chunk = spaceToWrap;
        memcpy(s->input + s->writeIndex, mono + offset, (size_t)chunk * sizeof(float));
        s->writeIndex += chunk;
        if (s->writeIndex == N) s->writeIndex = 0;
        if (s->totalFilled < N) {
            s->totalFilled += chunk;
            if (s->totalFilled == N) {
                analyze(s);
                s->sinceHop = 0;
            }
        } else {
            s->sinceHop += chunk;
            if (s->sinceHop >= s->hop) {
                analyze(s);
                s->sinceHop -= s->hop;
            }
        }
        offset += chunk;
    }
}

static void ingestBufferList(Analysis *s, const AudioBufferList *buffers, int frameCount) {
    if (frameCount <= 0 || !buffers->mNumberBuffers) return;
    if (buffers->mNumberBuffers == 1 && buffers->mBuffers[0].mNumberChannels == 1 && buffers->mBuffers[0].mData) {
        pushMonoSamples(s, (const float *)buffers->mBuffers[0].mData, frameCount);
        return;
    }
    if (buffers->mNumberBuffers == 2 &&
        buffers->mBuffers[0].mNumberChannels == 1 && buffers->mBuffers[1].mNumberChannels == 1 &&
        buffers->mBuffers[0].mData && buffers->mBuffers[1].mData) {
        const float *ch0 = (const float *)buffers->mBuffers[0].mData;
        const float *ch1 = (const float *)buffers->mBuffers[1].mData;
        float half = 0.5f;
        int offset = 0;
        while (offset < frameCount) {
            int chunk = MIN(N, frameCount - offset);
            vDSP_vadd(ch0 + offset, 1, ch1 + offset, 1, s->temp, 1, (vDSP_Length)chunk);
            vDSP_vsmul(s->temp, 1, &half, s->temp, 1, (vDSP_Length)chunk);
            pushMonoSamples(s, s->temp, chunk);
            offset += chunk;
        }
        return;
    }
    int offset = 0;
    while (offset < frameCount) {
        int chunk = MIN(N, frameCount - offset);
        for (int i = 0; i < chunk; i++) {
            float mono = 0;
            UInt32 channels = 0;
            int idx = offset + i;
            for (UInt32 b = 0; b < buffers->mNumberBuffers; b++) {
                const AudioBuffer *buffer = &buffers->mBuffers[b];
                const float *data = (const float *)buffer->mData;
                if (!data) continue;
                UInt32 ch = buffer->mNumberChannels;
                for (UInt32 c = 0; c < ch; c++) {
                    mono += data[idx * (int)ch + (int)c];
                    channels++;
                }
            }
            s->temp[i] = channels ? (mono / (float)channels) : 0.0f;
        }
        pushMonoSamples(s, s->temp, chunk);
        offset += chunk;
    }
}

static void initTap(MTAudioProcessingTapRef tap, void *client, void **storage) { *storage = client; }
static void finalizeTap(MTAudioProcessingTapRef tap) {
    Analysis *s = MTAudioProcessingTapGetStorage(tap);
    vDSP_destroy_fftsetup(s->fft);
    free(s);
}
static void prepareTap(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *f) {
    Analysis *s = MTAudioProcessingTapGetStorage(tap);
    if (!f || !isfinite(f->mSampleRate) || f->mSampleRate <= 0) {
        s->supported = NO;
        resetRing(s);
        memset(s->displayed, 0, sizeof(s->displayed));
        for (int i = 0; i < 5; i++) atomic_store_explicit(&s->levels[i], 0, memory_order_relaxed);
        return;
    }
    s->rate = f->mSampleRate;
    s->supported = f->mFormatID == kAudioFormatLinearPCM && (f->mFormatFlags & kAudioFormatFlagIsFloat) && f->mBitsPerChannel == 32;
    resetRing(s);
    configureRate(s);
    memset(s->displayed, 0, sizeof(s->displayed));
    for (int i = 0; i < 5; i++) atomic_store_explicit(&s->levels[i], 0, memory_order_relaxed);
}
static void processTap(MTAudioProcessingTapRef tap, CMItemCount frames, MTAudioProcessingTapFlags flags, AudioBufferList *buffers, CMItemCount *outFrames, MTAudioProcessingTapFlags *outFlags) {
    if (MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, outFlags, NULL, outFrames) != noErr) { *outFrames = 0; return; }
    Analysis *s = MTAudioProcessingTapGetStorage(tap);
    if (!atomic_load_explicit(&s->consumers, memory_order_relaxed) || !s->supported || !buffers->mNumberBuffers) return;
    beginSubscribedBuffer(s);
    ingestBufferList(s, buffers, (int)*outFrames);
    atomic_fetch_add_explicit(&s->samples, (unsigned long)*outFrames, memory_order_relaxed);
}
@implementation AudioSpectrumAnalyzer {
    MTAudioProcessingTapRef _tap;
    _Atomic(Analysis *) _state;
    Analysis *_retiredState;
}
+ (void *)allocateAnalysisStorage { return calloc(1, sizeof(Analysis)); }
+ (FFTSetup)createAnalysisFFT { return vDSP_create_fftsetup(11, kFFTRadix2); }
+ (FFTSetup)sharedOneShotFFT {
    static FFTSetup shared = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ shared = vDSP_create_fftsetup(11, kFFTRadix2); });
    return shared;
}
+ (Analysis *)allocateAnalysis {
    Analysis *s = [self allocateAnalysisStorage];
    if (!s) return NULL;
    s->fft = [self createAnalysisFFT];
    if (!s->fft) { free(s); return NULL; }
    return s;
}
- (instancetype)init {
    if ((self = [super init])) {
        Analysis *initial = [[self class] allocateAnalysis];
        if (!initial) return nil;
        initial->rate = 44100;
        initializeWindow(initial);
        atomic_init(&_state, initial);
    }
    return self;
}
- (void)addConsumer {
    Analysis *s = atomic_load_explicit(&_state, memory_order_acquire);
    if (s) atomic_fetch_add_explicit(&s->consumers, 1, memory_order_relaxed);
}
- (void)removeConsumer {
    Analysis *s = atomic_load_explicit(&_state, memory_order_acquire);
    if (!s) return;
    unsigned int consumers = atomic_load(&s->consumers);
    while (consumers > 0) {
        if (atomic_compare_exchange_weak(&s->consumers, &consumers, consumers - 1)) {
            if (consumers == 1) atomic_fetch_add(&s->generation, 1);
            return;
        }
    }
}
- (void)consumeBuffer:(AVAudioPCMBuffer *)buffer {
    [self consumePCMBufferList:buffer.audioBufferList frameCount:buffer.frameLength format:buffer.format];
}
- (void)consumePCMBufferList:(const AudioBufferList *)buffers frameCount:(AVAudioFrameCount)frameCount
                     format:(AVAudioFormat *)format {
    Analysis *s = atomic_load_explicit(&_state, memory_order_acquire);
    if (!s || !atomic_load_explicit(&s->consumers, memory_order_relaxed) || _tap || format.commonFormat != AVAudioPCMFormatFloat32) return;
    beginSubscribedBuffer(s);
    double rate = format.sampleRate;
    if (!isfinite(rate) || rate <= 0) return;
    if (s->rate != rate) {
        s->rate = rate;
        resetRing(s);
        configureRate(s);
    }
    ingestBufferList(s, buffers, (int)frameCount);
    atomic_fetch_add_explicit(&s->samples, frameCount, memory_order_relaxed);
}
- (BOOL)attachToItem:(AVPlayerItem *)item track:(AVAssetTrack *)track {
    if (_tap || item.audioMix != nil) return NO;
    Analysis *s = [[self class] allocateAnalysis];
    if (!s) return NO;
    Analysis *previous = atomic_load_explicit(&_state, memory_order_acquire);
    atomic_init(&s->consumers, previous ? atomic_load(&previous->consumers) : 0);
    s->rate = 44100;
    initializeWindow(s);
    MTAudioProcessingTapCallbacks callbacks = {kMTAudioProcessingTapCallbacksVersion_0, s, initTap, finalizeTap, prepareTap, NULL, processTap};
    if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &_tap) != noErr) {
        vDSP_destroy_fftsetup(s->fft);
        free(s);
        return NO;
    }
    _retiredState = previous;
    atomic_store_explicit(&_state, s, memory_order_release);
    AVMutableAudioMixInputParameters *parameters = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
    parameters.audioTapProcessor = _tap;
    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = @[parameters];
    item.audioMix = mix;
    return YES;
}
- (float)levelAtIndex:(NSInteger)i {
    Analysis *s = atomic_load_explicit(&_state, memory_order_acquire);
    if (!s || i < 0 || i >= 5 || atomic_load_explicit(&s->generation, memory_order_relaxed) != atomic_load_explicit(&s->displayedGeneration, memory_order_relaxed)) return 0;
    return atomic_load_explicit(&s->levels[i], memory_order_relaxed);
}
- (unsigned long)sampleCount {
    Analysis *s = atomic_load_explicit(&_state, memory_order_acquire);
    return s ? atomic_load_explicit(&s->samples, memory_order_relaxed) : 0;
}
+ (NSArray<NSNumber *> *)levelsForPCM:(NSData *)pcm sampleRate:(double)rate {
    if (!isfinite(rate) || rate <= 0 || pcm.length < N * sizeof(float)) return @[@0, @0, @0, @0, @0];
    FFTSetup sharedFFT = [self sharedOneShotFFT];
    if (!sharedFFT) return @[@0, @0, @0, @0, @0];
    Analysis *s = [self allocateAnalysisStorage];
    if (!s) return @[@0, @0, @0, @0, @0];
    s->fft = sharedFFT;
    s->rate = rate;
    initializeWindow(s);
    s->alphaAttack = 1.0f;
    s->alphaRelease = 1.0f;
    memcpy(s->input, pcm.bytes, N * sizeof(float));
    s->writeIndex = 0;
    analyze(s);
    NSArray *result = @[
        @(atomic_load_explicit(&s->levels[0], memory_order_relaxed)),
        @(atomic_load_explicit(&s->levels[1], memory_order_relaxed)),
        @(atomic_load_explicit(&s->levels[2], memory_order_relaxed)),
        @(atomic_load_explicit(&s->levels[3], memory_order_relaxed)),
        @(atomic_load_explicit(&s->levels[4], memory_order_relaxed))
    ];
    free(s);
    return result;
}
- (void)dealloc {
    if (_retiredState) {
        vDSP_destroy_fftsetup(_retiredState->fft);
        free(_retiredState);
        _retiredState = NULL;
    }
    Analysis *current = atomic_load_explicit(&_state, memory_order_acquire);
    if (_tap) {
        CFRelease(_tap);
    } else if (current) {
        vDSP_destroy_fftsetup(current->fft);
        free(current);
    }
}
@end
