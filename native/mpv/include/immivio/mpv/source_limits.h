#pragma once
#include <cmath>
#include <cstdint>
namespace immivio {
constexpr int64_t source_max_side = 8192, source_max_pixels = 8192LL * 4320;
constexpr double audio_volume_min = 0.0, audio_volume_max = 130.0;
inline bool source_dimensions_supported(int64_t width, int64_t height) {
  return width > 0 && height > 0 && width <= source_max_side && height <= source_max_side &&
         width * height <= source_max_pixels;
}
inline bool audio_volume_supported(double volume) {
  return std::isfinite(volume) && volume >= audio_volume_min && volume <= audio_volume_max;
}
} // namespace immivio
