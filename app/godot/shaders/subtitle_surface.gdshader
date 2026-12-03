shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, depth_test_disabled, blend_mix;
#include "res://shaders/projected_subtitles.gdshaderinc"
uniform bool bitmap_enabled = false;
uniform sampler2D bitmap_texture : source_color, filter_linear, repeat_disable;
uniform vec4 bitmap_rect = vec4(0.0, 0.0, 1.0, 1.0);
uniform float bitmap_opacity = 1.0;
varying vec3 subtitle_direction;
varying flat int physical_eye;
void vertex() {
  subtitle_direction = VERTEX;
  physical_eye = int(VIEW_INDEX);
}
void fragment() {
  vec4 result = caption_composite(
      vec3(0.0), 0.0,
      projected_caption(subtitle_direction, length(EYE_OFFSET) > 0.0 ? physical_eye : -1));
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
