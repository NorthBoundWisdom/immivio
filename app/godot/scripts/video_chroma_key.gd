extends RefCounted
## Owns keying preferences and an optional eye material. Decoder textures remain borrowed.
const Memory := preload("res://scripts/file_chroma_key_memory.gd")
const SHADER := preload("res://shaders/video_chroma.gdshader")
var material: ShaderMaterial
var packed_alpha := false
var requested := false
var active := false
var preset := Memory.DEFAULT_PRESET
var similarity := Memory.DEFAULT_SIMILARITY
var smoothness := Memory.DEFAULT_SMOOTHNESS
var despill := Memory.DEFAULT_DESPILL

var bound_uri := ""
var bound_session_id := 0
var dirty_preview := false
var user_changed := false
## The colour and values last set by the user: where a film without its own starts.
var start := {}


func wanted() -> bool:
	return requested


func is_active() -> bool:
	return requested and active


func preset_index() -> int:
	return 1 if preset == "blue" else 0


func snapshot() -> Dictionary:
	return {
		"preset": preset,
		"similarity": similarity,
		"smoothness": smoothness,
		"despill": despill,
	}


func reset_parameters() -> void:
	var from: Dictionary = start if not start.is_empty() else Memory.defaults()
	preset = from.preset
	similarity = from.similarity
	smoothness = from.smoothness
	despill = from.despill


## True when that is news to keep.
func keep_start() -> bool:
	var now := snapshot()
	if now == start:
		return false
	start = now
	return true


func apply_saved(entry: Dictionary) -> void:
	var value := Memory.clean(entry)
	requested = not value.is_empty()
	active = false
	if not requested:
		reset_parameters()
		return
	preset = value.preset
	similarity = value.similarity
	smoothness = value.smoothness
	despill = value.despill


func bind_session(uri: String, session_id: int) -> void:
	bound_uri = uri
	bound_session_id = session_id
	active = false


func accepts_frame(uri: String, session_id: int) -> bool:
	return (
		requested
		and not uri.is_empty()
		and uri == bound_uri
		and session_id > 0
		and session_id == bound_session_id
	)


func set_preset(value: String) -> bool:
	if not value in Memory.PRESETS:
		return false
	if preset == value:
		return false
	preset = value
	user_changed = true
	return true


func set_parameter(key: String, value: float) -> bool:
	if not is_finite(value):
		return false
	var limits: Vector2
	match key:
		"chroma_similarity", "similarity":
			limits = Memory.SIMILARITY_LIMITS
			var clamped := clampf(snappedf(value, 0.005), limits.x, limits.y)
			if is_equal_approx(similarity, clamped):
				return false
			similarity = clamped
		"chroma_smoothness", "smoothness":
			limits = Memory.SMOOTHNESS_LIMITS
			var clamped := clampf(snappedf(value, 0.005), limits.x, limits.y)
			if is_equal_approx(smoothness, clamped):
				return false
			smoothness = clamped
		"chroma_despill", "despill":
			limits = Memory.DESPILL_LIMITS
			var clamped := clampf(snappedf(value, 0.005), limits.x, limits.y)
			if is_equal_approx(despill, clamped):
				return false
			despill = clamped
		_:
			return false
	dirty_preview = true
	user_changed = true
	return true


func layer_params(
	fisheye: bool,
	layout: int,
	half_eyes: bool,
	fov: float,
	span: Vector2,
	source_size: Vector2i,
	uv_scale: Vector2
) -> PackedFloat32Array:
	return PackedFloat32Array(
		[
			1.0 if fisheye else 0.0,
			float(layout),
			1.0 if half_eyes else 0.0,
			fov,
			span.x,
			span.y,
			float(source_size.x),
			float(source_size.y),
			uv_scale.x,
			uv_scale.y,
			float(preset_index()),
			similarity,
			smoothness,
			despill,
		]
	)


func apply_uniforms(target: ShaderMaterial) -> void:
	if not target:
		return
	target.set_shader_parameter("chroma_preset", preset_index())
	target.set_shader_parameter("chroma_similarity", similarity)
	target.set_shader_parameter("chroma_smoothness", smoothness)
	target.set_shader_parameter("chroma_despill", despill)


## Only explicit edits seed another file. Reuse never enables keying by itself.
func open_file(
	memory: Memory,
	uri: String,
	session: int,
	packed: bool,
	reuse := true,
	settings: ConfigFile = null
) -> void:
	bind_session(uri, session)
	packed_alpha = packed
	if settings:
		start = Memory.clean(settings.get_value("video", "last_chroma_key", {}))
	var previous := start
	if not reuse:
		start = {}
	apply_saved({} if packed else memory.lookup(uri))
	start = previous
	user_changed = false
	dirty_preview = false


func set_enabled(value: bool, packed: bool = packed_alpha) -> bool:
	packed_alpha = packed
	requested = value and not packed
	if not requested:
		active = false
	return requested == value


func commit(memory: Memory, settings: ConfigFile = null) -> bool:
	if packed_alpha or bound_uri.is_empty() or bound_session_id <= 0:
		return false
	var ok := memory.remember(bound_uri, snapshot()) if requested else memory.forget(bound_uri)
	if not ok or not memory.save():
		return false
	if user_changed:
		keep_start()
		if settings:
			settings.set_value("video", "last_chroma_key", start.duplicate())
	user_changed = false
	dirty_preview = false
	return true


func create_standalone_material() -> ShaderMaterial:
	var target := ShaderMaterial.new()
	target.shader = SHADER
	apply_uniforms(target)
	return target


## Attach only while the owner holds the pair lease. Detach before unbinding that lease.
func sync_eye_buffer(
	panel: MeshInstance3D, base: ShaderMaterial, texture: RID, packed: bool, uv_scale := Vector2.ONE
) -> bool:
	if (
		not requested
		or packed
		or not texture.is_valid()
		or not panel
		or not base
		or not base.shader
	):
		detach_eye_buffer(panel, base)
		return false
	if not material:
		material = create_standalone_material()
	for uniform in base.shader.get_shader_uniform_list():
		var key := str(uniform.name)
		if key not in ["color_texture", "alpha_texture"]:
			material.set_shader_parameter(key, base.get_shader_parameter(key))
	apply_uniforms(material)
	material.set_shader_parameter("color_uv_scale", uv_scale)
	RenderingServer.material_set_param(material.get_rid(), "color_texture", texture)
	panel.material_override = material
	active = true
	return true


func detach_eye_buffer(panel: MeshInstance3D, base: ShaderMaterial) -> void:
	if material:
		if panel and panel.material_override == material:
			panel.material_override = base
		RenderingServer.material_set_param(material.get_rid(), "color_texture", null)
	active = false
