#import "AudioSpectrumAnalyzer.h"
#import <MediaToolbox/MediaToolbox.h>
#import <Accelerate/Accelerate.h>
#import <stdatomic.h>
#define N 2048
#define HALF_N (N / 2)
#define INTERNAL_BANDS 6
#define OUTPUT_BANDS 5

// Default tuning profile adapted from kmgcc/apple-like-waves (MIT License, spec/default-tuning.json v1.0.0).
static const double kBaseEdges[INTERNAL_BANDS + 1] = {20.0, 81.0, 170.0, 527.0, 1500.0, 4500.0, 10000.0};
static const double kWindowCalibration[INTERNAL_BANDS] = {1.828, 1.765, 1.324, 1.351, 1.369, 1.424};
static const double kGains[INTERNAL_BANDS] = {0.706, 0.706, 0.433, 0.433, 0.339, 0.300};
static const double kExponents[INTERNAL_BANDS] = {1.15, 0.85, 0.75, 0.85, 0.70, 0.75};
static const double kPunch[INTERNAL_BANDS] = {3.45, 2.07, 3.45, 11.5, 1.38, 1.38};
static const double kReferenceKernel[3] = {0.5, 0.3, 0.2};
static const double kPunchBase = 1.05;
static const double kGateLow = 0.35;
static const double kSlowTau = 0.8;
static const double kDeadbandLow = 0.01;
static const double kDeadbandHigh = 0.06;
static const double kSpringDuration = 0.325;
static const double kSpringDamping = 0.83;
static const double kSpringMaxStep = 1.0 / 120.0;

typedef struct {
    FFTSetup fft;
    float window[N], input[N], work[N], real[HALF_N], imag[HALF_N], mags[HALF_N], temp[N];
    double history[3][INTERNAL_BANDS];
    double slow[INTERNAL_BANDS];
    double springPos[INTERNAL_BANDS];
    double springVel[INTERNAL_BANDS];
    double lastRenderTime;
    double dt;
    int hop;
    int writeIndex;
    int totalFilled;
    int sinceHop;
    double rate;
    BOOL supported;
    _Atomic(unsigned int) consumers;
    _Atomic(unsigned long) generation, displayedGeneration;
    _Atomic(unsigned long) springResetToken;
    unsigned long appliedSpringResetToken;
    _Atomic(float) targets[INTERNAL_BANDS];
    _Atomic(float) levels[OUTPUT_BANDS];
    _Atomic(unsigned long) samples;
} Analysis;

static void configureRate(Analysis *s) {
    s->hop = MAX(1, MIN(N, (int)lround(s->rate / 60.0)));
    s->dt = (double)s->hop / s->rate;
}

static void initializeWindow(Analysis *s) {
    // Periodic Hann window matching RealFFT.swift: w[n] = 0.5 - 0.5 * cos(2*pi*n/N).
    for (int i = 0; i < N; i++) {
        s->window[i] = (float)(0.5 - 0.5 * cos(2.0 * M_PI * (double)i / (double)N));
    }
    configureRate(s);
}

static void resetRing(Analysis *s) {
    s->writeIndex = 0;
    s->totalFilled = 0;
    s->sinceHop = 0;
}

static void resetChainState(Analysis *s) {
    memset(s->history, 0, sizeof(s->history));
    memset(s->slow, 0, sizeof(s->slow));
    for (int i = 0; i < INTERNAL_BANDS; i++) {
        atomic_store_explicit(&s->targets[i], 0.0f, memory_order_relaxed);
    }
    for (int i = 0; i < OUTPUT_BANDS; i++) {
        atomic_store_explicit(&s->levels[i], 0.0f, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&s->springResetToken, 1, memory_order_release);
}

static void publishMappedLevels(Analysis *s, const double values[INTERNAL_BANDS]) {
    // Map the 6 calibrated bands into the 5 displayed bars while preserving
    // mid/vocal/high band edges verbatim (merge 20-81 Hz and 81-170 Hz bass).
    float out[OUTPUT_BANDS] = {
        (float)fmax(values[0], values[1]),
        (float)values[2],
        (float)values[3],
        (float)values[4],
        (float)values[5],
    };
    for (int b = 0; b < OUTPUT_BANDS; b++) {
        atomic_store_explicit(&s->levels[b], out[b], memory_order_relaxed);
    }
}

static void beginSubscribedBuffer(Analysis *s) {
    unsigned long generation = atomic_load_explicit(&s->generation, memory_order_relaxed);
    if (generation == atomic_load_explicit(&s->displayedGeneration, memory_order_relaxed)) return;
    resetRing(s);
    resetChainState(s);
    atomic_store_explicit(&s->displayedGeneration, generation, memory_order_relaxed);
}

static inline double clamp01(double x) {
    if (!isfinite(x)) return 0.0;
    return fmin(1.0, fmax(0.0, x));
}

static void stepSpring(double *position, double *velocity, double target, double omega, double zeta, double dt) {
    double remaining = dt;
    double pos = *position;
    double vel = *velocity;
    const double edge = 0.0001;
    while (remaining > 0.0) {
        double stepDt = remaining < kSpringMaxStep ? remaining : kSpringMaxStep;
        double d0 = pos - target;
        double v0 = vel;
        double d, v;
        if (zeta < 1.0 - edge) {
            double omegaD = omega * sqrt(fmax(0.0, 1.0 - zeta * zeta));
            double e = exp(-zeta * omega * stepDt);
            double cosw = cos(omegaD * stepDt);
            double sinw = sin(omegaD * stepDt);
            double a = d0;
            double b = (v0 + zeta * omega * d0) / fmax(1e-12, omegaD);
            d = e * (a * cosw + b * sinw);
            v = e * (-zeta * omega * (a * cosw + b * sinw) + omegaD * (-a * sinw + b * cosw));
        } else if (zeta <= 1.0 + edge) {
            double e = exp(-omega * stepDt);
            double a = d0;
            double b = v0 + omega * d0;
            d = (a + b * stepDt) * e;
            v = (b - omega * (a + b * stepDt)) * e;
        } else {
            double root = sqrt(fmax(0.0, zeta * zeta - 1.0));
            double r1 = -omega * (zeta - root);
            double r2 = -omega * (zeta + root);
            double denom = r2 - r1;
            double c2 = fabs(denom) > 1e-12 ? (v0 - r1 * d0) / denom : 0.0;
            double c1 = d0 - c2;
            double e1 = exp(r1 * stepDt);
            double e2 = exp(r2 * stepDt);
            d = c1 * e1 + c2 * e2;
            v = c1 * r1 * e1 + c2 * r2 * e2;
        }
        pos = target + d;
        vel = v;
        remaining -= stepDt;
    }
    *position = pos;
    *velocity = vel;
}

static void advanceDisplaySpring(Analysis *s) {
    unsigned long token = atomic_load_explicit(&s->springResetToken, memory_order_acquire);
    if (token != s->appliedSpringResetToken) {
        memset(s->springPos, 0, sizeof(s->springPos));
        memset(s->springVel, 0, sizeof(s->springVel));
        s->lastRenderTime = 0.0;
        s->appliedSpringResetToken = token;
    }

    double now = NSProcessInfo.processInfo.systemUptime;
    double stepDt;
    if (s->lastRenderTime <= 0.0) {
        stepDt = fmax(0.001, fmin(0.1, s->dt > 0.0 ? s->dt : (1.0 / 60.0)));
    } else {
        double elapsed = now - s->lastRenderTime;
        // Multiple bar reads (0..<5) and multiple visible indicators share one frame step.
        if (elapsed < 0.004) return;
        stepDt = fmax(0.001, fmin(0.1, elapsed));
    }
    s->lastRenderTime = now;

    const double omega = 8.95 / kSpringDuration;
    double displayed[INTERNAL_BANDS];
    for (int i = 0; i < INTERNAL_BANDS; i++) {
        double target = (double)atomic_load_explicit(&s->targets[i], memory_order_relaxed);
        stepSpring(&s->springPos[i], &s->springVel[i], target, omega, kSpringDamping, stepDt);
        displayed[i] = clamp01(s->springPos[i]);
    }
    publishMappedLevels(s, displayed);
}

static void analyze(Analysis *s, BOOL publishTargetsOnly) {
    int start = s->writeIndex;
    int firstLen = N - start;
    if (firstLen == N) {
        vDSP_vmul(s->input, 1, s->window, 1, s->work, 1, N);
    } else {
        vDSP_vmul(s->input + start, 1, s->window, 1, s->work, 1, (vDSP_Length)firstLen);
        vDSP_vmul(s->input, 1, s->window + firstLen, 1, s->work + firstLen, 1, (vDSP_Length)start);
    }
    DSPSplitComplex z = {s->real, s->imag};
    vDSP_ctoz((DSPComplex *)s->work, 2, &z, 1, HALF_N);
    vDSP_fft_zrip(s->fft, &z, 1, 11, FFT_FORWARD);
    // Clear packed Nyquist component so it cannot contaminate DC bin 0.
    s->imag[0] = 0.0f;
    vDSP_zvabs(&z, 1, s->mags, 1, HALF_N);

    const double magScale = 1.0 / (double)HALF_N;
    const double kFactor = 2.0 * sqrt(8.0 / 3.0);
    const double binWidth = s->rate / (double)N;

    double row[INTERNAL_BANDS] = {0};
    int band = 0;
    for (int k = 0; k < HALF_N; k++) {
        double f = (double)k * binWidth;
        double m = (double)s->mags[k] * magScale;
        double lo = kBaseEdges[band];
        double hi = kBaseEdges[band + 1];
        if (f < lo || f > hi) {
            if (band + 1 < INTERNAL_BANDS && f >= hi) {
                while (band + 1 < INTERNAL_BANDS && f >= kBaseEdges[band + 1]) {
                    band++;
                }
            }
            row[band] += m / (hi - lo);
        } else {
            row[band] += m;
        }
    }

    double stepDt = fmax(0.001, fmin(0.2, s->dt));
    double slowAlpha = 1.0 - exp(-stepDt / kSlowTau);
    double value[INTERNAL_BANDS];
    double target[INTERNAL_BANDS];

    for (int i = 0; i < INTERNAL_BANDS; i++) {
        double coarse = row[i] * kFactor / kWindowCalibration[i];
        double raw = coarse * kGains[i];
        value[i] = clamp01(pow(fmax(0.0, raw), kExponents[i]));
        s->slow[i] += (value[i] - s->slow[i]) * slowAlpha;

        double smoothed =
            kReferenceKernel[0] * s->history[0][i] +
            kReferenceKernel[1] * s->history[1][i] +
            kReferenceKernel[2] * s->history[2][i];
        double rise = fmax(0.0, value[i] - smoothed);
        double gate = clamp01(1.0 - s->slow[i] / kGateLow);
        double amount = kPunch[i] * gate + kPunchBase;
        double shape = clamp01((rise - kDeadbandLow) / (kDeadbandHigh - kDeadbandLow));
        target[i] = clamp01(value[i] + amount * rise * shape);
    }

    for (int i = 0; i < INTERNAL_BANDS; i++) {
        s->history[2][i] = s->history[1][i];
        s->history[1][i] = s->history[0][i];
        s->history[0][i] = value[i];
    }

    if (publishTargetsOnly) {
        // Real-time audio callback only publishes targets; spring physics advance
        // on the display refresh clock so large audio tap bursts never swallow frames.
        for (int i = 0; i < INTERNAL_BANDS; i++) {
            atomic_store_explicit(&s->targets[i], (float)target[i], memory_order_relaxed);
        }
    } else {
        publishMappedLevels(s, target);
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
                analyze(s, YES);
                s->sinceHop = 0;
            }
        } else {
            s->sinceHop += chunk;
            if (s->sinceHop >= s->hop) {
                analyze(s, YES);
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
        resetChainState(s);
        return;
    }
    s->rate = f->mSampleRate;
    s->supported = f->mFormatID == kAudioFormatLinearPCM && (f->mFormatFlags & kAudioFormatFlagIsFloat) && f->mBitsPerChannel == 32;
    resetRing(s);
    configureRate(s);
    resetChainState(s);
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
        resetChainState(s);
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
    if (!s || i < 0 || i >= OUTPUT_BANDS || atomic_load_explicit(&s->generation, memory_order_relaxed) != atomic_load_explicit(&s->displayedGeneration, memory_order_relaxed)) return 0;
    @synchronized (self) {
        advanceDisplaySpring(s);
    }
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
    memcpy(s->input, pcm.bytes, N * sizeof(float));
    s->writeIndex = 0;
    analyze(s, NO);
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
