#pragma once
#include <cmath>

namespace immivio::audio {
// The peak guard activates only inside an actual multichannel -> stereo
// conversion. Ordinary mono/stereo and a diagnostic system mix stay unchanged.
template <class SetOption> inline void stereo_output(SetOption option, bool peak = true) {
  option("audio-channels", "stereo");
  if (peak)
    option("immivio-stereo-peak", "yes");
}

// mpv player/audio.c audio_get_gain cubes the volume slider. A temporary
// linear amplitude multiplier should be applied once, keeping that slider.
inline double ducked_volume(double base, double multiplier) {
  return multiplier == 1.0 ? base : base * std::cbrt(multiplier);
}
} // namespace immivio::audio
