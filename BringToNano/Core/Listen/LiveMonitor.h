// LiveMonitor.h — real-time A/B monitor: guitar DI from the Nano (USB) → NAM → Mac output,
// switchable against the Nano's own processed output (its capture) on the same output.
//
// Pure Objective-C header (imported by Swift through the bridging header).
//
// Audio path (one AUHAL on a private aggregate device: Nano = clock + inputs, Mac output = drift-compensated):
//
//   Nano USB In[dry] ─ input trim ─┬─ NAM (hosted AU, or the internal NeuralAmpModelerCore engine) ─ NAM gain ─┐
//                                  └──────────────────────────────────────────────────── DI ────────────────────┤ crossfaded
//   Nano USB In[nanoL/R] (the Nano's output, i.e. its capture) ────────────────────────────── Nano gain ─────────┘ selection
//                                                                                     ─ master ─ Mac output L/R
// The Nano's own USB outputs always receive silence (USB Out 3 is its reamp input).

#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LiveMonitorSource) {
    LiveMonitorSourceNAM = 0,
    LiveMonitorSourceNano = 1,
    LiveMonitorSourceDI = 2,
};

typedef NS_ENUM(NSInteger, LiveMonitorProcessor) {
    LiveMonitorProcessorPlugin = 0,   ///< hosted Audio Unit (render block)
    LiveMonitorProcessorInternal = 1, ///< bringtonano::Engine (NAMProcessorBridge.engineHandle)
};

typedef struct {
    float inputPeak[8];  ///< raw Nano USB inputs 1…8, linear
    float namPeak;       ///< NAM path after NAM gain, linear
    float nanoPeak;      ///< Nano path after Nano gain, linear
    float outputPeak;    ///< Mac output after master, linear
    double namEnergy;    ///< Σ x² of the NAM path (post gain) over playing blocks since the last reset
    double nanoEnergy;   ///< same for the Nano path
    double playingSeconds; ///< seconds of blocks with the DI above the playing threshold
    uint32_t xruns;      ///< render errors (cumulative)
    int32_t lastError;   ///< last OSStatus from the input pull or the plugin (0 = none)
    float cpuLoad;       ///< max callback time / block duration since last read
} LiveMonitorMeters;

@interface LiveMonitor : NSObject

/// Builds a private aggregate (Nano clock + output device) and starts the AUHAL.
- (BOOL)startWithNanoUID:(NSString *)nanoUID
               outputUID:(NSString *)outputUID
            bufferFrames:(UInt32)bufferFrames
                   error:(NSError **)error;
- (void)stop;
@property (nonatomic, readonly) BOOL running;
/// Buffer size actually granted by the aggregate device (frames).
@property (nonatomic, readonly) UInt32 bufferFrames;

/// The hosted plugin. Set while stopped or running: the swap is RT-safe.
/// `renderBlock` must be the AUAudioUnit's renderBlock, taken after allocateRenderResources;
/// the input bus must accept mono float 48 kHz, the output bus `outputChannels` (1 or 2) float 48 kHz.
- (void)setPluginRenderBlock:(nullable AURenderBlock)renderBlock outputChannels:(NSInteger)outputChannels;
/// bringtonano::Engine* from NAMProcessorBridge.engineHandle (the bridge must outlive its use here). NULL = none.
- (void)setInternalEngine:(nullable void *)engineHandle;

@property (nonatomic) LiveMonitorProcessor processor;
@property (nonatomic) LiveMonitorSource source;
/// 0-based Nano USB input channels.
@property (nonatomic) NSInteger dryChannel;
@property (nonatomic) NSInteger nanoLeftChannel;
@property (nonatomic) NSInteger nanoRightChannel;
@property (nonatomic) float inputTrimDB;  ///< DI → NAM
@property (nonatomic) float namGainDB;
@property (nonatomic) float nanoGainDB;
@property (nonatomic) float diGainDB;
@property (nonatomic) float masterGainDB;

/// Test reamp (developer automation): plays `samples` (mono, 48 kHz) on the Nano's USB output `nanoOutChannel`
/// (0-based; Out 3 = 2 feeds the Nano INPUT in play mode) and records Nano USB inputs 1…4 from the same
/// callback for the length of the buffer plus `tailFrames`. Returns NO if not running or already busy.
- (BOOL)startReamp:(NSData *)samples nanoOutChannel:(NSInteger)nanoOutChannel tailFrames:(NSInteger)tailFrames;
@property (nonatomic, readonly) BOOL reampFinished;
/// Recorded Nano input `channel` (0-based, 0…3) of the last reamp, float32 samples.
- (NSData *)reampRecordingForChannel:(NSInteger)channel;

/// Capture loop (real-time capture): when set, the Mac output carries only the NAM path, post-processed as
/// DC blocker → FIR `taps` (float32, applied as convolution) → × `scale` → clip, distributed on L/R by `driveMode`
/// (0 left only, 1 right only, 2 same on both, 3 balanced L = +x, R = −x). Source, gains and master are bypassed.
/// RT-safe swap; pass nil taps to clear.
- (void)setCaptureChainFIR:(nullable NSData *)taps scale:(float)scale driveMode:(NSInteger)driveMode
    NS_SWIFT_NAME(setCaptureChain(fir:scale:driveMode:));

/// Impulse response (float32, 48 kHz) convolved with the Nano path before the A/B mix: used when the Nano's
/// own cab cannot play the IR the NAM path uses. RT-safe swap; nil clears it.
- (void)setNanoIR:(nullable NSData *)impulse NS_SWIFT_NAME(setNanoIR(_:));

/// Impulse response (float32, 48 kHz) convolved with the NAM path after the model (the tone browser's cab,
/// used with the built-in engine). Not applied in the capture loop. RT-safe swap; nil clears it.
- (void)setNAMIR:(nullable NSData *)impulse NS_SWIFT_NAME(setNAMIR(_:));

- (LiveMonitorMeters)readMetersResettingPeaks:(BOOL)resetPeaks resetEnergy:(BOOL)resetEnergy
    NS_SWIFT_NAME(readMeters(resettingPeaks:resetEnergy:));

@end

@class NSView;
/// AUv2 Cocoa UI (kAudioUnitProperty_CocoaUI) of an Audio Unit instance, or nil.
#ifdef __cplusplus
extern "C"
#endif
NSView *_Nullable LiveMonitorCocoaViewForAudioUnit(AudioUnit unit, CGFloat width, CGFloat height);

NS_ASSUME_NONNULL_END
