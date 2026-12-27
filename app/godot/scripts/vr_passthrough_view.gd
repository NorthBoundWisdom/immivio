extends RefCounted
## The caller pauses the player and supplies an owned snapshot of the immersive frame.
## Do not retain a decoder texture or resume playback after a session change.
const RADIUS := 0.36
const DISTANCE := 2.0
const ROLL_SECONDS := 0.24
const GLOBE := preload("res://shaders/video_globe.gdshader")
var preview: MeshInstance3D
var session_id := 0
var was_playing := false
var roll := 0.0
var closing := false


func active() -> bool:
	return is_instance_valid(preview)


func held() -> bool:
	return active() and not closing and roll == 1.0


static func globe_mesh() -> SphereMesh:
	var mesh := SphereMesh.new()
	mesh.radius = RADIUS
	mesh.height = RADIUS * 2.0
	mesh.radial_segments = 96
	mesh.rings = 48
	return mesh


func begin(
	parent: Node3D,
	head: Transform3D,
	snapshot: Texture2D,
	session: int,
	playing: bool,
	mode: Dictionary
) -> bool:
	var projection := int(mode.get("geometry", 0))
	if (
		active()
		or not snapshot
		or not parent
		or session <= 0
		or projection not in [1, 2, 3]
		or mode.get("packed_alpha", false)
		or mode.get("chroma", false)
	):
		return false
	session_id = session
	was_playing = playing
	closing = false
	roll = 0
	var mat := ShaderMaterial.new()
	mat.shader = GLOBE
	mat.set_shader_parameter("video_geometry", projection)
	mat.set_shader_parameter("source_size", snapshot.get_size())
	mat.set_shader_parameter("color_texture", snapshot)
	for key in [
		"stereo_sbs",
		"top_bottom",
		"swap_eyes",
		"stereo_half",
		"fisheye_fov",
		"rotation_degrees",
		"mirror_axes",
		"crop_basis"
	]:
		if mode.has(key):
			mat.set_shader_parameter(key, mode[key])
	preview = MeshInstance3D.new()
	preview.mesh = globe_mesh()
	preview.material_override = mat
	preview.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(preview)
	preview.global_transform = head * Transform3D(Basis.IDENTITY, Vector3(0, 0.12, -DISTANCE))
	animate(0)
	return true


func request_exit() -> void:
	closing = true


## Returns true at the end of the closing animation.
func animate(delta: float) -> bool:
	if not active():
		return false
	roll = move_toward(roll, 0.0 if closing else 1.0, maxf(delta, 0) / ROLL_SECONDS)
	preview.scale = Vector3.ONE * maxf(0.001, smoothstep(0, 1, roll))
	return closing and roll == 0


## Return whether the caller should resume this session.
func finish(session: int) -> bool:
	var resume := active() and session == session_id and was_playing
	if active():
		preview.queue_free()
	preview = null
	session_id = 0
	was_playing = false
	return resume


## Orient the paused preview around the actual view, including a translated VR sphere.
static func view_basis(head: Transform3D, sphere: Transform3D, radius: float) -> Basis:
	var local := sphere.affine_inverse() * head
	var ray := -local.basis.z.normalized()
	var along := local.origin.dot(ray)
	var discriminant := along * along - local.origin.length_squared() + radius * radius
	if discriminant < 0:
		return local.basis.orthonormalized()
	var point := local.origin + ray * (-along + sqrt(discriminant))
	if point.is_zero_approx() or point.cross(local.basis.y).is_zero_approx():
		return local.basis.orthonormalized()
	return Basis.looking_at(point.normalized(), local.basis.y.normalized())
