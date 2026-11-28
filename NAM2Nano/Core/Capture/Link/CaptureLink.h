// CaptureLink.h — real-time glue between the Nano Cortex USB input and the Mac output that
// feeds CAPTURE IN (plain C API, imported by Swift through the bridging header).
//
// Used by the calibration (step 3) and as the recorder during captures (the capture signal itself goes
// through the real-time loop, see RealtimeCaptureLoop.swift). This module:
//
//  * counts frames on both sides (Nano input frames, player frames) and never relies on host
//    time stamps;
//  * records the CAPTURE IN channel streamed by the Nano over USB (USB In 2) plus one aux channel
//    (USB In 1: the Nano's own capture signal during a capture);
//  * detects the start marker: USB In 3 goes to exact digital zero when the Nano starts its
//    capture stimulus (stimulus onset follows ~3390 frames later);
//  * plays a test buffer on the Mac output (output-path calibration).
//
// Threading: CLProcessNanoInput() runs on the Nano AUHAL thread, CLRenderPlayer() on the
// output AUHAL thread; everything else is called from the main thread. No locks, no
// allocation on the real-time threads.

#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void *CLHandle;

typedef enum {
    CLDriveLeft = 0,       ///< signal on L only (TRS→TS cable using the tip)
    CLDriveRight = 1,      ///< signal on R only
    CLDriveMono = 2,       ///< same signal on L and R
    CLDriveBalanced = 3,   ///< L = +x, R = −x (TRS→XLR/TRS cable wired as a balanced pair)
} CLDriveMode;

typedef enum {
    CLPlayIdle = 0,
    CLPlayScheduled = 1,
    CLPlayPlaying = 2,
    CLPlayFinished = 3,
} CLPlayState;

CLHandle CLCreate(int maxRecordFrames, int maxPlaybackFrames);
void CLDestroy(CLHandle h);

// ---- configuration (main thread) -------------------------------------------------------
/// 0-based Nano USB input channels: CAPTURE IN (default 1 = "In 2") and marker (default 2 = "In 3").
void CLSetChannels(CLHandle h, int captureInChannel, int markerChannel);
/// Copies `frames` samples into the playback buffer. Returns false if playback is active or too long.
bool CLSetPlayback(CLHandle h, const float *data, int frames);
void CLSetDriveMode(CLHandle h, CLDriveMode mode);
void CLSetPlayerGain(CLHandle h, float linear);

// ---- frame counters ---------------------------------------------------------------------
int64_t CLNanoFrame(CLHandle h);
int64_t CLPlayerFrame(CLHandle h);

// ---- recording of the CAPTURE IN channel ------------------------------------------------
/// Starts a fresh recording at the next Nano block (frame of the first sample: CLRecordStartFrame).
void CLStartRecording(CLHandle h);
void CLStopRecording(CLHandle h);
int64_t CLRecordStartFrame(CLHandle h); ///< -1 until the first block was recorded
int CLRecordedFrames(CLHandle h);       ///< samples readable in CLRecordData (acquire)
const float *CLRecordData(CLHandle h);
/// Second recorded channel (0-based, -1 = off), written in lockstep with CLRecordData: same start frame,
/// same CLRecordedFrames. Used to record USB In 1 (dry INPUT) during a capture.
void CLSetAuxChannel(CLHandle h, int channel);
const float *CLAuxRecordData(CLHandle h);

// ---- sync marker ------------------------------------------------------------------------
void CLArmEdge(CLHandle h);
void CLDisarmEdge(CLHandle h);
/// True once the marker channel carried a non-zero sample after CLArmEdge (only then can the edge be detected).
bool CLMarkerSawSignal(CLHandle h);
int64_t CLEdgeFrame(CLHandle h); ///< Nano frame of the first zero sample, -1 until found

// ---- player -----------------------------------------------------------------------------
/// Starts the playback buffer at `playerFrame` (if already past, the late part is skipped).
void CLStartPlaybackAt(CLHandle h, int64_t playerFrame);
void CLStopPlayback(CLHandle h);
CLPlayState CLPlaybackState(CLHandle h);

// ---- meters (linear peaks) --------------------------------------------------------------
float CLChannelPeak(CLHandle h, int channel, bool reset);
float CLPlayerPeak(CLHandle h, bool reset);

// ---- real-time entry points -------------------------------------------------------------
void CLProcessNanoInput(CLHandle h, const float *const *inputs, int numInputs, int frames);
void CLRenderPlayer(CLHandle h, float *const *outputs, int numOutputs, int frames);

#ifdef __cplusplus
}
#endif
