#pragma once
#include "layer_layout.h"

namespace quest {
// A mask and its fill form two complete groups of the same size (mono or stereo).
inline bool valid_eye_groups(const float *values, int count, int stride) {
  if (count == 0)
    return true;
  const int eyes = values[1] == 0 ? 1 : 2;
  if (count != eyes && count != eyes * 2)
    return false;
  for (int i = 0; i < count; ++i) {
    const auto *p = values + stride * i;
    if (p[1] != (eyes == 1 ? 0 : i % 2 + 1))
      return false;
    if (count > eyes) {
      if (!std::isfinite(p[27]) || p[27] < 0 || p[27] > 15 ||
          (int(p[27]) & 12) != (i < eyes ? 4 : 8))
        return false;
    }
  }
  return true;
}

// Each eye must own its chain until Godot submits the frame.
struct LayerOptions {
  XrCompositionLayerImageLayoutFB layout{};
  XrCompositionLayerSettingsFB settings{};
  XrCompositionLayerColorScaleBiasKHR colors{};
  XrCompositionLayerAlphaBlendFB factors{};

  static bool valid(const float *p, bool filters, bool blend) {
    if (!std::isfinite(p[18]) || p[18] < 0 || p[18] > 15 || std::floor(p[18]) != p[18] ||
        !std::isfinite(p[27]) || p[27] < 0 || p[27] > 15 || std::floor(p[27]) != p[27])
      return false;
    const int f = int(p[18]), b = int(p[27]);
    return (!f || filters) && (f & 3) != 3 && (f & 12) != 12 && (!(b & 12) || blend) &&
           (b & 12) != 12 && (b & 3) != 2;
  }

  int blend = 0;
  bool picture = false;
  void refresh_alpha(XrCompositionLayerBaseHeader &layer, bool enabled) const {
    const bool chroma = picture && enabled;
    layer.layerFlags = XR_COMPOSITION_LAYER_CORRECT_CHROMATIC_ABERRATION_BIT;
    if ((blend & 1) || chroma)
      layer.layerFlags |= XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT;
    if ((blend & 2) && !chroma)
      layer.layerFlags |= XR_COMPOSITION_LAYER_UNPREMULTIPLIED_ALPHA_BIT;
  }

  void apply(XrCompositionLayerBaseHeader &layer, const float *p, bool color, bool chroma) {
    blend = int(p[27]);
    picture = p[19] == 1;
    refresh_alpha(layer, chroma);
    const void *next = image_layout_next(layout, p[17], nullptr);
    if (p[18]) {
      settings = {XR_TYPE_COMPOSITION_LAYER_SETTINGS_FB, next,
                  static_cast<XrCompositionLayerSettingsFlagsFB>(p[18])};
      next = &settings;
    }
    if (color && (p[20] != 1 || p[21] != 1 || p[22] != 1 || p[23] || p[24] || p[25])) {
      colors = {XR_TYPE_COMPOSITION_LAYER_COLOR_SCALE_BIAS_KHR,
                next,
                {p[20], p[21], p[22], 1},
                {p[23], p[24], p[25], 0}};
      next = &colors;
    }
    // Bit 2 writes a mask. Bit 3 adds the following video using destination alpha.
    if (blend & 12) {
      factors = {};
      factors.type = XR_TYPE_COMPOSITION_LAYER_ALPHA_BLEND_FB;
      factors.next = const_cast<void *>(next);
      const bool mask = blend & 4;
      factors.srcFactorColor = mask ? XR_BLEND_FACTOR_ZERO_FB : XR_BLEND_FACTOR_DST_ALPHA_FB;
      factors.dstFactorColor =
          mask ? XR_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA_FB : XR_BLEND_FACTOR_ONE_FB;
      factors.srcFactorAlpha = mask ? XR_BLEND_FACTOR_ONE_FB : XR_BLEND_FACTOR_ZERO_FB;
      factors.dstFactorAlpha = mask ? XR_BLEND_FACTOR_ZERO_FB : XR_BLEND_FACTOR_ONE_FB;
      next = &factors;
    }
    layer.next = next;
  }
};
} // namespace quest
