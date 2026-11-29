// NAMProcessorBridge.mm — Objective-C++ wrapper around bringtonano::Engine.

#import "NAMProcessorBridge.h"

#include <exception>
#include <memory>
#include <cmath>
#include <cstring>
#include <string>
#include <vector>

#include "Engine/NAMEngine.hpp"

static NSString *const NAMBridgeErrorDomain = @"BringToNano.NAMProcessorBridge";

@interface NAMModelLoadResult ()
- (instancetype)initWithInfo:(const bringtonano::ModelLoadInfo &)info;
@end

@implementation NAMModelLoadResult
- (instancetype)initWithInfo:(const bringtonano::ModelLoadInfo &)info {
    if ((self = [super init])) {
        _modelSampleRate = info.modelSampleRate;
        _resampling = info.resampling;
        _inputChannels = info.numInputChannels;
        _outputChannels = info.numOutputChannels;
        _resamplerLatencyMs = info.resamplerLatencyMs;
    }
    return self;
}
@end

@implementation NAMProcessorBridge {
    std::unique_ptr<bringtonano::Engine> _engine;
    float _inputGainDB;
    float _outputGainDB;
    float _toneFrequency;
    float _generatorLevelDB;
    BOOL _processThroughModel;
    BOOL _outputMuted;
}

- (instancetype)initWithHostSampleRate:(double)sampleRate maxBlockSize:(NSInteger)maxBlockSize {
    if ((self = [super init])) {
        _engine = std::make_unique<bringtonano::Engine>(sampleRate, (int)maxBlockSize);
        _toneFrequency = 1000.0f;
        _generatorLevelDB = -20.0f;
        _outputMuted = YES;
        _engine->setToneFrequency(_toneFrequency);
        _engine->setGeneratorLevelDB(_generatorLevelDB);
        _engine->setOutputMuted(true);
    }
    return self;
}

- (nullable NAMModelLoadResult *)loadModelAtPath:(NSString *)path error:(NSError **)error {
    try {
        const auto info = _engine->loadModel(std::string(path.fileSystemRepresentation));
        return [[NAMModelLoadResult alloc] initWithInfo:info];
    } catch (const std::exception &e) {
        if (error) {
            *error = [NSError errorWithDomain:NAMBridgeErrorDomain
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithUTF8String:e.what()]}];
        }
    } catch (...) {
        if (error) {
            *error = [NSError errorWithDomain:NAMBridgeErrorDomain
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey : @"Unknown error while loading the model"}];
        }
    }
    return nil;
}

- (void)unloadModel { _engine->unloadModel(); }
- (void)collectGarbage { _engine->collectGarbage(); }
- (BOOL)hasModel { return _engine->hasModel(); }
- (double)hostSampleRate { return _engine->hostSampleRate(); }

- (NAMSourceMode)sourceMode { return (NAMSourceMode)_engine->sourceMode(); }
- (void)setSourceMode:(NAMSourceMode)sourceMode { _engine->setSourceMode((bringtonano::SourceMode)sourceMode); }

- (NSInteger)sourceChannel { return _engine->sourceChannel(); }
- (void)setSourceChannel:(NSInteger)sourceChannel { _engine->setSourceChannel((int)sourceChannel); }

- (BOOL)processThroughModel { return _processThroughModel; }
- (void)setProcessThroughModel:(BOOL)on { _processThroughModel = on; _engine->setProcessThroughModel(on); }

- (BOOL)outputMuted { return _outputMuted; }
- (void)setOutputMuted:(BOOL)muted { _outputMuted = muted; _engine->setOutputMuted(muted); }

- (float)inputGainDB { return _inputGainDB; }
- (void)setInputGainDB:(float)db { _inputGainDB = db; _engine->setInputGainDB(db); }

- (float)outputGainDB { return _outputGainDB; }
- (void)setOutputGainDB:(float)db { _outputGainDB = db; _engine->setOutputGainDB(db); }

- (float)toneFrequency { return _toneFrequency; }
- (void)setToneFrequency:(float)hz { _toneFrequency = hz; _engine->setToneFrequency(hz); }

- (float)generatorLevelDB { return _generatorLevelDB; }
- (void)setGeneratorLevelDB:(float)db { _generatorLevelDB = db; _engine->setGeneratorLevelDB(db); }

- (NAMMeterSnapshot)readMetersResettingPeaks:(BOOL)reset {
    const auto s = _engine->readMeters(reset);
    NAMMeterSnapshot out;
    out.sourcePeak = s.sourcePeak;
    out.modelInPeak = s.modelInPeak;
    out.outputPeak = s.outputPeak;
    out.xruns = s.xruns;
    out.overloads = s.overloads;
    out.clips = s.clips;
    out.cpuLoad = s.cpuLoad;
    return out;
}

- (float)inputChannelPeak:(NSInteger)channel reset:(BOOL)reset {
    return _engine->readInputChannelPeak((int)channel, reset);
}

- (void *)engineHandle { return _engine.get(); }

@end

@implementation NAMOfflineRenderer

+ (nullable NSData *)renderModelAtPath:(NSString *)path
                                 input:(NSData *)input
                           inputGainDB:(float)inputGainDB
                          outputGainDB:(float)outputGainDB
                            loadResult:(NAMModelLoadResult **)loadResult
                                 error:(NSError **)error {
    try {
        constexpr int kBlock = 4096;
        bringtonano::Engine engine(48000.0, kBlock);
        const auto info = engine.loadModel(std::string(path.fileSystemRepresentation));
        if (loadResult) *loadResult = [[NAMModelLoadResult alloc] initWithInfo:info];
        engine.setInputGainDB(inputGainDB);
        engine.setOutputGainDB(outputGainDB);
        engine.setOutputMuted(false);
        engine.setProcessThroughModel(true);

        // Let the gain smoothers settle (and the model see silence) before the real signal.
        std::vector<float> pre(9600, 0.0f), junk(9600, 0.0f);
        engine.processMono(pre.data(), junk.data(), static_cast<int>(pre.size()));

        const size_t n = input.length / sizeof(float);
        const int latency = info.resampling ? static_cast<int>(std::lround(info.resamplerLatencyMs * 48.0)) : 0;
        std::vector<float> in(n + static_cast<size_t>(latency), 0.0f);
        std::memcpy(in.data(), input.bytes, n * sizeof(float));
        std::vector<float> out(in.size(), 0.0f);
        size_t offset = 0;
        while (offset < in.size()) {
            const int chunk = static_cast<int>(std::min<size_t>(kBlock, in.size() - offset));
            engine.processMono(in.data() + offset, out.data() + offset, chunk);
            offset += static_cast<size_t>(chunk);
        }
        return [NSData dataWithBytes:out.data() + latency length:n * sizeof(float)];
    } catch (const std::exception &e) {
        if (error) {
            *error = [NSError errorWithDomain:NAMBridgeErrorDomain
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithUTF8String:e.what()]}];
        }
    } catch (...) {
        if (error) {
            *error = [NSError errorWithDomain:NAMBridgeErrorDomain
                                         code:4
                                     userInfo:@{NSLocalizedDescriptionKey : @"Unknown error while rendering the model"}];
        }
    }
    return nil;
}

@end

void NAMEngineRender(void *engineHandle, const float *const *inputs, int numInputs, float *const *outputs,
                     int numOutputs, int outputChannel, int frames) {
    static_cast<bringtonano::Engine *>(engineHandle)->render(inputs, numInputs, outputs, numOutputs, outputChannel, frames);
}

void NAMEngineReportHostError(void *engineHandle) {
    static_cast<bringtonano::Engine *>(engineHandle)->reportHostError();
}
