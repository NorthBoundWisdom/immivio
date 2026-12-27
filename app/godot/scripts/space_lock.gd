extends RefCounted
## Keep world pose until explicit recenter. Translation parallax assumes a single depth.
const DEFAULT_RADIUS := 1.0
const MIN_RADIUS := 0.3
const MAX_RADIUS := 3.0
var enabled := false
var anchor: Variant = null  # world position of the sphere's centre, or null until captured
var radius := DEFAULT_RADIUS:
	set(value):
		radius = clamp_radius(value)
var orientation := Basis.IDENTITY


static func clamp_radius(metres: float) -> float:
	if not is_finite(metres) or metres <= 0.0:
		return DEFAULT_RADIUS
	return clampf(metres, MIN_RADIUS, MAX_RADIUS)


func capture(head: Vector3) -> void:
	enabled = true
	anchor = head


func release() -> void:
	enabled = false
	anchor = null


## The sphere's centre for this head position.
func centre(head: Vector3) -> Vector3:
	if not enabled:
		return head
	if anchor == null:
		anchor = head
	return anchor


func lock(pose: Transform3D, metres: float = DEFAULT_RADIUS) -> void:
	radius = metres
	orientation = pose.basis.orthonormalized()
	capture(pose.origin)


## Apply to a sphere mesh with the given local radius. The caller keeps the saved unlocked pose.
func transform(unlocked: Transform3D, mesh_radius: float = 50.0) -> Transform3D:
	if not enabled or anchor == null or mesh_radius <= 0.0:
		return unlocked
	return Transform3D(orientation.scaled(Vector3.ONE * radius / mesh_radius), anchor)
