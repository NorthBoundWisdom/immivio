shader_type spatial;
// Scene fallback keeps depth occlusion; native UI capture uses the same
// ordering.
render_mode unshaded, cull_disabled, depth_draw_never, blend_mix;

uniform vec4 surface_color : source_color = vec4(0.043, 0.055, 0.075, 0.96);
uniform vec2 surface_size = vec2(1.0);
uniform float corner_radius = 0.02;
uniform float border_width = 0.0;
uniform vec4 border_color : source_color = vec4(0.88, 0.94, 1.0, 0.085);
// Soft studio curvature: lifts upper surface and subtly deepens the lower edge.
uniform float sheen = 0.0;
// Directional glass bevel along the upper edge and top corners.
uniform float rim_light = 0.0;
// Soft top-center ambient accent wash, strictly masked inside the SDF fill.
uniform vec4 glow_color : source_color = vec4(0.0);
// Optional picture (thumbnails, covers) clipped to the same rounded shape.
uniform bool use_texture = false;
uniform sampler2D surface_texture : source_color, filter_linear_mipmap, repeat_disable;

varying vec2 surface_position;

void vertex() {
  // The SDF edge needs fragments on both sides of the logical rectangle.
  // Otherwise the quad clips its outer coverage to a jagged half-alpha edge.
  // Keep the shape and hit bounds unchanged; extend only its transparent skirt.
  VERTEX.xy += sign(VERTEX.xy) * 0.003;
  surface_position = VERTEX.xy;
}

void fragment() {
  float radius = min(corner_radius, min(surface_size.x, surface_size.y) * 0.5);
  vec2 q = abs(surface_position) - (surface_size * 0.5 - vec2(radius));
  float distance = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
  float edge = max(fwidth(distance), 0.0003);
  vec3 base = surface_color.rgb;
  float picture_alpha = 1.0;
  if (use_texture) {
    vec2 uv = clamp(surface_position / surface_size + 0.5, 0.0, 1.0);
    vec4 picture = texture(surface_texture, vec2(uv.x, 1.0 - uv.y));
    base *= picture.rgb;
    picture_alpha = picture.a;
  }
  float height = clamp(surface_position.y / max(surface_size.y, 0.0001) + 0.5, 0.0, 1.0);
  float nx = clamp(abs(surface_position.x) / max(surface_size.x * 0.5, 0.0001), 0.0, 1.0);
  if (!use_texture) {
    if (sheen > 0.0) {
      float lift = pow(height, 1.65) * (0.72 + 0.28 * (1.0 - nx * nx));
      float shade = (1.0 - height) * (1.0 - height);
      base = max(base + vec3(sheen) * (lift - 0.22 * shade), vec3(0.0));
    }
    if (glow_color.a > 0.0) {
      vec2 top_delta = vec2(nx * 0.85, (1.0 - height) * 1.45);
      float aura = exp(-dot(top_delta, top_delta) * 2.2);
      base += glow_color.rgb * (aura * glow_color.a);
    }
  }
  float upper = smoothstep(0.18, 0.92, height);
  if (rim_light > 0.0) {
    float band = 1.0 - smoothstep(0.0, 0.0048, -distance);
    float crown = 0.72 + 0.28 * (1.0 - nx);
    base = mix(base, vec3(0.92, 0.98, 1.0), band * upper * crown * rim_light);
  }
  float rim = smoothstep(-border_width - edge, -border_width + edge, distance);
  float border = border_width > 0.0 ? rim * border_color.a : 0.0;
  vec3 edge_rgb = rim_light > 0.0
                      ? mix(border_color.rgb, vec3(0.92, 0.99, 0.98), upper * rim_light * 0.65)
                      : border_color.rgb;
  ALBEDO = mix(base, edge_rgb, border);
  ALPHA = surface_color.a * picture_alpha * (1.0 - smoothstep(-edge, edge, distance));
}
