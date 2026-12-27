extends Node
## Live soft-caption patch, composed in the video's spherical coordinates like tool_subembed.
## Only cue changes redraw the canvas. Distance/pose changes update shader parameters.
const PATCH_SIZE := 700
const PROJECTION_RADIUS := 50.0
const SubtitleDepth := preload("res://scripts/subtitle_depth.gd")
var plane_pose := Transform3D.IDENTITY
var fade: ColorRect
var _opacity := 1.0
var viewport: SubViewport
var label: Label
var backdrop := false
var plate := ColorRect.new()
var _outline := 8
var _text := ""
var _vertical := false
var _size := 1.0
var _ink := Color.WHITE
var _edge := Color.BLACK
var vertical_text: Control
const VerticalText := preload("res://scripts/vertical_subtitle_text.gd")


func _ready() -> void:
	viewport = SubViewport.new()
	viewport.size = Vector2i(PATCH_SIZE, PATCH_SIZE)
	viewport.transparent_bg = true
	viewport.world_2d = World2D.new()
	viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	add_child(viewport)
	plate.color = preload("res://scripts/subtitle_style.gd").BACKDROP_COLOR
	plate.visible = false
	viewport.add_child(plate)
	label = Label.new()
	label.position = Vector2(40, 40)
	label.size = Vector2(PATCH_SIZE - 80, PATCH_SIZE - 80)
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.add_theme_font_size_override("font_size", 40)
	label.add_theme_constant_override("outline_size", 8)
	label.add_theme_color_override("font_color", Color.WHITE)
	label.add_theme_color_override("font_outline_color", Color.BLACK)
	viewport.add_child(label)
	vertical_text = VerticalText.new()
	vertical_text.size = Vector2(PATCH_SIZE, PATCH_SIZE)
	vertical_text.visible = false
	viewport.add_child(vertical_text)
	fade = preload("res://scripts/subtitle_canvas_fade.gd").new()
	viewport.add_child(fade)


func clear(target: ShaderMaterial) -> void:
	if target:
		target.set_shader_parameter("subtitle_enabled", false)


func update_patch(
	caption: Label3D,
	target: ShaderMaterial,
	anchor: Basis,
	distance: float,
	ipd: float,
	vertical: bool = false,
	text_size: float = 1.0,
	surface_pose := Transform3D.IDENTITY,
	viewer_position := Vector3.ZERO,
	world_scale := 1.0
) -> void:
	if not viewport or not caption.visible or caption.text.is_empty():
		clear(target)
		return
	if (
		plate.visible != backdrop
		or _outline != caption.outline_size
		or _text != caption.text
		or not is_equal_approx(_opacity, caption.modulate.a)
		or _vertical != vertical
		or not is_equal_approx(_size, text_size)
		or _ink != Color(caption.modulate, 1.0)
		or _edge != Color(caption.outline_modulate, 1.0)
	):
		_opacity = caption.modulate.a
		_outline = caption.outline_size
		fade.set_opacity(_opacity)
		label.text = ""
		if label.has_theme_constant_override("line_spacing"):
			label.remove_theme_constant_override("line_spacing")
		label.size = Vector2(PATCH_SIZE - 80, PATCH_SIZE - 80)
		_ink = Color(caption.modulate, 1.0)
		_edge = Color(caption.outline_modulate, 1.0)
		label.add_theme_color_override("font_color", _ink)
		label.add_theme_color_override("font_outline_color", _edge)
		vertical_text.ink = _ink
		vertical_text.edge = _edge
		_size = text_size
		label.add_theme_font_size_override("font_size", roundi(40 * _size))
		label.add_theme_constant_override("outline_size", maxi(2, roundi(8 * _size)))
		_text = caption.text
		_vertical = vertical
		label.visible = not vertical
		vertical_text.visible = vertical
		if vertical:
			vertical_text.set_text(_text, preload("res://scripts/ray_menu.gd").ui_font(), _size)
		else:
			label.text = _text
			var available := Vector2(PATCH_SIZE - 80, PATCH_SIZE - 80)
			var pixels := roundi(40 * _size)
			label.scale = Vector2.ONE
			label.position = Vector2(40, 40)
			while true:
				label.add_theme_font_size_override("font_size", pixels)
				label.add_theme_constant_override(
					"outline_size", maxi(2, roundi(pixels * _outline / maxf(1, 40 * _size)))
				)
				label.size = available
				# Measure Label's real smart wrapping and theme line spacing. Font's
				# default word-only breaks underestimate long unbroken translations.
				var needed := (
					label.get_minimum_size().y + 2 * label.get_theme_constant("outline_size")
				)
				if needed <= available.y or pixels <= 1:
					break
				pixels = maxi(1, mini(pixels - 1, floori(pixels * sqrt(available.y / needed))))
			if label.get_minimum_size().y > available.y and label.get_line_count() > 1:
				var excess := ceili(
					(label.get_minimum_size().y - available.y + 4) / (label.get_line_count() - 1)
				)
				label.add_theme_constant_override(
					"line_spacing", label.get_theme_constant("line_spacing") - excess
				)
			label.size = Vector2(available.x, maxf(available.y, label.get_minimum_size().y))
			var fit := minf(
				1.0, available.y / (label.size.y + 2 * label.get_theme_constant("outline_size"))
			)
			label.scale = Vector2.ONE * fit
			label.position = (Vector2(PATCH_SIZE, PATCH_SIZE) - label.size * fit) / 2

		plate.visible = backdrop
		var band := minf(
			PATCH_SIZE - 16, maxf(68 * _size, label.get_minimum_size().y * label.scale.y + 32)
		)
		plate.size = Vector2(band, PATCH_SIZE - 60) if vertical else Vector2(PATCH_SIZE - 60, band)
		plate.position = (Vector2.ONE * PATCH_SIZE - plate.size) * 0.5
		viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
	plane_pose = projection_plane(surface_pose, anchor, distance, viewer_position, world_scale)
	target.set_shader_parameter("subtitle_world_to_patch", plane_pose.affine_inverse())
	target.set_shader_parameter("subtitle_texture", viewport.get_texture())
	target.set_shader_parameter("subtitle_enabled", true)
	target.set_shader_parameter("subtitle_anchor_inverse", anchor.transposed())
	# Retain the angular measurement for diagnostics and existing render probes.
	target.set_shader_parameter("subtitle_parallax", 2.0 * atan(ipd / (2.0 * distance)))


static func projection_plane(
	surface_pose: Transform3D,
	anchor: Basis,
	distance: float,
	viewer_position: Vector3,
	world_scale: float = 1.0
) -> Transform3D:
	# Move the reference plane along its central viewing ray: preserve its video position,
	# orientation and angular size through zoom, while giving it an actual distance in metres.
	# Viewer orientation is deliberately absent; turning the head never moves the anchor.
	var reference_basis := surface_pose.basis * anchor
	var reference_center := (
		surface_pose.origin + reference_basis * Vector3.FORWARD * PROJECTION_RADIUS
	)
	var offset := reference_center - viewer_position
	var scale := (
		SubtitleDepth.distance(distance) * maxf(world_scale, 0.0001) / maxf(offset.length(), 0.0001)
	)
	return Transform3D(
		reference_basis.scaled(Vector3.ONE * PROJECTION_RADIUS * scale),
		viewer_position + offset * scale
	)


## The vector from the displayed left eye to the right, including head yaw and roll.
static func runtime_eye_vector(origin := Transform3D.IDENTITY) -> Vector3:
	var xr := XRServer.primary_interface
	if xr and xr.is_initialized() and xr.get_view_count() == 2:
		var left := xr.get_transform_for_view(0, origin)
		var right := xr.get_transform_for_view(1, origin)
		return right.origin - left.origin
	return Vector3.ZERO


static func runtime_ipd() -> float:
	var eyes := runtime_eye_vector()
	if not eyes.is_zero_approx():
		return eyes.length() / maxf(XRServer.world_scale, 0.0001)
	return 0.063  # Desktop preview; physical XR obtains the current runtime eye positions.
