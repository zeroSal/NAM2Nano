// nam_render — offline: process a mono float32 48 kHz WAV through a .nam model.
//   nam_render model.nam in.wav out.wav [inputGainDB] [outputGainDB]
// The output is written as float32 WAV with no clip guard headroom issues (output gain default -12 dB).
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <iostream>
#include <vector>

#include "NAMEngine.hpp"

static std::vector<float> readWav(const char* path)
{
  std::ifstream f(path, std::ios::binary);
  std::vector<char> b((std::istreambuf_iterator<char>(f)), {});
  size_t i = 12;
  int fmt = 0, bits = 32, ch = 1;
  while (i + 8 <= b.size())
  {
    uint32_t sz;
    std::memcpy(&sz, &b[i + 4], 4);
    if (!std::memcmp(&b[i], "fmt ", 4))
    {
      uint16_t v;
      std::memcpy(&v, &b[i + 8], 2); fmt = v;
      std::memcpy(&v, &b[i + 10], 2); ch = v;
      std::memcpy(&v, &b[i + 22], 2); bits = v;
    }
    if (!std::memcmp(&b[i], "data", 4))
    {
      if (fmt != 3 || bits != 32) throw std::runtime_error("expects float32 WAV");
      size_t n = sz / 4 / ch;
      std::vector<float> out(n);
      for (size_t k = 0; k < n; ++k) std::memcpy(&out[k], &b[i + 8 + k * 4 * ch], 4);
      return out;
    }
    i += 8 + sz + (sz & 1);
  }
  throw std::runtime_error("no data chunk");
}

static void writeWav(const char* path, const std::vector<float>& x)
{
  std::ofstream f(path, std::ios::binary);
  auto u32 = [&](uint32_t v) { f.write(reinterpret_cast<char*>(&v), 4); };
  auto u16 = [&](uint16_t v) { f.write(reinterpret_cast<char*>(&v), 2); };
  f.write("RIFF", 4); u32(36 + x.size() * 4); f.write("WAVEfmt ", 8);
  u32(16); u16(3); u16(1); u32(48000); u32(48000 * 4); u16(4); u16(32);
  f.write("data", 4); u32(x.size() * 4);
  f.write(reinterpret_cast<const char*>(x.data()), x.size() * 4);
}

int main(int argc, char** argv)
{
  if (argc < 4) { std::cerr << "usage: nam_render model.nam in.wav out.wav [inDB] [outDB]\n"; return 1; }
  const float inDB = argc > 4 ? std::stof(argv[4]) : 0.0f;
  const float outDB = argc > 5 ? std::stof(argv[5]) : -12.0f;
  auto x = readWav(argv[2]);
  bringtonano::Engine e(48000.0, 4096);
  auto info = e.loadModel(argv[1]);
  e.setInputGainDB(inDB);
  e.setOutputGainDB(outDB);
  e.setOutputMuted(false);
  e.setProcessThroughModel(true);
  std::vector<float> y(x.size());
  // let gain smoothing settle on silence first
  std::vector<float> pre(4800, 0.0f), junk(4800);
  e.processMono(pre.data(), junk.data(), 4800);
  e.processMono(x.data(), y.data(), static_cast<int>(x.size()));
  auto m = e.readMeters(false);
  std::fprintf(stderr, "model %.0f Hz resample %d latency %.2f ms clips %u\n", info.modelSampleRate, info.resampling,
               info.resamplerLatencyMs, m.clips);
  writeWav(argv[3], y);
  return 0;
}
