// CaptureLink.cpp — see CaptureLink.h.

#include "CaptureLink.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <vector>

namespace
{

constexpr int kMaxChannels = 32;
constexpr int kEdgeZeroRun = 256; // consecutive exact zeros on the marker channel

void updatePeak(std::atomic<float>& slot, float v)
{
  if (v > slot.load(std::memory_order_relaxed))
    slot.store(v, std::memory_order_relaxed);
}

struct Link
{
  Link(int maxRecord, int maxPlayback)
  : record(static_cast<size_t>(std::max(1, maxRecord)), 0.0f)
  , auxRecord(static_cast<size_t>(std::max(1, maxRecord)), 0.0f)
  , playback(static_cast<size_t>(std::max(1, maxPlayback)), 0.0f)
  {
    for (auto& p : channelPeaks)
      p.store(0.0f);
  }

  // configuration
  std::atomic<int> captureInChannel{1};
  std::atomic<int> markerChannel{2};
  std::atomic<int> driveMode{CLDriveBalanced};
  std::atomic<float> gain{1.0f};

  // counters
  std::atomic<int64_t> nanoFrame{0};
  std::atomic<int64_t> playerFrame{0};

  // recording (written by the Nano thread only)
  std::vector<float> record;
  std::vector<float> auxRecord;     // second channel, recorded in lockstep with `record`
  std::atomic<int> auxChannel{-1};  // -1: off (zeros)
  std::atomic<int> recordRequest{0}; // 1 start, 2 stop (consumed by the Nano thread)
  std::atomic<bool> recording{false};
  std::atomic<int64_t> recordStart{-1};
  std::atomic<int> recorded{0};

  // marker
  std::atomic<uint32_t> edgeGeneration{0};
  uint32_t edgeSeenGeneration = 0; // Nano thread
  std::atomic<bool> edgeArmed{false};
  std::atomic<int64_t> edgeFrame{-1};
  int zeroRun = 0; // Nano thread
  /// Marker channel carried a non-zero sample since arming. The edge is the transition signal → digital zero:
  /// a run of zeros that was already there when arming (e.g. the preset's noise gate muting In 3) is no marker.
  std::atomic<bool> markerSawSignal{false};

  // playback
  std::vector<float> playback;
  std::atomic<int> playbackLength{0};
  std::atomic<int> state{CLPlayIdle};
  std::atomic<int64_t> startFrame{0};
  int pos = 0; // player thread

  // meters
  std::array<std::atomic<float>, kMaxChannels> channelPeaks;
  std::atomic<float> playerPeak{0.0f};

  void processNano(const float* const* in, int numIn, int frames)
  {
    const int64_t base = nanoFrame.load(std::memory_order_relaxed);
    for (int c = 0; c < numIn && c < kMaxChannels; ++c)
    {
      const float* x = in ? in[c] : nullptr;
      if (!x)
        continue;
      float p = 0.0f;
      for (int i = 0; i < frames; ++i)
        p = std::max(p, std::fabs(x[i]));
      updatePeak(channelPeaks[static_cast<size_t>(c)], p);
    }

    // marker edge
    const uint32_t gen = edgeGeneration.load(std::memory_order_acquire);
    if (gen != edgeSeenGeneration)
    {
      edgeSeenGeneration = gen;
      zeroRun = 0;
      markerSawSignal.store(false, std::memory_order_release);
    }
    const int mc = markerChannel.load(std::memory_order_relaxed);
    if (edgeArmed.load(std::memory_order_acquire) && in && mc >= 0 && mc < numIn && in[mc])
    {
      const float* m = in[mc];
      for (int i = 0; i < frames; ++i)
      {
        if (m[i] == 0.0f)
        {
          if (!markerSawSignal.load(std::memory_order_relaxed))
            continue;
          if (++zeroRun == kEdgeZeroRun)
          {
            const int64_t edge = base + i - (kEdgeZeroRun - 1);
            edgeFrame.store(edge, std::memory_order_release);
            edgeArmed.store(false, std::memory_order_release);
            break;
          }
        }
        else
        {
          zeroRun = 0;
          if (!markerSawSignal.load(std::memory_order_relaxed))
            markerSawSignal.store(true, std::memory_order_release);
        }
      }
    }

    // recording
    const int req = recordRequest.exchange(0);
    if (req == 1)
    {
      recorded.store(0, std::memory_order_release);
      recordStart.store(base, std::memory_order_release);
      recording.store(true, std::memory_order_release);
    }
    else if (req == 2)
    {
      recording.store(false, std::memory_order_release);
    }
    const int cc = captureInChannel.load(std::memory_order_relaxed);
    if (recording.load(std::memory_order_relaxed) && in && cc >= 0 && cc < numIn && in[cc])
    {
      const int n = recorded.load(std::memory_order_relaxed);
      const int room = static_cast<int>(record.size()) - n;
      const int take = std::min(room, frames);
      if (take > 0)
      {
        std::memcpy(record.data() + n, in[cc], sizeof(float) * static_cast<size_t>(take));
        const int ac = auxChannel.load(std::memory_order_relaxed);
        if (ac >= 0 && ac < numIn && in[ac])
          std::memcpy(auxRecord.data() + n, in[ac], sizeof(float) * static_cast<size_t>(take));
        else
          std::memset(auxRecord.data() + n, 0, sizeof(float) * static_cast<size_t>(take));
      }
      recorded.store(n + std::max(0, take), std::memory_order_release);
      if (take < frames)
        recording.store(false, std::memory_order_release);
    }

    nanoFrame.store(base + frames, std::memory_order_release);
  }

  void renderPlayer(float* const* out, int numOut, int frames)
  {
    const int64_t base = playerFrame.load(std::memory_order_relaxed);
    float* tmp = (numOut > 0) ? out[0] : nullptr;
    if (!tmp)
    {
      playerFrame.store(base + frames, std::memory_order_release);
      return;
    }

    const int loadedState = state.load(std::memory_order_acquire);
    int st = loadedState;
    const int len = playbackLength.load(std::memory_order_acquire);
    const int64_t sf = startFrame.load(std::memory_order_acquire);

    for (int k = 0; k < frames; ++k)
    {
      const int64_t f = base + k;
      float v = 0.0f;
      if (st == CLPlayScheduled && f >= sf)
      {
        st = CLPlayPlaying;
        pos = static_cast<int>(std::min<int64_t>(len, f - sf)); // late start: skip what is already past
      }
      if (st == CLPlayPlaying)
      {
        if (pos < len)
          v = playback[static_cast<size_t>(pos++)];
        if (pos >= len)
          st = CLPlayFinished;
      }
      tmp[k] = v;
    }
    if (st != loadedState)
    {
      // Only publish our own transition: another thread may have (re)scheduled meanwhile.
      int expected = loadedState;
      state.compare_exchange_strong(expected, st, std::memory_order_acq_rel);
    }

    const float g = gain.load(std::memory_order_relaxed);
    const int mode = driveMode.load(std::memory_order_relaxed);
    float peak = 0.0f;
    for (int k = 0; k < frames; ++k)
    {
      float y = tmp[k] * g;
      y = std::max(-1.0f, std::min(1.0f, std::isfinite(y) ? y : 0.0f));
      tmp[k] = y;
      peak = std::max(peak, std::fabs(y));
    }
    updatePeak(playerPeak, peak);

    // out[0] holds the mono signal; distribute it.
    float* l = out[0];
    float* r = numOut > 1 ? out[1] : nullptr;
    switch (mode)
    {
      case CLDriveRight:
        if (r)
          std::memcpy(r, l, sizeof(float) * static_cast<size_t>(frames));
        std::memset(l, 0, sizeof(float) * static_cast<size_t>(frames));
        break;
      case CLDriveMono:
        if (r)
          std::memcpy(r, l, sizeof(float) * static_cast<size_t>(frames));
        break;
      case CLDriveBalanced:
        if (r)
          for (int k = 0; k < frames; ++k)
            r[k] = -l[k];
        break;
      case CLDriveLeft:
      default:
        if (r)
          std::memset(r, 0, sizeof(float) * static_cast<size_t>(frames));
        break;
    }
    for (int c = 2; c < numOut; ++c)
      if (out[c])
        std::memset(out[c], 0, sizeof(float) * static_cast<size_t>(frames));

    playerFrame.store(base + frames, std::memory_order_release);
  }
};

Link* L(CLHandle h) { return static_cast<Link*>(h); }

} // namespace

extern "C" {

CLHandle CLCreate(int maxRecordFrames, int maxPlaybackFrames) { return new Link(maxRecordFrames, maxPlaybackFrames); }
void CLDestroy(CLHandle h) { delete L(h); }

void CLSetChannels(CLHandle h, int captureInChannel, int markerChannel)
{
  L(h)->captureInChannel.store(captureInChannel);
  L(h)->markerChannel.store(markerChannel);
}

bool CLSetPlayback(CLHandle h, const float* data, int frames)
{
  auto* l = L(h);
  const int st = l->state.load();
  if (st == CLPlayScheduled || st == CLPlayPlaying)
    return false;
  if (frames < 0 || frames > static_cast<int>(l->playback.size()))
    return false;
  l->playbackLength.store(0, std::memory_order_release);
  if (frames > 0)
    std::memcpy(l->playback.data(), data, sizeof(float) * static_cast<size_t>(frames));
  l->playbackLength.store(frames, std::memory_order_release);
  l->state.store(CLPlayIdle, std::memory_order_release);
  return true;
}

void CLSetDriveMode(CLHandle h, CLDriveMode mode) { L(h)->driveMode.store(mode); }
void CLSetPlayerGain(CLHandle h, float linear) { L(h)->gain.store(linear); }

int64_t CLNanoFrame(CLHandle h) { return L(h)->nanoFrame.load(std::memory_order_acquire); }
int64_t CLPlayerFrame(CLHandle h) { return L(h)->playerFrame.load(std::memory_order_acquire); }

void CLStartRecording(CLHandle h)
{
  L(h)->recordStart.store(-1);
  L(h)->recorded.store(0);
  L(h)->recordRequest.store(1);
}
void CLStopRecording(CLHandle h) { L(h)->recordRequest.store(2); }
int64_t CLRecordStartFrame(CLHandle h) { return L(h)->recordStart.load(std::memory_order_acquire); }
int CLRecordedFrames(CLHandle h) { return L(h)->recorded.load(std::memory_order_acquire); }
const float* CLRecordData(CLHandle h) { return L(h)->record.data(); }
void CLSetAuxChannel(CLHandle h, int channel) { L(h)->auxChannel.store(channel); }
const float* CLAuxRecordData(CLHandle h) { return L(h)->auxRecord.data(); }

void CLArmEdge(CLHandle h)
{
  auto* l = L(h);
  l->edgeFrame.store(-1);
  l->edgeGeneration.fetch_add(1, std::memory_order_acq_rel);
  l->edgeArmed.store(true, std::memory_order_release);
}
bool CLMarkerSawSignal(CLHandle h)
{
  return L(h)->markerSawSignal.load(std::memory_order_acquire);
}
void CLDisarmEdge(CLHandle h) { L(h)->edgeArmed.store(false); }
int64_t CLEdgeFrame(CLHandle h) { return L(h)->edgeFrame.load(std::memory_order_acquire); }

void CLStartPlaybackAt(CLHandle h, int64_t playerFrame)
{
  auto* l = L(h);
  l->startFrame.store(playerFrame, std::memory_order_release);
  l->state.store(CLPlayScheduled, std::memory_order_release);
}

void CLStopPlayback(CLHandle h) { L(h)->state.store(CLPlayIdle, std::memory_order_release); }

CLPlayState CLPlaybackState(CLHandle h) { return static_cast<CLPlayState>(L(h)->state.load(std::memory_order_acquire)); }

float CLChannelPeak(CLHandle h, int channel, bool reset)
{
  if (channel < 0 || channel >= kMaxChannels)
    return 0.0f;
  auto& slot = L(h)->channelPeaks[static_cast<size_t>(channel)];
  return reset ? slot.exchange(0.0f) : slot.load();
}
float CLPlayerPeak(CLHandle h, bool reset) { return reset ? L(h)->playerPeak.exchange(0.0f) : L(h)->playerPeak.load(); }

void CLProcessNanoInput(CLHandle h, const float* const* inputs, int numInputs, int frames)
{
  L(h)->processNano(inputs, numInputs, frames);
}

void CLRenderPlayer(CLHandle h, float* const* outputs, int numOutputs, int frames)
{
  L(h)->renderPlayer(outputs, numOutputs, frames);
}

} // extern "C"
