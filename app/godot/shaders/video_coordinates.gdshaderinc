uniform float focus_scale = 1.0;
uniform vec3 focus_offset = vec3(0.0);
uniform vec3 stereo_size_offset = vec3(0.0);
uniform vec3 focus_centre = vec3(0.0);
uniform mat4 surface_transform = mat4(1.0);
uniform bool stereo_sbs = false; // two views: side by side, or above each other with top_bottom
uniform bool top_bottom = false;
uniform bool stereo_half = false;
// Lens field of view of fisheye sources (180, 190, 200, 220...).
uniform float fisheye_fov = 180.0;
uniform bool swap_eyes = false;
uniform int viewing_eye = 0;            // 0 stereo, 1 logical left, 2 logical right (after swap)
uniform vec2 stereo_offset = vec2(0.0); // total displacement in displayed per-eye UV
uniform int rotation_degrees = 0;
// 0 flat, 1 half-equirect 180, 2 equidistant fisheye 180.
uniform int video_geometry = 0;
uniform vec2 source_size = vec2(1920.0, 1080.0);
uniform vec2 packed_size = vec2(768.0, 432.0);
uniform bool packed_color = false;
varying flat int eye_index;
varying vec3 media_direction;

uniform vec2 mirror_axes = vec2(0.0);
uniform vec4 video_trim = vec4(0.0);
// Camera position relative to sphere centre, in mesh-local units.
uniform vec3 viewer_seat = vec3(0.0);

// Stereo size is relative to the current focus radius. Keep the physical
// focus offset independent of scale and of logical eye order.
vec3 focused_vertex(vec3 point) {
  vec3 shift = focus_offset + stereo_size_offset * focus_scale;
  return point * focus_scale + focus_centre + (eye_index == 0 ? -shift : shift);
}

bool near_side(vec3 p) {
  return video_geometry != 0 && dot(p, viewer_seat) > dot(p, p);
}

int mirror_view() {
  return video_geometry != 0 && mirror_axes.x > 0.5 ? 1 - eye_index : eye_index;
}

int source_eye() {
  if (!stereo_sbs) {
    return 0;
  }
  int view = viewing_eye == 0 ? mirror_view() : viewing_eye - 1;
  return swap_eyes ? 1 - view : view;
}

vec2 aligned_eye_uv(vec2 uv) {
  uv = video_trim.xy + uv * (vec2(1.0) - video_trim.xy - video_trim.zw);
  uv = mix(uv, vec2(1.0) - uv, mirror_axes);
  if (!stereo_sbs || viewing_eye != 0) {
    return uv;
  }
  vec2 p = uv + (mirror_view() == 0 ? -0.5 : 0.5) * stereo_offset;
  // Longitude wraps within this eye, never into the other half of a packed
  // frame.
  if (video_geometry == 3 && stereo_offset.x != 0.0) {
    p.x = fract(p.x);
  }
  return p;
}

bool outside_alignment(vec2 p) {
  vec2 lo = mix(video_trim.xy, video_trim.zw, mirror_axes);
  vec2 hi = vec2(1.0) - mix(video_trim.zw, video_trim.xy, mirror_axes);
  return stereo_sbs && viewing_eye == 0 && any(notEqual(stereo_offset, vec2(0.0))) &&
         (any(lessThan(p, lo)) || any(greaterThan(p, hi)));
}

// One view's size in source pixels.
vec2 view_size() {
  return vec2(source_size.x * (stereo_sbs && !top_bottom ? 0.5 : 1.0),
              source_size.y * (stereo_sbs && top_bottom ? 0.5 : 1.0));
}

// Fisheye directions beyond the lens circle have no picture.
bool outside_lens(vec3 direction) {
  return video_geometry == 2 &&
         acos(clamp(-normalize(direction).z, -1.0, 1.0)) > radians(fisheye_fov * 0.5);
}

vec2 eye_uv(vec2 planar_uv, vec3 direction) {
  if (video_geometry == 0) {
    return planar_uv;
  }
  vec3 d = normalize(direction);
  if (video_geometry == 3) {
    // Full equirectangular 360: longitude 0 (looking along -Z) is the centre
    // column.
    return vec2(atan(d.x, -d.z) / (2.0 * PI) + 0.5, 0.5 - asin(clamp(d.y, -1.0, 1.0)) / PI);
  }
  if (video_geometry == 1) {
    return vec2(atan(d.x, -d.z) / PI + 0.5, 0.5 - asin(clamp(d.y, -1.0, 1.0)) / PI);
  }
  float transverse = length(d.xy);
  float radial = acos(clamp(-d.z, -1.0, 1.0)) / radians(fisheye_fov * 0.5);
  vec2 axis = transverse > 0.000001 ? vec2(d.x, -d.y) / transverse : vec2(0.0);
  vec2 eye_size = view_size();
  // An anamorphic lens occupies the whole eye rectangle (an ellipse in encoded
  // pixels). Padded, full-resolution circles retain their pixel-circle mapping.
  if (stereo_sbs && stereo_half) {
    return vec2(0.5) + 0.5 * radial * axis;
  }
  return vec2(0.5) + 0.5 * radial * axis * min(eye_size.x, eye_size.y) / eye_size;
}

vec2 color_uv(vec2 per_eye_uv) {
  vec2 eye_size = view_size();
  vec2 uv = clamp(per_eye_uv, vec2(0.5) / eye_size, vec2(1.0) - vec2(0.5) / eye_size);
  if (rotation_degrees == 90) {
    uv = vec2(uv.y, 1.0 - uv.x);
  } else if (rotation_degrees == 180) {
    uv = vec2(1.0) - uv;
  } else if (rotation_degrees == 270) {
    uv = vec2(1.0 - uv.y, uv.x);
  }
  if (stereo_sbs) {
    int eye = source_eye();
    if (top_bottom) {
      uv.y = uv.y * 0.5 + float(eye) * 0.5;
    } else {
      uv.x = uv.x * 0.5 + float(eye) * 0.5;
    }
  }
  return uv;
}

vec2 oes_uv(vec2 top_left_uv) {
  return (surface_transform * vec4(top_left_uv.x, 1.0 - top_left_uv.y, 0.0, 1.0)).xy;
}

bool reserved_color(vec2 full_uv) {
  vec2 p = full_uv * source_size;
  float half_w = packed_size.x * 0.5;
  float quarter_w = packed_size.x * 0.25;
  float half_h = packed_size.y * 0.5;
  bool edge_row = p.y < half_h || p.y >= source_size.y - half_h;
  float center_x = source_size.x * 0.5 - half_w * 0.5;
  bool edge_column = p.x < quarter_w || p.x >= source_size.x - quarter_w ||
                     (p.x >= center_x && p.x < center_x + half_w);
  return edge_row && edge_column;
}
