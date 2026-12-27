extends RefCounted
## Pure geometry/eligibility; no frame or decoder ownership lives here.
const Geometry := preload("res://scripts/video_geometry.gd")
const STRIDE := 28
const SOURCE_ALPHA := 1
const UNPREMULTIPLIED := 2
const MASK_WRITE := 4
const MASKED := 8
const NORMAL_SHARPENING := 4
const QUALITY_SHARPENING := 8


static func options(
	grade: RefCounted, sharpness: float, sampling: int, capabilities: Dictionary, blend := 0
) -> Dictionary:
	var terms := {"scale": Vector3.ONE, "bias": Vector3.ZERO}
	if grade and grade.preset != "Original":
		if not capabilities.get("color", false):
			return {}
		terms = grade.layer_terms()
		if terms.is_empty():
			return {}
	var filters := 0
	if capabilities.get("filters", false):
		filters = clampi(sampling, 0, 2)
		if sharpness > 0:
			filters |= QUALITY_SHARPENING if sharpness >= 0.4 else NORMAL_SHARPENING
	elif sharpness > 0:
		return {}
	if (
		blend
		not in [0, SOURCE_ALPHA, SOURCE_ALPHA | UNPREMULTIPLIED, SOURCE_ALPHA | MASK_WRITE, MASKED]
	):
		return {}
	if blend != 0 and not capabilities.get("alpha", false):
		return {}
	return {"filters": filters, "scale": terms.scale, "bias": terms.bias, "blend": blend}


static func surface_flip(runtime: String, pico: bool, system: String = "") -> bool:
	var name := runtime.to_lower()
	if name.begins_with("oculus") or name.begins_with("meta"):
		return true
	if (
		pico
		or name.contains("pico")
		or name.begins_with("pxr")
		or system.to_lower().contains("pico")
	):
		return false
	return true


static func compatible(video: Object, capabilities: Dictionary = {}) -> String:
	var reason := geometry_reason(video)
	if (
		reason.is_empty()
		and options(video.color_grade, video.sharpness, 0, capabilities).is_empty()
	):
		return "picture settings need shader"
	return reason


static func geometry_reason(video: Object) -> String:
	if video.get("space_lock") and video.space_lock.enabled:
		return "space lock needs shader"
	if video.get("black_bars") and video.geometry == 0 and video.black_bars.wants_sample():
		return "automatic crop needs shader"
	# Packed alpha can only be sampled in the full-SBS fisheye layout. A force
	# request can remain pending in VR180 without replacing the decoder Surface.
	if (
		(video.packed_file or video.packed_alpha)
		and Geometry.packed_alpha_layout_supported(
			video.geometry, video.stereo_sbs, video.top_bottom, video.stereo_half
		)
	):
		return "packed alpha needs shader"
	if video.material:
		var shift: Variant = video.material.get_shader_parameter("stereo_size_offset")
		if shift is Vector3 and shift != Vector3.ZERO:
			return "stereo size needs shader"
		var mirror: Variant = video.material.get_shader_parameter("mirror_axes")
		var trim: Variant = video.material.get_shader_parameter("video_trim")
		if (
			(mirror is Vector2 and mirror != Vector2.ZERO)
			or (trim is Vector4 and trim != Vector4.ZERO)
		):
			return "mirror or trim needs shader"
	if video.stereo_focus_active() or video.caption_depth_active():
		return "stereo focus needs shader"
	if video.stereo_alignment_active():
		return "stereo alignment needs shader"
	if (
		int(video.media.last_pair.get("rotation_degrees", 0)) != 0
		or int(video.media.format.get("unapplied_rotation_degrees", 0)) != 0
		or int(video.media.format.get("source_rotation_degrees", 0)) != 0
	):
		return "source rotation needs shader"
	return ""


static func fisheye_span(degrees: float) -> Vector2:
	var horizontal := deg_to_rad(clampf(degrees, 90, 360))
	return Vector2(TAU if degrees > 180.0 else horizontal, minf(horizontal, PI))


static func picture_size(
	source: Vector2i, geometry: int, fov: float, stereo: bool, stacked: bool, limit: Vector2i
) -> Vector2i:
	if source.x <= 0 or source.y <= 0 or limit.x <= 0 or limit.y <= 0:
		return Vector2i.ZERO
	var result := Vector2(source)
	if geometry == 2:
		var eye := (
			Vector2(source)
			/ (Vector2(1, 2) if stereo and stacked else Vector2(2, 1) if stereo else Vector2.ONE)
		)
		var density := minf(24.0, minf(eye.x, eye.y) / fov)
		var span := fisheye_span(fov)
		result = Vector2(rad_to_deg(span.x), rad_to_deg(span.y)) * density
		result *= Vector2(1, 2) if stereo and stacked else Vector2(2, 1) if stereo else Vector2.ONE
	var ratio := minf(
		1.0, minf(float(mini(limit.x, 8192)) / result.x, float(mini(limit.y, 8192)) / result.y)
	)
	ratio = minf(ratio, sqrt(35389440.0 / (result.x * result.y)))
	return Vector2i(maxi(2, floori(result.x * ratio) & ~1), maxi(2, floori(result.y * ratio) & ~1))


static func layers(
	geometry: Dictionary,
	origin: Transform3D,
	projection: int,
	fov: float,
	stereo: bool,
	stacked: bool,
	swap: bool,
	viewing: int,
	image: Vector2i,
	source: int,
	flip: int,
	look: Dictionary = {}
) -> PackedFloat32Array:
	var result := PackedFloat32Array()
	if image.x <= 0 or image.y <= 0 or not geometry.get("pose") is Transform3D:
		return result
	var pose: Transform3D = origin.affine_inverse() * geometry.pose
	var scale := pose.basis.get_scale()
	if (
		pose.basis.determinant() <= 0
		or not is_equal_approx(scale.x, scale.y)
		or not is_equal_approx(scale.x, scale.z)
	):
		return result
	pose.basis = pose.basis.orthonormalized()
	var shape := PackedFloat32Array()
	var kind := 0
	if projection == 0:
		var size: Vector2 = geometry.size * Vector2(scale.x, scale.y)
		var radius: float = float(geometry.radius) * scale.x
		if radius > 0:
			kind = 1
			pose.origin += pose.basis.z * radius
			shape = PackedFloat32Array([radius, size.x / radius, size.x / size.y, 0])
		else:
			shape = PackedFloat32Array([size.x, size.y, 0, 0])
	else:
		kind = 2
		var span := (
			fisheye_span(fov) if projection == 2 else Vector2(TAU if projection == 3 else PI, PI)
		)
		shape = PackedFloat32Array(
			[geometry.sphere_radius * scale.x, span.x, span.y * 0.5, -span.y * 0.5]
		)
	var q := pose.basis.get_rotation_quaternion()
	for physical in [0] if not stereo or viewing != 0 else [1, 2]:
		var rect := Rect2i(Vector2i.ZERO, image)
		if stereo:
			var eye: int = physical - 1 if viewing == 0 else viewing - 1
			if swap:
				eye = 1 - eye
			rect = (
				Rect2i(0, eye * image.y / 2, image.x, image.y / 2)
				if stacked
				else Rect2i(eye * image.x / 2, 0, image.x / 2, image.y)
			)
		var values := PackedFloat32Array(
			[
				kind,
				physical,
				pose.origin.x,
				pose.origin.y,
				pose.origin.z,
				q.x,
				q.y,
				q.z,
				q.w,
				rect.position.x,
				rect.position.y,
				rect.size.x,
				rect.size.y
			]
		)
		values.append_array(shape)
		values.resize(STRIDE)
		values[17] = flip
		values[19] = source
		values[18] = look.get("filters", 0)
		var gain: Vector3 = look.get("scale", Vector3.ONE)
		var bias: Vector3 = look.get("bias", Vector3.ZERO)
		for channel in 3:
			values[20 + channel] = gain[channel]
			values[23 + channel] = bias[channel]
		values[27] = look.get("blend", 0)
		result.append_array(values)
	return result
