// LiveMonitor.mm — see LiveMonitor.h.

#import "LiveMonitor.h"

#import <AppKit/AppKit.h>
#import <AudioToolbox/AUCocoaUIView.h>
#import <Accelerate/Accelerate.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mach/mach_time.h>
#include <vector>

#include "NAMEngine.hpp"

static NSString *const LiveMonitorErrorDomain = @"BringToNano.LiveMonitor";

namespace
{
constexpr UInt32 kMaxFrames = 4096;
constexpr int kMaxInputs = 32;
constexpr double kRate = 48000.0;
/// DI block RMS above which the guitar counts as "playing" for loudness matching (≈ −50 dBFS).
constexpr float kPlayingRMS = 0.00316f;

inline float dbToLin(float db) { return std::pow(10.0f, db / 20.0f); }

struct PluginSlot
{
    AURenderBlock block = nil;
    int outChannels = 2;
};

/// Real-time capture post-processing (see setCaptureChainFIR).
struct CaptureChain
{
    std::vector<float> taps;     // reversed impulse response (correlation with it = convolution)
    std::vector<float> work;     // [taps-1 history | block]
    float scale = 1;
    int mode = 3;
    float dcX = 0, dcY = 0, dcR = 0.9993f;
};

/// IR applied on the Mac to the Nano path (when the Nano's own cab cannot play it).
struct NanoIR
{
    std::vector<float> taps;           // reversed impulse response
    std::vector<float> workL, workR;   // [taps-1 history | block]
    std::vector<float> outL, outR;
};

struct State
{
    AudioUnit unit = nullptr;
    int numInputs = 0;
    int numOutputs = 0;
    int macOutOffset = 0;
    int macOutChannels = 0;

    std::vector<std::vector<float>> in;
    AudioBufferList *inABL = nullptr;
    AudioBufferList *plugABL = nullptr;
    std::vector<float> dry, namL, namR;
    AURenderPullInputBlock pull = nil;
    double sampleTime = 0;

    std::atomic<PluginSlot *> plugin{nullptr};
    std::atomic<CaptureChain *> chain{nullptr};
    std::atomic<NanoIR *> nanoIR{nullptr};
    std::atomic<NanoIR *> namIR{nullptr};
    std::atomic<bringtonano::Engine *> engine{nullptr};
    std::atomic<uint64_t> cycles{0};

    std::atomic<int> processor{0};
    std::atomic<int> source{0};
    std::atomic<int> dryCh{0};
    std::atomic<int> nanoL{2};
    std::atomic<int> nanoR{3};
    std::atomic<float> trim{1}, namGain{1}, nanoGain{1}, diGain{1}, master{1};

    // RT-owned smoothed gains
    float gNam = 1, gNano = 0, gDI = 0;
    float sTrim = 1, sNamGain = 1, sNanoGain = 1, sDIGain = 1, sMaster = 1;
    float smooth = 0;

    // meters
    std::atomic<float> inPeak[8];
    std::atomic<float> namPeak{0}, nanoPeak{0}, outPeak{0}, cpu{0};
    std::atomic<double> namEnergy{0}, nanoEnergy{0}, playingFrames{0};
    std::atomic<bool> resetEnergy{false};
    std::atomic<uint32_t> xruns{0};
    std::atomic<int32_t> lastError{0};
    double ticksToSeconds = 0;

    // test reamp (allocated off the RT thread before `reampState` goes to 1)
    std::vector<float> reampPlay;
    std::vector<std::vector<float>> reampRec;
    int reampOut = 2;
    size_t reampPos = 0;
    std::atomic<int> reampState{0}; // 0 idle, 1 running, 2 finished

    State()
    {
        for (auto &p : inPeak) p.store(0);
    }
};

inline void peak(std::atomic<float> &slot, float v)
{
    float cur = slot.load(std::memory_order_relaxed);
    while (v > cur && !slot.compare_exchange_weak(cur, v, std::memory_order_relaxed)) {
    }
}

AudioBufferList *makeABL(int n)
{
    const size_t size = offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * (size_t)std::max(1, n);
    auto *abl = (AudioBufferList *)calloc(1, size);
    abl->mNumberBuffers = (UInt32)n;
    for (int i = 0; i < n; ++i) abl->mBuffers[i].mNumberChannels = 1;
    return abl;
}

void zero(AudioBufferList *io, UInt32 frames)
{
    for (UInt32 i = 0; i < io->mNumberBuffers; ++i)
        if (io->mBuffers[i].mData) memset(io->mBuffers[i].mData, 0, sizeof(float) * frames);
}

OSStatus renderCallback(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32, UInt32 frames,
                        AudioBufferList *io)
{
    State &s = *static_cast<State *>(ref);
    const uint64_t t0 = mach_absolute_time();
    zero(io, frames);
    if (frames > kMaxFrames) {
        s.xruns.fetch_add(1, std::memory_order_relaxed);
        return noErr;
    }

    // ---- inputs -------------------------------------------------------------------------
    s.inABL->mNumberBuffers = (UInt32)s.numInputs;
    for (int c = 0; c < s.numInputs; ++c) {
        s.inABL->mBuffers[c].mData = s.in[(size_t)c].data();
        s.inABL->mBuffers[c].mDataByteSize = frames * sizeof(float);
    }
    if (OSStatus st = AudioUnitRender(s.unit, flags, ts, 1, frames, s.inABL); st != noErr) {
        s.xruns.fetch_add(1, std::memory_order_relaxed);
        s.lastError.store(st, std::memory_order_relaxed);
        for (int c = 0; c < s.numInputs; ++c) memset(s.in[(size_t)c].data(), 0, sizeof(float) * frames);
    }
    for (int c = 0; c < std::min(8, s.numInputs); ++c) {
        float p = 0;
        const float *x = s.in[(size_t)c].data();
        for (UInt32 i = 0; i < frames; ++i) p = std::max(p, std::fabs(x[i]));
        peak(s.inPeak[c], p);
    }

    auto channel = [&](int ch) -> const float * {
        return (ch >= 0 && ch < s.numInputs) ? s.in[(size_t)ch].data() : nullptr;
    };
    static const float kSilence[kMaxFrames] = {};
    const float *dryRaw = channel(s.dryCh.load(std::memory_order_relaxed));
    if (!dryRaw) dryRaw = kSilence;
    const float *nl = channel(s.nanoL.load(std::memory_order_relaxed));
    const float *nr = channel(s.nanoR.load(std::memory_order_relaxed));
    if (!nl) nl = kSilence;
    if (!nr) nr = nl;

    // ---- DI → NAM ------------------------------------------------------------------------
    const float trimT = s.trim.load(std::memory_order_relaxed);
    double dryEnergy = 0;
    for (UInt32 i = 0; i < frames; ++i) {
        s.sTrim += (trimT - s.sTrim) * s.smooth;
        s.dry[i] = dryRaw[i] * s.sTrim;
        dryEnergy += (double)dryRaw[i] * dryRaw[i];
    }
    const bool playing = std::sqrt(dryEnergy / frames) > kPlayingRMS;

    bool namOK = false;
    if (s.processor.load(std::memory_order_relaxed) == LiveMonitorProcessorPlugin) {
        PluginSlot *slot = s.plugin.load(std::memory_order_acquire);
        if (slot && slot->block) {
            const int outCh = slot->outChannels;
            s.plugABL->mNumberBuffers = (UInt32)outCh;
            float *dst[2] = {s.namL.data(), s.namR.data()};
            for (int c = 0; c < outCh; ++c) {
                s.plugABL->mBuffers[c].mNumberChannels = 1;
                s.plugABL->mBuffers[c].mData = dst[c];
                s.plugABL->mBuffers[c].mDataByteSize = frames * sizeof(float);
            }
            AudioTimeStamp pts = {};
            pts.mSampleTime = s.sampleTime;
            pts.mHostTime = ts ? ts->mHostTime : 0;
            pts.mFlags = kAudioTimeStampSampleTimeValid | (ts ? kAudioTimeStampHostTimeValid : 0);
            AudioUnitRenderActionFlags pf = 0;
            const AUAudioUnitStatus pst = slot->block(&pf, &pts, frames, 0, s.plugABL, s.pull);
            if (pst == noErr) {
                // The plugin may have pointed the buffers at its own memory.
                for (int c = 0; c < outCh; ++c) {
                    auto *p = (const float *)s.plugABL->mBuffers[c].mData;
                    if (p && p != dst[c]) memcpy(dst[c], p, sizeof(float) * frames);
                }
                if (outCh == 1) memcpy(s.namR.data(), s.namL.data(), sizeof(float) * frames);
                namOK = true;
            } else {
                s.xruns.fetch_add(1, std::memory_order_relaxed);
                s.lastError.store(pst, std::memory_order_relaxed);
            }
        }
    } else if (bringtonano::Engine *e = s.engine.load(std::memory_order_acquire)) {
        e->processMono(s.dry.data(), s.namL.data(), (int)frames);
        memcpy(s.namR.data(), s.namL.data(), sizeof(float) * frames);
        namOK = true;
    }
    if (!namOK) {
        memset(s.namL.data(), 0, sizeof(float) * frames);
        memset(s.namR.data(), 0, sizeof(float) * frames);
    }
    s.sampleTime += frames;

    // ---- test reamp: Nano USB out + recording of In 1…4 ---------------------------------------
    if (s.reampState.load(std::memory_order_acquire) == 1) {
        const size_t total = s.reampRec[0].size();
        const size_t n = std::min<size_t>(frames, total - s.reampPos);
        if (s.reampOut >= 0 && s.reampOut < s.macOutOffset && io->mBuffers[s.reampOut].mData) {
            float *o = (float *)io->mBuffers[s.reampOut].mData;
            for (size_t i = 0; i < n; ++i) {
                const size_t k = s.reampPos + i;
                o[i] = k < s.reampPlay.size() ? s.reampPlay[k] : 0.0f;
            }
        }
        for (int c = 0; c < 4; ++c) {
            const float *x = c < s.numInputs ? s.in[(size_t)c].data() : kSilence;
            memcpy(s.reampRec[(size_t)c].data() + s.reampPos, x, sizeof(float) * n);
        }
        s.reampPos += n;
        if (s.reampPos >= total) s.reampState.store(2, std::memory_order_release);
    }

    // ---- capture loop -----------------------------------------------------------------------
    if (CaptureChain *cc = s.chain.load(std::memory_order_acquire)) {
        const size_t P = cc->taps.size();
        float *w = cc->work.data();
        float *blk = w + (P - 1);
        for (UInt32 i = 0; i < frames; ++i) { // DC blocker
            const float x = s.namL[i];
            cc->dcY = x - cc->dcX + cc->dcR * cc->dcY;
            cc->dcX = x;
            blk[i] = cc->dcY;
        }
        float *y = s.namR.data();
        vDSP_conv(w, 1, cc->taps.data(), 1, y, 1, frames, P);
        memmove(w, w + frames, sizeof(float) * (P - 1));
        float pOut = 0;
        float *outL = s.macOutChannels > 0 ? (float *)io->mBuffers[s.macOutOffset].mData : nullptr;
        float *outR = s.macOutChannels > 1 ? (float *)io->mBuffers[s.macOutOffset + 1].mData : nullptr;
        for (UInt32 i = 0; i < frames; ++i) {
            float v = y[i] * cc->scale;
            v = std::isfinite(v) ? std::clamp(v, -1.0f, 1.0f) : 0.0f;
            pOut = std::max(pOut, std::fabs(v));
            const float l = cc->mode == 1 ? 0.0f : v;
            const float r = cc->mode == 0 ? 0.0f : (cc->mode == 3 ? -v : v);
            if (outL) outL[i] = l;
            if (outR) outR[i] = r;
        }
        peak(s.namPeak, pOut);
        peak(s.outPeak, pOut);
        const double elapsed = (double)(mach_absolute_time() - t0) * s.ticksToSeconds;
        peak(s.cpu, (float)(elapsed / (frames / kRate)));
        s.cycles.fetch_add(1, std::memory_order_release);
        return noErr;
    }

    // ---- IR on the NAM path (tone browser: built-in engine, cab on the Mac) -----------------
    if (NanoIR *ir = s.namIR.load(std::memory_order_acquire)) {
        const size_t P = ir->taps.size();
        memcpy(ir->workL.data() + (P - 1), s.namL.data(), sizeof(float) * frames);
        vDSP_conv(ir->workL.data(), 1, ir->taps.data(), 1, s.namL.data(), 1, frames, P);
        memmove(ir->workL.data(), ir->workL.data() + frames, sizeof(float) * (P - 1));
        memcpy(s.namR.data(), s.namL.data(), sizeof(float) * frames);
    }

    // ---- IR on the Nano path ---------------------------------------------------------------
    if (NanoIR *ir = s.nanoIR.load(std::memory_order_acquire)) {
        const size_t P = ir->taps.size();
        auto convolve = [&](std::vector<float> &w, const float *x, float *y) {
            memcpy(w.data() + (P - 1), x, sizeof(float) * frames);
            vDSP_conv(w.data(), 1, ir->taps.data(), 1, y, 1, frames, P);
            memmove(w.data(), w.data() + frames, sizeof(float) * (P - 1));
        };
        const bool mono = nr == nl;
        convolve(ir->workL, nl, ir->outL.data());
        nl = ir->outL.data();
        if (mono) {
            nr = nl;
        } else {
            convolve(ir->workR, nr, ir->outR.data());
            nr = ir->outR.data();
        }
    }

    // ---- mix --------------------------------------------------------------------------------
    const int src = s.source.load(std::memory_order_relaxed);
    const float tNam = src == LiveMonitorSourceNAM, tNano = src == LiveMonitorSourceNano, tDI = src == LiveMonitorSourceDI;
    const float namGT = s.namGain.load(std::memory_order_relaxed), nanoGT = s.nanoGain.load(std::memory_order_relaxed),
                diGT = s.diGain.load(std::memory_order_relaxed), masterT = s.master.load(std::memory_order_relaxed);
    float *outL = s.macOutChannels > 0 ? (float *)io->mBuffers[s.macOutOffset].mData : nullptr;
    float *outR = s.macOutChannels > 1 ? (float *)io->mBuffers[s.macOutOffset + 1].mData : nullptr;
    float pNam = 0, pNano = 0, pOut = 0;
    double eNam = 0, eNano = 0;
    for (UInt32 i = 0; i < frames; ++i) {
        const float c = s.smooth;
        s.gNam += (tNam - s.gNam) * c;
        s.gNano += (tNano - s.gNano) * c;
        s.gDI += (tDI - s.gDI) * c;
        s.sNamGain += (namGT - s.sNamGain) * c;
        s.sNanoGain += (nanoGT - s.sNanoGain) * c;
        s.sDIGain += (diGT - s.sDIGain) * c;
        s.sMaster += (masterT - s.sMaster) * c;

        const float aL = s.namL[i] * s.sNamGain, aR = s.namR[i] * s.sNamGain;
        const float bL = nl[i] * s.sNanoGain, bR = nr[i] * s.sNanoGain;
        const float d = dryRaw[i] * s.sDIGain;
        pNam = std::max(pNam, std::fabs(aL));
        pNano = std::max(pNano, std::fabs(bL));
        eNam += (double)aL * aL;
        eNano += (double)bL * bL;
        float l = s.sMaster * (s.gNam * aL + s.gNano * bL + s.gDI * d);
        float r = s.sMaster * (s.gNam * aR + s.gNano * bR + s.gDI * d);
        l = std::isfinite(l) ? std::clamp(l, -1.0f, 1.0f) : 0.0f;
        r = std::isfinite(r) ? std::clamp(r, -1.0f, 1.0f) : 0.0f;
        pOut = std::max(pOut, std::max(std::fabs(l), std::fabs(r)));
        if (outL) outL[i] = outR ? l : 0.5f * (l + r);
        if (outR) outR[i] = r;
    }
    peak(s.namPeak, pNam);
    peak(s.nanoPeak, pNano);
    peak(s.outPeak, pOut);

    if (s.resetEnergy.exchange(false, std::memory_order_acq_rel)) {
        s.namEnergy.store(0, std::memory_order_relaxed);
        s.nanoEnergy.store(0, std::memory_order_relaxed);
        s.playingFrames.store(0, std::memory_order_relaxed);
    }
    if (playing) {
        s.namEnergy.store(s.namEnergy.load(std::memory_order_relaxed) + eNam, std::memory_order_relaxed);
        s.nanoEnergy.store(s.nanoEnergy.load(std::memory_order_relaxed) + eNano, std::memory_order_relaxed);
        s.playingFrames.store(s.playingFrames.load(std::memory_order_relaxed) + frames, std::memory_order_relaxed);
    }

    const double elapsed = (double)(mach_absolute_time() - t0) * s.ticksToSeconds;
    peak(s.cpu, (float)(elapsed / (frames / kRate)));
    s.cycles.fetch_add(1, std::memory_order_release);
    return noErr;
}

// ---- CoreAudio helpers ---------------------------------------------------------------------

AudioObjectPropertyAddress addr(AudioObjectPropertySelector sel,
                                AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    return {sel, scope, kAudioObjectPropertyElementMain};
}

int channelCount(AudioObjectID dev, AudioObjectPropertyScope scope)
{
    auto a = addr(kAudioDevicePropertyStreamConfiguration, scope);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &size) != noErr || size == 0) return 0;
    std::vector<uint8_t> raw(size);
    auto *abl = (AudioBufferList *)raw.data();
    if (AudioObjectGetPropertyData(dev, &a, 0, nullptr, &size, abl) != noErr) return 0;
    int n = 0;
    for (UInt32 i = 0; i < abl->mNumberBuffers; ++i) n += (int)abl->mBuffers[i].mNumberChannels;
    return n;
}

AudioObjectID deviceForUID(NSString *uid)
{
    auto a = addr(kAudioHardwarePropertyTranslateUIDToDevice);
    CFStringRef cf = (__bridge CFStringRef)uid;
    AudioObjectID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof(cf), &cf, &size, &dev);
    return dev;
}

} // namespace

@implementation LiveMonitor {
    State *_s;
    AudioObjectID _aggregate;
    float _inputTrimDB, _namGainDB, _nanoGainDB, _diGainDB, _masterGainDB;
}

- (instancetype)init
{
    if ((self = [super init])) {
        _s = new State();
        _s->in.assign(kMaxInputs, std::vector<float>(kMaxFrames, 0.0f));
        _s->inABL = makeABL(kMaxInputs);
        _s->plugABL = makeABL(2);
        _s->dry.assign(kMaxFrames, 0);
        _s->namL.assign(kMaxFrames, 0);
        _s->namR.assign(kMaxFrames, 0);
        _s->smooth = 1.0f - std::exp(-1.0f / (0.015f * (float)kRate)); // ~15 ms crossfade
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        _s->ticksToSeconds = (double)tb.numer / tb.denom * 1e-9;
        State *raw = _s;
        _s->pull = ^AUAudioUnitStatus(AudioUnitRenderActionFlags *, const AudioTimeStamp *, AUAudioFrameCount n,
                                      NSInteger, AudioBufferList *data) {
            for (UInt32 b = 0; b < data->mNumberBuffers; ++b) {
                if (data->mBuffers[b].mData == nullptr) data->mBuffers[b].mData = raw->dry.data();
                else memcpy(data->mBuffers[b].mData, raw->dry.data(), sizeof(float) * n);
                data->mBuffers[b].mDataByteSize = (UInt32)(sizeof(float) * n);
            }
            return noErr;
        };
        _aggregate = kAudioObjectUnknown;
        _masterGainDB = _namGainDB = _nanoGainDB = _diGainDB = _inputTrimDB = 0;
    }
    return self;
}

- (void)dealloc
{
    [self stop];
    delete _s->plugin.exchange(nullptr);
    delete _s->chain.exchange(nullptr);
    delete _s->nanoIR.exchange(nullptr);
    delete _s->namIR.exchange(nullptr);
    free(_s->inABL);
    free(_s->plugABL);
    delete _s;
}

- (BOOL)running { return _s->unit != nullptr; }

- (BOOL)fail:(NSString *)what status:(OSStatus)st error:(NSError **)error
{
    if (error)
        *error = [NSError errorWithDomain:LiveMonitorErrorDomain
                                     code:st
                                 userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"%@ (%d)", what, (int)st]}];
    [self stop];
    return NO;
}

- (BOOL)startWithNanoUID:(NSString *)nanoUID
               outputUID:(NSString *)outputUID
            bufferFrames:(UInt32)bufferFrames
                   error:(NSError **)error
{
    [self stop];
    const AudioObjectID nano = deviceForUID(nanoUID);
    const AudioObjectID output = deviceForUID(outputUID);
    if (nano == kAudioObjectUnknown) return [self fail:@"Nano Cortex not found" status:-1 error:error];
    if (output == kAudioObjectUnknown) return [self fail:@"Output device not found" status:-1 error:error];

    // Private aggregate: Nano first (clock, inputs 1…8, outputs 1…8), then the Mac output (drift-compensated).
    NSString *aggUID = [NSString stringWithFormat:@"it.zeroSal.BringToNano.listen.%@", [NSUUID UUID].UUIDString];
    NSDictionary *desc = @{
        @kAudioAggregateDeviceUIDKey : aggUID,
        @kAudioAggregateDeviceNameKey : @"Bring to Nano Listen",
        @kAudioAggregateDeviceIsPrivateKey : @1,
        @kAudioAggregateDeviceMainSubDeviceKey : nanoUID,
        @kAudioAggregateDeviceSubDeviceListKey : @[
            @{@kAudioSubDeviceUIDKey : nanoUID},
            @{@kAudioSubDeviceUIDKey : outputUID, @kAudioSubDeviceDriftCompensationKey : @1},
        ],
    };
    OSStatus st = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)desc, &_aggregate);
    if (st != noErr) return [self fail:@"Cannot create the aggregate device" status:st error:error];

    // The aggregate publishes its streams asynchronously.
    int nIn = 0, nOut = 0;
    for (int i = 0; i < 100; ++i) {
        nIn = channelCount(_aggregate, kAudioObjectPropertyScopeInput);
        nOut = channelCount(_aggregate, kAudioObjectPropertyScopeOutput);
        const int want = channelCount(nano, kAudioObjectPropertyScopeOutput) + channelCount(output, kAudioObjectPropertyScopeOutput);
        if (nIn > 0 && nOut >= want) break;
        usleep(20000);
    }
    const int nanoOut = channelCount(nano, kAudioObjectPropertyScopeOutput);
    const int macOut = channelCount(output, kAudioObjectPropertyScopeOutput);
    if (nIn <= 0 || nOut < nanoOut + macOut || macOut <= 0)
        return [self fail:@"The aggregate device did not come up" status:-2 error:error];

    Float64 rate = kRate;
    auto ra = addr(kAudioDevicePropertyNominalSampleRate);
    AudioObjectSetPropertyData(_aggregate, &ra, 0, nullptr, sizeof(rate), &rate);
    UInt32 bf = std::clamp<UInt32>(bufferFrames, 32, 1024);
    auto ba = addr(kAudioDevicePropertyBufferFrameSize);
    AudioObjectSetPropertyData(_aggregate, &ba, 0, nullptr, sizeof(bf), &bf);
    UInt32 bfSize = sizeof(bf);
    AudioObjectGetPropertyData(_aggregate, &ba, 0, nullptr, &bfSize, &bf);
    _bufferFrames = bf;

    _s->numInputs = std::min(nIn, kMaxInputs);
    _s->numOutputs = nOut;
    _s->macOutOffset = nanoOut;
    _s->macOutChannels = std::min(macOut, 2);
    _s->sampleTime = 0;

    AudioComponentDescription cd = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(nullptr, &cd);
    AudioUnit unit = nullptr;
    if (!comp || (st = AudioComponentInstanceNew(comp, &unit)) != noErr)
        return [self fail:@"Cannot open the HAL output unit" status:st error:error];
    _s->unit = unit;

    UInt32 one = 1;
    if ((st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)))
        return [self fail:@"EnableIO input" status:st error:error];
    if ((st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, 4)))
        return [self fail:@"EnableIO output" status:st error:error];
    AudioObjectID agg = _aggregate;
    if ((st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &agg, sizeof(agg))))
        return [self fail:@"Select aggregate device" status:st error:error];

    auto fmt = [](int ch) {
        AudioStreamBasicDescription f = {};
        f.mSampleRate = kRate;
        f.mFormatID = kAudioFormatLinearPCM;
        f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
        f.mBytesPerPacket = f.mBytesPerFrame = 4;
        f.mFramesPerPacket = 1;
        f.mChannelsPerFrame = (UInt32)ch;
        f.mBitsPerChannel = 32;
        return f;
    };
    AudioStreamBasicDescription inFmt = fmt(_s->numInputs), outFmt = fmt(nOut);
    if ((st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &inFmt, sizeof(inFmt))))
        return [self fail:@"Input format" status:st error:error];
    if ((st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &outFmt, sizeof(outFmt))))
        return [self fail:@"Output format" status:st error:error];
    UInt32 maxFrames = kMaxFrames;
    AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4);
    AURenderCallbackStruct cb = {renderCallback, _s};
    if ((st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb))))
        return [self fail:@"Render callback" status:st error:error];
    if ((st = AudioUnitInitialize(unit))) return [self fail:@"Initialize" status:st error:error];
    if ((st = AudioOutputUnitStart(unit))) return [self fail:@"Start" status:st error:error];
    return YES;
}

- (void)stop
{
    if (_s->unit) {
        AudioOutputUnitStop(_s->unit);
        AudioUnitUninitialize(_s->unit);
        AudioComponentInstanceDispose(_s->unit);
        _s->unit = nullptr;
    }
    if (_aggregate != kAudioObjectUnknown) {
        AudioHardwareDestroyAggregateDevice(_aggregate);
        _aggregate = kAudioObjectUnknown;
    }
}

/// Waits until the render thread has finished any cycle that might still use a swapped-out object.
- (void)waitForRenderCycles
{
    if (!_s->unit) return;
    const uint64_t start = _s->cycles.load(std::memory_order_acquire);
    for (int i = 0; i < 100 && _s->cycles.load(std::memory_order_acquire) < start + 2; ++i) usleep(2000);
}

- (void)setPluginRenderBlock:(AURenderBlock)renderBlock outputChannels:(NSInteger)outputChannels
{
    PluginSlot *slot = nullptr;
    if (renderBlock) {
        slot = new PluginSlot();
        slot->block = renderBlock;
        slot->outChannels = (int)std::clamp<NSInteger>(outputChannels, 1, 2);
    }
    PluginSlot *old = _s->plugin.exchange(slot, std::memory_order_acq_rel);
    if (old) {
        [self waitForRenderCycles];
        delete old;
    }
}

- (void)setCaptureChainFIR:(NSData *)taps scale:(float)scale driveMode:(NSInteger)driveMode
{
    CaptureChain *c = nullptr;
    const size_t n = taps.length / sizeof(float);
    if (n > 0) {
        c = new CaptureChain();
        const float *h = (const float *)taps.bytes;
        c->taps.assign(h, h + n);
        std::reverse(c->taps.begin(), c->taps.end());
        c->work.assign(n - 1 + kMaxFrames, 0.0f);
        c->scale = scale;
        c->mode = (int)driveMode;
        c->dcR = 1.0f - (float)(2.0 * M_PI * 5.0 / kRate);
    }
    CaptureChain *old = _s->chain.exchange(c, std::memory_order_acq_rel);
    if (old) {
        [self waitForRenderCycles];
        delete old;
    }
}

static NanoIR *makeIR(NSData *impulse)
{
    NanoIR *ir = nullptr;
    const size_t n = impulse.length / sizeof(float);
    if (n > 0) {
        ir = new NanoIR();
        const float *h = (const float *)impulse.bytes;
        ir->taps.assign(h, h + n);
        std::reverse(ir->taps.begin(), ir->taps.end());
        ir->workL.assign(n - 1 + kMaxFrames, 0.0f);
        ir->workR.assign(n - 1 + kMaxFrames, 0.0f);
        ir->outL.assign(kMaxFrames, 0.0f);
        ir->outR.assign(kMaxFrames, 0.0f);
    }
    return ir;
}

- (void)setNanoIR:(NSData *)impulse
{
    NanoIR *old = _s->nanoIR.exchange(makeIR(impulse), std::memory_order_acq_rel);
    if (old) {
        [self waitForRenderCycles];
        delete old;
    }
}

- (void)setNAMIR:(NSData *)impulse
{
    NanoIR *old = _s->namIR.exchange(makeIR(impulse), std::memory_order_acq_rel);
    if (old) {
        [self waitForRenderCycles];
        delete old;
    }
}

- (void)setInternalEngine:(void *)engineHandle
{
    _s->engine.store(static_cast<bringtonano::Engine *>(engineHandle), std::memory_order_release);
    [self waitForRenderCycles];
}

- (LiveMonitorProcessor)processor { return (LiveMonitorProcessor)_s->processor.load(); }
- (void)setProcessor:(LiveMonitorProcessor)p { _s->processor.store((int)p); }
- (LiveMonitorSource)source { return (LiveMonitorSource)_s->source.load(); }
- (void)setSource:(LiveMonitorSource)src { _s->source.store((int)src); }
- (NSInteger)dryChannel { return _s->dryCh.load(); }
- (void)setDryChannel:(NSInteger)c { _s->dryCh.store((int)c); }
- (NSInteger)nanoLeftChannel { return _s->nanoL.load(); }
- (void)setNanoLeftChannel:(NSInteger)c { _s->nanoL.store((int)c); }
- (NSInteger)nanoRightChannel { return _s->nanoR.load(); }
- (void)setNanoRightChannel:(NSInteger)c { _s->nanoR.store((int)c); }

- (float)inputTrimDB { return _inputTrimDB; }
- (void)setInputTrimDB:(float)db { _inputTrimDB = db; _s->trim.store(dbToLin(db)); }
- (float)namGainDB { return _namGainDB; }
- (void)setNamGainDB:(float)db { _namGainDB = db; _s->namGain.store(dbToLin(db)); }
- (float)nanoGainDB { return _nanoGainDB; }
- (void)setNanoGainDB:(float)db { _nanoGainDB = db; _s->nanoGain.store(dbToLin(db)); }
- (float)diGainDB { return _diGainDB; }
- (void)setDiGainDB:(float)db { _diGainDB = db; _s->diGain.store(dbToLin(db)); }
- (float)masterGainDB { return _masterGainDB; }
- (void)setMasterGainDB:(float)db { _masterGainDB = db; _s->master.store(db <= -90 ? 0.0f : dbToLin(db)); }

- (BOOL)startReamp:(NSData *)samples nanoOutChannel:(NSInteger)nanoOutChannel tailFrames:(NSInteger)tailFrames
{
    if (!_s->unit || _s->reampState.load() == 1) return NO;
    const size_t n = samples.length / sizeof(float);
    _s->reampPlay.assign((const float *)samples.bytes, (const float *)samples.bytes + n);
    _s->reampRec.assign(4, std::vector<float>(n + (size_t)std::max<NSInteger>(0, tailFrames), 0.0f));
    _s->reampOut = (int)nanoOutChannel;
    _s->reampPos = 0;
    _s->reampState.store(1, std::memory_order_release);
    return YES;
}

- (BOOL)reampFinished { return _s->reampState.load(std::memory_order_acquire) == 2; }

- (NSData *)reampRecordingForChannel:(NSInteger)channel
{
    if (_s->reampState.load() != 2 || channel < 0 || channel >= (NSInteger)_s->reampRec.size()) return [NSData data];
    const auto &v = _s->reampRec[(size_t)channel];
    return [NSData dataWithBytes:v.data() length:v.size() * sizeof(float)];
}

- (LiveMonitorMeters)readMetersResettingPeaks:(BOOL)resetPeaks resetEnergy:(BOOL)resetEnergy
{
    LiveMonitorMeters m = {};
    auto take = [&](std::atomic<float> &a) { return resetPeaks ? a.exchange(0) : a.load(); };
    for (int i = 0; i < 8; ++i) m.inputPeak[i] = take(_s->inPeak[i]);
    m.namPeak = take(_s->namPeak);
    m.nanoPeak = take(_s->nanoPeak);
    m.outputPeak = take(_s->outPeak);
    m.cpuLoad = take(_s->cpu);
    m.namEnergy = _s->namEnergy.load();
    m.nanoEnergy = _s->nanoEnergy.load();
    m.playingSeconds = _s->playingFrames.load() / kRate;
    m.xruns = _s->xruns.load();
    m.lastError = _s->lastError.load();
    if (resetEnergy) _s->resetEnergy.store(true);
    return m;
}

@end

NSView *LiveMonitorCocoaViewForAudioUnit(AudioUnit unit, CGFloat width, CGFloat height)
{
    UInt32 size = 0;
    Boolean writable = false;
    if (AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &size, &writable) != noErr ||
        size < sizeof(AudioUnitCocoaViewInfo))
        return nil;
    std::vector<uint8_t> raw(size);
    auto *info = (AudioUnitCocoaViewInfo *)raw.data();
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, info, &size) != noErr) return nil;
    NSURL *bundleURL = (__bridge_transfer NSURL *)info->mCocoaAUViewBundleLocation;
    const UInt32 numClasses = (size - offsetof(AudioUnitCocoaViewInfo, mCocoaAUViewClass)) / sizeof(CFStringRef);
    NSString *className = numClasses > 0 ? (__bridge_transfer NSString *)info->mCocoaAUViewClass[0] : nil;
    for (UInt32 i = 1; i < numClasses; ++i) CFRelease(info->mCocoaAUViewClass[i]);
    NSBundle *bundle = bundleURL ? [NSBundle bundleWithURL:bundleURL] : nil;
    Class cls = className ? [bundle classNamed:className] : nil;
    if (!cls || ![cls conformsToProtocol:@protocol(AUCocoaUIBase)]) return nil;
    id<AUCocoaUIBase> factory = [[cls alloc] init];
    return [factory uiViewForAudioUnit:unit withSize:NSMakeSize(width, height)];
}
