#include "layer_options.h"
#include <cassert>
#include <limits>

int main() {
  float groups[4 * 28]{};
  assert(!quest::valid_eye_groups(groups, 2, 28));
  groups[27] = 5;
  groups[28 + 27] = 8;
  assert(quest::valid_eye_groups(groups, 2, 28));
  for (int i = 0; i < 4; ++i) {
    groups[i * 28 + 1] = i % 2 + 1;
    groups[i * 28 + 27] = i < 2 ? 5 : 8;
  }
  assert(quest::valid_eye_groups(groups, 4, 28));
  assert(!quest::valid_eye_groups(groups, 3, 28));
  groups[3 * 28 + 1] = 1;
  assert(!quest::valid_eye_groups(groups, 4, 28));
  quest::LayerOptions chain;
  XrCompositionLayerBaseHeader layer{};
  float p[28]{};
  p[17] = -1;
  p[20] = p[21] = p[22] = 1;
  assert(quest::LayerOptions::valid(p, false, false));
  chain.apply(layer, p, true, false);
  assert(!layer.next && layer.layerFlags == XR_COMPOSITION_LAYER_CORRECT_CHROMATIC_ABERRATION_BIT);
  p[22] = .75f;
  p[24] = .25f;
  assert(quest::LayerOptions::valid(p, false, false));
  chain.apply(layer, p, true, false);
  assert(layer.next == &chain.colors && !chain.colors.next);
  chain.apply(layer, p, false, false);
  assert(!layer.next);
  p[27] = 5;
  assert(!quest::LayerOptions::valid(p, false, false));
  assert(quest::LayerOptions::valid(p, false, true));
  chain.apply(layer, p, false, false);
  assert(layer.next == &chain.factors && !chain.factors.next);
  p[17] = 1;
  p[18] = 9;
  assert(!quest::LayerOptions::valid(p, false, true));
  assert(!quest::LayerOptions::valid(p, true, false));
  assert(quest::LayerOptions::valid(p, true, true));
  chain.apply(layer, p, true, false);
  assert(layer.next == &chain.factors && chain.factors.next == &chain.colors);
  assert(chain.colors.next == &chain.settings && chain.settings.next == &chain.layout);
  assert(!chain.layout.next && chain.settings.layerFlags == 9);
  assert(chain.colors.colorScale.b == .75f && chain.colors.colorBias.g == .25f);
  assert(chain.factors.dstFactorColor == XR_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA_FB);
  p[27] = 8;
  chain.apply(layer, p, false, false);
  assert(chain.factors.next == &chain.settings &&
         chain.factors.srcFactorColor == XR_BLEND_FACTOR_DST_ALPHA_FB);
  p[27] = 0;
  p[19] = 1;
  chain.apply(layer, p, false, true);
  assert(layer.layerFlags & XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT);
  chain.refresh_alpha(layer, false);
  assert(!(layer.layerFlags & XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT));
  p[27] = 12;
  assert(!quest::LayerOptions::valid(p, true, true));
  p[27] = 0;
  p[18] = 3;
  assert(!quest::LayerOptions::valid(p, true, true));
  p[18] = std::numeric_limits<float>::quiet_NaN();
  assert(!quest::LayerOptions::valid(p, true, true));
}
