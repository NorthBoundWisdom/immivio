shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, depth_test_disabled, blend_mix;
#include "res://shaders/projected_subtitles.gdshaderinc"
uniform bool bitmap_enabled = false;
uniform sampler2D bitmap_texture : source_color, filter_linear, repeat_disable;
uniform vec4 bitmap_rect = vec4(0.0, 0.0, 1.0, 1.0);
uniform float bitmap_opacity = 1.0;
void vertex() {
  subtitle_patch_position = vec3(0.0);
  subtitle_patch_eye = vec3(0.0);
  if (subtitle_enabled) {
    subtitle_patch_position = (subtitle_world_to_patch * MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
    subtitle_patch_eye = (subtitle_world_to_patch * INV_VIEW_MATRIX * vec4(EYE_OFFSET, 1.0)).xyz;
  }
}

uniform int subtitle_eye = 0;
void fragment() {
  if (subtitle_eye != 0 && int(VIEW_INDEX) + 1 != subtitle_eye) discard;
  vec4 result = caption_composite(
      vec3(0.0), 0.0,
      projected_caption());
  if (bitmap_enabled) {
    vec2 pos = (UV - bitmap_rect.xy) / bitmap_rect.zw;
    if (any(lessThan(pos, vec2(0.0))) || any(greaterThan(pos, vec2(1.0))))
      discard;
    vec4 ink = texture(bitmap_texture, pos);
    result = vec4(ink.rgb, ink.a * bitmap_opacity);
  }
  ALBEDO = result.rgb;
  ALPHA = result.a;
}
