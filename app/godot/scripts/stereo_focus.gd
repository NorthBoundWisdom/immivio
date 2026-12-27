extends RefCounted
## Focus uses a tiny rectified, current-view stereo sample. Matching runs on a worker.
const LIMITS := Vector2(0.3, 50.0)
const SIZE := Vector2i(192, 40)
const INTERVAL_MS := 200
const MAX_AGE_MS := 2500
const CAPTION_FADE_MS := 500
var distance := 0.0
var inverse := 0.0
var recent: Array[float] = []
var last_valid_ms := 0
var report := {}
var _cut_hold_until_ms := 0


func reset() -> void:
	distance = 0.0
	inverse = 0.0
	recent.clear()
	report.clear()
	_cut_hold_until_ms = 0
	last_valid_ms = 0


static func gaze(forward: Vector3) -> Vector2:
	var d := forward.normalized()
	return Vector2(atan2(d.x, -d.z), asin(clampf(d.y, -1.0, 1.0)))


static func measurable(angles: Vector2, geometry: int, fov: float) -> bool:
	if absf(angles.y) > deg_to_rad(60.0):
		return false
	if geometry == 3:
		return true
	if absf(angles.x) > deg_to_rad(73.0):
		return false
	return (
		geometry != 2
		or (
			acos(clampf(cos(angles.x) * cos(angles.y), -1.0, 1.0)) + deg_to_rad(16.0)
			< deg_to_rad(fov * 0.5)
		)
	)


static func inverse_distance(
	disparity: float, ipd: float, angles: Vector2, full_sphere: bool
) -> float:
	var across := 1.0 if full_sphere else maxf(cos(angles.x), 0.05)
	return clampf(
		disparity * cos(angles.y) / (maxf(ipd, 0.001) * across), 1.0 / LIMITS.y, 1.0 / LIMITS.x
	)


func observe(
	value: Dictionary,
	ipd: float,
	angles: Vector2,
	full_sphere: bool,
	alignment: float,
	now_ms: int,
	caption: bool = false
) -> void:
	var previous: PackedFloat32Array = report.get("luma", PackedFloat32Array())
	if caption and not value.get("valid", false) and not value.has("luma"):
		return
	report = value.duplicate(true)
	if caption and not previous.is_empty():
		var current: PackedFloat32Array = value.get("luma", PackedFloat32Array())
		if current.size() == previous.size():
			var change := 0.0
			for index in current.size():
				change += absf(previous[index] - current[index])
			if change / current.size() > 0.22:
				recent.clear()
				_cut_hold_until_ms = now_ms + 300
		if now_ms < _cut_hold_until_ms:
			return
	if not value.get("valid", false):
		return
	var disparity := deg_to_rad(float(value.degrees)) - alignment * (TAU if full_sphere else PI)
	# Divergent/zero matches have no finite near depth; preserve a safe far limit.
	var measured := inverse_distance(disparity, ipd, angles, full_sphere)
	if caption:
		# The caption shader applies angular parallax directly in longitude.
		measured = clampf(
			2.0 * tan(disparity * 0.5) / maxf(ipd, 0.001), 1.0 / LIMITS.y, 1.0 / LIMITS.x
		)
	recent.append(measured)
	if recent.size() > 3:
		recent.pop_front()
	var ordered := recent.duplicate()
	ordered.sort()
	inverse = float(ordered[ordered.size() / 2])
	last_valid_ms = now_ms


func settle(delta: float, now_ms: int, grace_ms: int = 0) -> void:
	if inverse <= 0:
		return
	if now_ms - last_valid_ms > MAX_AGE_MS + grace_ms:
		reset()
		return
	var current := 1.0 / distance if distance > 0 else inverse
	current = lerpf(current, inverse, 1.0 - exp(-maxf(delta, 0.0) / 0.4))
	distance = clampf(1.0 / maxf(current, 0.0001), LIMITS.x, LIMITS.y)


static func measure(image: Image, caption: bool = false) -> Dictionary:
	if image == null or image.is_empty() or image.get_size() != SIZE:
		return {"valid": false}
	var w := SIZE.x / 2
	var left := PackedFloat32Array()
	var right := PackedFloat32Array()
	left.resize(w * SIZE.y)
	right.resize(left.size())
	for y in SIZE.y:
		for x in w:
			left[y * w + x] = image.get_pixel(x, y).get_luminance()
			right[y * w + x] = image.get_pixel(x + w, y).get_luminance()
	if caption:
		# Vote across the caption strip so a small foreground object cannot pull
		# the entire caption close. Repeated patterns and flat blocks abstain.
		var votes: Array[float] = []
		for x in [18, 33, 48, 63, 78]:
			var block := _match(left, right, w, x - 7, x + 7, -10, 10)
			if block.valid:
				votes.append(block.degrees)
		# Coarse luminance changes detect cuts without retaining a decoded frame.
		var luma := PackedFloat32Array()
		for y in range(4, SIZE.y, 8):
			for x in range(8, w, 16):
				var sum := 0.0
				for row in range(y - 3, y + 4, 2):
					for col in range(x - 3, x + 4, 2):
						sum += left[row * w + col]
				luma.append(sum / 16.0)
		if votes.size() < 3:
			return {"valid": false, "luma": luma}
		votes.sort()
		var median: float = votes[votes.size() / 2]
		var agreeing := votes.filter(func(v): return absf(v - median) < 0.65)
		return {"valid": agreeing.size() >= 3, "degrees": median, "luma": luma}
	return _match(left, right, w, 25, 71, -13, 43)


static func _match(
	left: PackedFloat32Array,
	right: PackedFloat32Array,
	w: int,
	x_start: int,
	x_end: int,
	min_shift: int,
	max_shift: int
) -> Dictionary:
	var scores: Array[float] = []
	var best := -1.0
	var best_shift := 0
	# 29 degrees across 96 pixels, -4..13 degree disparities.
	for shift in range(min_shift, max_shift + 1):
		var sa := 0.0
		var sb := 0.0
		var aa := 0.0
		var bb := 0.0
		var ab := 0.0
		var count := 0.0
		var a_offset := roundi(shift * 0.5)
		var b_offset := a_offset - shift
		for y in range(4, SIZE.y - 4, 2):
			for x in range(x_start, x_end, 2):
				var a := left[y * w + x + a_offset]
				var b := right[y * w + x + b_offset]
				sa += a
				sb += b
				aa += a * a
				bb += b * b
				ab += a * b
				count += 1
		var va := aa - sa * sa / count
		var vb := bb - sb * sb / count
		var score := (
			(ab - sa * sb / count) / sqrt(va * vb) if minf(va, vb) / count > 0.00025 else -1.0
		)
		scores.append(score)
		if score > best:
			best = score
			best_shift = shift
	var second := -1.0
	for i in scores.size():
		if absi(i + min_shift - best_shift) > 3:
			second = maxf(second, scores[i])
	return {
		"valid":
		best >= 0.65 and best - second > 0.05 and best_shift > min_shift and best_shift < max_shift,
		"degrees": float(best_shift) * 29.0 / w,
		"peak": best,
		"runner_up": second
	}


class Probe:
	extends RefCounted

	## Saved vertical alignment is percent per eye. The shader applies half to each
	## rectified patch in opposite directions, before rotation, swapping and packing.
	static func probe_parameters(values: Dictionary) -> Dictionary:
		var params := values.duplicate()
		var vertical := float(values.get("stereo_vertical", 0))
		params.stereo_vertical = clampf(vertical, -5, 5) if is_finite(vertical) else 0.0
		return params

	var viewport: SubViewport
	var material: ShaderMaterial
	var token := 0
	var epoch := 0
	var platform: Object

	func cancel() -> void:
		epoch += 1
		if token > 0 and platform:
			platform.cancel_focus_readback(token)
		token = 0
		if is_instance_valid(viewport):
			viewport.queue_free()
		viewport = null
		material = null

	func capture(parent: Node, color: RID, values: Dictionary, native: Object = null) -> Image:
		var generation := epoch
		platform = native
		if not is_instance_valid(viewport):
			viewport = SubViewport.new()
			viewport.size = Vector2i(192, 40)
			viewport.own_world_3d = true
			viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
			var camera := Camera3D.new()
			camera.projection = Camera3D.PROJECTION_ORTHOGONAL
			camera.size = 1.0
			camera.position.z = 1.0
			viewport.add_child(camera)
			var quad := MeshInstance3D.new()
			quad.mesh = QuadMesh.new()
			quad.mesh.size = Vector2(192.0 / 40, 1.0)
			material = ShaderMaterial.new()
			quad.material_override = material
			viewport.add_child(quad)
			parent.add_child(viewport)
		# stereo_vertical is the saved percentage, before packing and rotation.
		values = probe_parameters(values)
		material.shader = (
			preload("res://shaders/video_focus_probe.gdshader")
			if values.stereo_vertical != 0.0
			else preload("res://shaders/stereo_focus_probe.gdshader")
		)
		for key in values:
			material.set_shader_parameter(key, values[key])
		RenderingServer.material_set_param(material.get_rid(), "color_texture", color)
		viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
		await RenderingServer.frame_post_draw
		await RenderingServer.frame_post_draw
		if generation != epoch or not is_instance_valid(viewport):
			return null
		var image: Image
		if native == null:
			# Desktop GPU fixtures only. Android playback never uses synchronous get_image.
			image = viewport.get_texture().get_image()
		elif preload("res://scripts/platform_methods.gd").supports(
			native, "request_focus_readback"
		):
			token = native.request_focus_readback(
				RenderingServer.texture_get_native_handle(viewport.get_texture().get_rid()), 192, 40
			)
			var started := Time.get_ticks_msec()
			while token > 0 and generation == epoch and Time.get_ticks_msec() - started <= 200:
				var bytes: PackedByteArray = native.poll_focus_readback(token)
				if bytes.size() == 192 * 40 * 4:
					image = Image.create_from_data(192, 40, false, Image.FORMAT_RGBA8, bytes)
					break
				if not is_instance_valid(parent) or not parent.is_inside_tree():
					break
				await parent.get_tree().process_frame
			if token > 0:
				native.cancel_focus_readback(token)
			token = 0
		if generation == epoch and material:
			RenderingServer.material_set_param(material.get_rid(), "color_texture", null)
		return image


static func capture(parent: Node, color: RID, values: Dictionary) -> Image:
	var probe := Probe.new()
	var image: Image = await probe.capture(parent, color, values)
	probe.cancel()
	return image
