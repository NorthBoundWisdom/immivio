shader_type spatial;
render_mode unshaded, cull_back;
#include "res://shaders/video_coordinates.gdshaderinc"
uniform sampler2D color_texture : filter_linear, repeat_disable;
uniform mat3 crop_basis = mat3(1.0);
void vertex() {
  eye_index = int(VIEW_INDEX);
  media_direction = crop_basis * vec3(VERTEX.xy, -VERTEX.z);
}
void fragment() {
  vec2 uv = aligned_eye_uv(eye_uv(UV, media_direction));
  ALBEDO = outside_lens(media_direction) ? vec3(0.0) : texture(color_texture, color_uv(uv)).rgb;
}
