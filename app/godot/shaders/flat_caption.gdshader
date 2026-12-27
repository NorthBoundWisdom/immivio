shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, depth_test_disabled, blend_premul_alpha;
uniform sampler2D caption_texture : source_color, filter_linear, repeat_disable;
uniform int subtitle_eye = 0;
uniform float backdrop_alpha = 0.0;
uniform bool zero_parallax = false;
void vertex() {
  // Only the captured control bar uses the centre view. Keep each eye's projection.
  if (zero_parallax) {
    MODELVIEW_MATRIX[3].xyz += EYE_OFFSET;
  }
}
void fragment() {
  if (subtitle_eye != 0 && int(VIEW_INDEX) + 1 != subtitle_eye) discard;
  vec4 c = texture(caption_texture, UV);
  ALBEDO = c.rgb;
  ALPHA = c.a + (1.0 - c.a) * backdrop_alpha;
}
