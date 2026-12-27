extends RefCounted
## Display-only selection and alignment. Offsets are total inter-eye displacement,
## in percent of one displayed eye's width/height; neither decoding nor XR IPD changes.
const Geometry := preload("res://scripts/video_geometry.gd")
const FIELDS := ["viewing_eye", "stereo_horizontal", "stereo_vertical", "stereo_size"]
## Signed steps of one thousandth of the current sphere radius per eye.
const SIZE := Vector3(-50, 50, 1)
const SIZE_STEP := 0.001
const VERTICAL_STEP := 0.05
const LIMIT := 5.0
const HORIZONTAL := Vector2(-10.0, 10.0)
const STEP := 0.05
const MODES := ["Both eyes", "Left eye", "Right eye"]


static func supports_size(geometry: int) -> bool:
	return geometry == Geometry.Geometry.HALF_EQUIRECT or geometry == Geometry.Geometry.FISHEYE


static func valid(value: Dictionary) -> bool:
	if value.has("stereo_size"):
		var size: Variant = value.stereo_size
		if (
			not (size is int or size is float)
			or not is_finite(float(size))
			or size < SIZE.x
			or size > SIZE.y
			or size != roundf(size)
		):
			return false
	if value.has("viewing_eye"):
		var eye: Variant = value.viewing_eye
		if (
			not (eye is int or eye is float)
			or not is_finite(float(eye))
			or float(eye) not in [0.0, 1.0, 2.0]
		):
			return false
	for key in ["stereo_horizontal", "stereo_vertical"]:
		if not value.has(key):
			continue
		var offset: Variant = value[key]
		if (
			not (offset is int or offset is float)
			or not is_finite(float(offset))
			or (
				absf(float(offset))
				> (
					10.0
					if key == "stereo_horizontal" and int(value.get("geometry", 0)) != 0
					else LIMIT
				)
			)
		):
			return false
	return true


## Panel-local displacement before focus scaling, measured along the physical eye axis.
static func size_offset(settings: Dictionary, radius: float, across := Vector3.RIGHT) -> Vector3:
	if (
		not supports_size(int(settings.get("geometry", 0)))
		or not settings.get("stereo_sbs", false)
		or int(settings.get("viewing_eye", 0)) != 0
		or settings.get("space_lock", false)
	):
		return Vector3.ZERO
	return (
		across.normalized()
		* clampi(int(settings.get("stereo_size", 0)), -50, 50)
		* SIZE_STEP
		* radius
	)


static func apply_size(
	material: ShaderMaterial, settings: Dictionary, radius: float, across := Vector3.RIGHT
) -> void:
	material.set_shader_parameter("stereo_size_offset", size_offset(settings, radius, across))
