extends RefCounted
## One setting per field. Choice actions commit on the owning hand's release.
signal changed(key: String, value: Variant)
signal previewed(key: String, value: Variant)
var sliders: Dictionary = {}
const BASE := 8000
const POPUP_ROWS := 6
const PITCH := 0.074
const POPUP_PADDING := 0.012
const OPTION_HEIGHT := 0.068
const OPTION_FONT_SIZE := 20
var menu: Node3D
var _raise_control: Callable
var targets: Dictionary = {}
var capture: Dictionary = {}
var scope := ""
var opened := ""
var offset := 0
var scroll := 0.0
var popup: Dictionary = {}
var anchor := Vector2.ZERO
var bounds := Vector2(-0.44, 0.35)


func _init(owner: Node3D, raise_control: Callable = Callable()) -> void:
	menu = owner
	_raise_control = raise_control


func reset() -> void:
	_finish_slider()
	opened = ""
	offset = 0
	scroll = 0.0
	capture.clear()
	popup.clear()


func begin(context: String, vertical_bounds: Vector2 = Vector2(-0.44, 0.35)) -> void:
	if scope != context:
		reset()
	scope = context
	bounds = vertical_bounds
	targets.clear()
	sliders.clear()
	popup.clear()


static func same(a: Variant, b: Variant) -> bool:
	if (a is int or a is float) and (b is int or b is float):
		return is_equal_approx(float(a), float(b))
	return a == b


func _button(
	item: Dictionary,
	label: String,
	centre: Vector2,
	size: Vector2,
	parent: Node3D = null,
	selected: bool = false
) -> int:
	var target := BASE + targets.size()
	targets[target] = item
	var field_z := 0.0
	if parent != null:
		# Registered buttons are siblings: clearing a container must not free
		# another registered button before RayMenu retires it.
		var container: Node3D = parent.get_parent()
		var local: Vector3 = container.to_local(parent.to_global(Vector3(centre.x, centre.y, 0)))
		centre = Vector2(local.x, local.y)
		field_z = local.z + 0.004
		parent = container
	menu._control_button(target, label, centre, size.x, true, "", false, parent)
	var button: Dictionary = menu._buttons.back()
	if field_z > 0:
		button.node.position.z = field_z
	button.base_color = menu.SELECTED if selected else menu.TILE
	button.node.material_override.set_shader_parameter("surface_color", button.base_color)
	button.node.material_override.render_priority = 13
	(button.node.get_child(0) as Label3D).font_size = 18
	if selected and not label.is_empty():
		button.foreground = menu.ACCENT_HOVER
		(button.node.get_child(0) as Label3D).modulate = menu.ACCENT_HOVER
		(button.node.get_child(0) as Label3D).font = menu.ui_font_bold()
	(button.node.get_child(0) as Label3D).render_priority = 14
	return target


func field(
	parent: Node3D, row: Dictionary, centre: Vector2, width: float, height: float = 0.065
) -> void:
	if not row.get("enabled", true):
		# Disabled fields keep their value and explanatory hint, without capture targets.
		var value_label := str(row.get("display_value", row.get("value", "")))
		for option in row.get("choices", []):
			if same(row.get("value"), option.value):
				value_label = menu.I18n.t(option.label)
		var target := BASE + targets.size()
		targets[target] = {"kind": "disabled"}
		menu._control_button(target, value_label, centre, width, false, "", false, parent)
		if _raise_control.is_valid():
			_raise_control.call(menu._buttons.back().node)
		menu._tips[target] = menu.I18n.t(str(row.get("hint", "")))
		return
	if row.get("slider", false):
		_slider(parent, row, centre, width, height)
		return
	var options: Array = row.choices
	var key: String = row.key
	if options.size() <= 2 or row.get("compact", false):
		var tray_inset := 0.005
		var gap := 0.006
		var tray_pos := Vector3(centre.x, centre.y, 0.001 if parent != null else 0.002)
		var tray: MeshInstance3D = menu._quad(Vector2(width, height), tray_pos, menu.WELL, 12)
		tray.material_override.set_shader_parameter("corner_radius", 0.018)
		tray.material_override.set_shader_parameter("border_width", 0.0014)
		tray.material_override.set_shader_parameter("border_color", menu.OUTLINE)
		tray.material_override.set_shader_parameter("sheen", 0.0)
		tray.material_override.set_shader_parameter("rim_light", 0.0)
		if parent != null:
			parent.add_child(tray)
		else:
			menu.add_child(tray)
			menu._decorations.append(tray)
		var seg_height := height - 2.0 * tray_inset
		var cell := (width - 2.0 * tray_inset - gap * (options.size() - 1)) / options.size()
		for index in options.size():
			var option: Dictionary = options[index]
			var is_selected := same(row.value, option.value)
			var target := _button(
				{"kind": "choose", "key": key, "value": option.value},
				menu.I18n.t(option.label),
				Vector2(
					centre.x - width / 2.0 + tray_inset + cell / 2.0 + index * (cell + gap),
					centre.y
				),
				Vector2(cell, seg_height),
				parent,
				is_selected
			)
			var button: Dictionary = menu._buttons.back()
			var rect_center: Vector2 = button.rect.get_center()
			button.rect = Rect2(
				rect_center - Vector2(cell, seg_height) * 0.5, Vector2(cell, seg_height)
			)
			button.node.mesh.size.y = seg_height
			button.node.material_override.set_shader_parameter(
				"surface_size", button.node.mesh.size
			)
			button.node.material_override.set_shader_parameter("corner_radius", 0.014)
			if parent == null:
				button.node.position.z = 0.003
			if not is_selected:
				button.base_color = Color(menu.TILE, 0.35)
				button.node.material_override.set_shader_parameter(
					"surface_color", button.base_color
				)
				button.foreground = Color(menu.TEXT, 0.84)
				(button.node.get_child(0) as Label3D).modulate = button.foreground
			menu._tips[target] = menu.I18n.t(str(option.get("hint", row.get("hint", ""))))
	else:
		var label := ""
		for option in options:
			if same(row.value, option.value):
				label = menu.I18n.t(option.label)
				break
		if label.is_empty():
			label = str(row.get("display_value", row.value))
		var target := _button(
			{"kind": "open", "key": key},
			menu._fit_title(label, "", width - 0.09, OPTION_FONT_SIZE),
			centre,
			Vector2(width, height),
			parent
		)
		var button: Dictionary = menu._buttons.back()
		button["open_choice"] = opened == key
		button.node.material_override.set_shader_parameter("corner_radius", 0.016)
		var text: Label3D = button.node.get_child(0)
		text.font_size = OPTION_FONT_SIZE
		text.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		text.position.x = -width / 2 + 0.024
		var arrow: MeshInstance3D = menu._icon(
			"arrow_up" if opened == key else "arrow_down",
			Vector3(width / 2 - 0.028, 0, 0.006),
			0.026,
			menu.ACCENT if opened == key else menu.MUTED,
			button.node
		)
		arrow.material_override.render_priority = 14
		menu._tips[target] = menu.I18n.t(str(row.get("hint", "")))
		if opened == key:
			popup = row.duplicate(true)
			popup["width"] = float(row.get("width", width))
			var point: Vector3 = menu.to_local(menu._buttons.back().node.global_position)
			anchor = Vector2(point.x, point.y)


# A wide invisible hit target surrounds the rail; graphics follow the button's plane.
func _slider(parent: Node3D, row: Dictionary, centre: Vector2, width: float, height: float) -> void:
	var field_width := width - (0.08 if row.has("reset_value") else 0.0)
	var field_centre := centre - Vector2((width - field_width) / 2, 0)
	var rail_width := field_width - 0.15
	var target := _button(
		{
			"kind": "slider",
			"key": row.key,
			"span": row.span,
			"logarithmic": row.get("logarithmic", false)
		},
		"",
		field_centre,
		Vector2(field_width, height),
		parent
	)
	var button: Dictionary = menu._buttons.back()
	var centre_y: float = button.rect.get_center().y
	button.rect.size.y = height
	button.rect.position.y = centre_y - height / 2
	button.node.mesh.size.y = height
	button.node.material_override.set_shader_parameter("surface_size", button.node.mesh.size)
	button.base_color = Color(menu.TILE, 0)
	button.node.material_override.set_shader_parameter("surface_color", button.base_color)
	var node: MeshInstance3D = button.node
	var left := -field_width / 2 + 0.015
	var y := -0.008 if row.get("midpoint", false) else 0.0
	var rail: MeshInstance3D = menu._quad(
		Vector2(rail_width, 0.009), Vector3(left + rail_width / 2, y, 0.004), menu.TRACK, 14
	)
	rail.material_override.set_shader_parameter("corner_radius", 0.0045)
	node.add_child(rail)
	var fill: MeshInstance3D = menu._quad(
		Vector2(rail_width, 0.009), rail.position, menu.ACCENT, 15
	)
	fill.material_override.set_shader_parameter("corner_radius", 0.0045)
	node.add_child(fill)
	if row.get("midpoint", false):
		var tick: MeshInstance3D = menu._quad(
			Vector2(0.003, 0.022),
			Vector3(left + rail_width / 2, y, 0.005),
			Color(menu.TEXT, 0.55),
			16
		)
		tick.material_override.set_shader_parameter("corner_radius", 0.0015)
		node.add_child(tick)
		var middle: Label3D = menu._label(
			menu.I18n.t("Middle"), Vector3(left + rail_width / 2, 0.023, 0.006), 12, node
		)
		middle.modulate = menu.MUTED
		middle.render_priority = 16
	var knob: MeshInstance3D = menu._quad(
		Vector2(0.024, 0.024), Vector3(left, y, 0.006), Color(0.97, 0.99, 0.98), 17
	)
	knob.material_override.set_shader_parameter("corner_radius", 0.012)
	knob.material_override.set_shader_parameter("border_width", 0.0024)
	knob.material_override.set_shader_parameter("border_color", menu.ACCENT)
	knob.material_override.set_shader_parameter("rim_light", 0.12)
	node.add_child(knob)
	var label: Label3D = node.get_child(0)
	label.position = Vector3(field_width / 2 - 0.005, 0, 0.006)
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	sliders[target] = {
		"logarithmic": row.get("logarithmic", false),
		"span": row.span,
		"left": left,
		"width": rail_width,
		"fill": fill,
		"knob": knob,
		"label": label,
		"unit": row.unit,
		"node": node,
		"precision": int(row.get("precision", -1)),
		"signed": row.get("signed", false)
	}
	if row.has("reset_value"):
		var reset_target := _button(
			{"kind": "reset", "key": row.key, "value": row.reset_value},
			"",
			centre + Vector2(width / 2 - 0.0325, 0),
			Vector2(0.065, height),
			parent
		)
		var reset_button: Dictionary = menu._buttons.back()
		reset_button.base_color = Color(menu.TILE, 0)
		reset_button["keep_visible"] = true
		reset_button.node.material_override.set_shader_parameter(
			"surface_color", reset_button.base_color
		)
		reset_button.node.material_override.set_shader_parameter("corner_radius", height * 0.5)
		menu._icon("refresh", Vector3(0, 0, 0.006), 0.032, menu.MUTED, reset_button.node)
		menu._tips[reset_target] = menu.I18n.t("Reset")
		sliders[target]["reset"] = reset_button
		sliders[target]["reset_value"] = row.reset_value
	# Capture retains the last preview through ordinary menu redraws.
	var value := (
		float(capture.value)
		if capture.get("item", {}).get("key", "") == row.key and capture.has("value")
		else float(row.value)
	)
	_refresh_slider(target, value)


const Grade := preload("res://scripts/color_grade.gd")
const Timing := preload("res://scripts/file_subtitle_timing.gd")
const Aspect := preload("res://scripts/video_aspect.gd")


func _refresh_slider(target: int, value: float) -> void:
	if not sliders.has(target):
		return
	var slider: Dictionary = sliders[target]
	var fraction := (
		preload("res://scripts/screen_presets.gd").slider_fraction(value, slider.span)
		if slider.get("logarithmic", false)
		else clampf(inverse_lerp(slider.span.x, slider.span.y, value), 0, 1)
	)
	var key := str(targets[target].key)
	if Grade.DEFAULTS.has(key):
		fraction = Grade.slider_fraction(key, value)
	elif key.ends_with("_delay_ms"):
		fraction = Timing.fraction(value / 1000.0, slider.span.y / 1000.0)
	elif key == "video_aspect_factor":
		fraction = Aspect.slider_fraction(value)
	slider.fill.visible = fraction > 0
	slider.fill.mesh.size.x = maxf(0.001, fraction * slider.width)
	slider.fill.position.x = slider.left + fraction * slider.width / 2
	slider.fill.material_override.set_shader_parameter("surface_size", slider.fill.mesh.size)
	slider.knob.position.x = slider.left + fraction * slider.width
	slider.label.text = (
		(
			"%.0f" % value
			if slider.unit in ["%", " FPS"]
			else (
				"%+.0f" % value
				if slider.unit == "°" and value != 0
				else ("%.0f" % value if slider.unit == "°" else "%.1f" % value)
			)
		)
		+ slider.unit
	)
	if slider.unit == "×":
		slider.label.text = "%.2f×" % value
	if int(slider.precision) >= 0:
		var format := ("%+" if slider.signed else "%") + "." + str(slider.precision) + "f"
		slider.label.text = (format % value) + slider.unit
	if Grade.DEFAULTS.has(key):
		slider.label.text = (
			(("%." + str(maxi(0, int(slider.precision))) + "f") % Grade.shown(key, value))
			+ slider.unit
		)
	if slider.has("reset"):
		slider.reset.enabled = opened.is_empty() and not same(value, slider.reset_value)
		slider.reset.node.get_child(1).material_override.albedo_color = (
			menu.ACCENT if slider.reset.enabled else menu.MUTED
		)


func _preview_slider(point: Vector3) -> void:
	var span: Vector3 = capture.item.span
	var fraction := clampf((point.x - float(capture.left)) / float(capture.width), 0, 1)
	var value := (
		preload("res://scripts/screen_presets.gd").slider_value(fraction, span)
		if capture.item.get("logarithmic", false)
		else clampf(snappedf(lerpf(span.x, span.y, fraction), span.z), span.x, span.y)
	)
	var key := str(capture.item.key)
	if Grade.DEFAULTS.has(key):
		value = Grade.slider_value(key, fraction)
	elif key.ends_with("_delay_ms"):
		value = Timing.seconds(fraction, span.y / 1000.0) * 1000.0
	elif key == "video_aspect_factor":
		value = Aspect.slider_value(fraction)
	if capture.has("value") and is_equal_approx(capture.value, value):
		return
	capture.value = value
	_refresh_slider(int(capture.target), value)
	previewed.emit(str(capture.item.key), value)


func _finish_slider() -> bool:
	if capture.get("item", {}).get("kind", "") != "slider":
		return false
	var request := capture.duplicate(true)
	capture.clear()
	if request.has("value"):
		changed.emit(str(request.item.key), request.value)
	return true


## Icon-triggered lists share the same ownership, scrolling and selection as settings fields.
func present(row: Dictionary, centre: Vector2, vertical_bounds: Vector2) -> void:
	if opened != str(row.key):
		return
	popup = row.duplicate(true)
	anchor = centre
	bounds = vertical_bounds


func finish() -> void:
	if opened.is_empty():
		return
	if popup.is_empty():
		reset()
		return
	# Fields behind the open list cannot consume its gaps or selection presses.
	for button in menu._buttons:
		if targets.has(button.target):
			var item: Dictionary = targets[button.target]
			button.enabled = item.kind == "open" and item.key == opened
			button["keep_visible"] = true  # Temporarily blocked by the open popup.
	var options: Array = popup.choices
	var capacity := clampi(int(popup.get("rows", POPUP_ROWS)), 1, POPUP_ROWS)
	var header: String = str(popup.get("heading", ""))
	var footer: String = str(popup.get("footer", ""))
	var header_height := 0.065 if not header.is_empty() else 0.0
	var footer_height := (0.085 + 0.035 * footer.count("\n")) if not footer.is_empty() else 0.0
	var available_height := bounds.y - bounds.x - header_height - footer_height - 0.055
	capacity = mini(capacity, maxi(1, floori(available_height / PITCH)))
	var scroll_height := 0.075 if options.size() > capacity else 0.0
	if scroll_height > 0:
		capacity = mini(capacity, maxi(1, floori((available_height - scroll_height) / PITCH)))
	popup["rows"] = capacity
	offset = clampi(offset, 0, maxi(0, options.size() - capacity))
	var count := mini(capacity, options.size())
	var width := float(popup.get("width", 0.72))
	var height := count * PITCH + 2 * POPUP_PADDING + header_height + footer_height + scroll_height
	var top := anchor.y - 0.04
	if top - height < bounds.x:
		top = anchor.y + 0.04 + height
	top = clampf(top, bounds.x + height, bounds.y)
	var x := clampf(anchor.x, -0.39, 0.46)
	var panel: MeshInstance3D = menu._quad(
		Vector2(width, height), Vector3(x, top - height / 2, 0.028), menu.POPUP, 30
	)
	menu.add_child(panel)
	menu._decorations.append(panel)
	if not header.is_empty():
		var heading: Label3D = menu._label(menu.I18n.t(header), Vector3(x, top - 0.032, 0.039), 20)
		heading.font = menu.ui_font_bold()
		heading.render_priority = 32
	for row_index in count:
		var option: Dictionary = options[offset + row_index]
		var target := _button(
			{"kind": "choose", "key": opened, "value": option.value},
			menu.I18n.t(option.label),
			Vector2(x, top - header_height - POPUP_PADDING - PITCH / 2 - row_index * PITCH),
			Vector2(width - 2 * POPUP_PADDING, OPTION_HEIGHT),
			null,
			same(popup.value, option.value)
		)
		var node: MeshInstance3D = menu._buttons.back().node
		node.position.z = 0.036
		node.material_override.render_priority = 31
		node.material_override.set_shader_parameter("corner_radius", 0.015)
		var label: Label3D = node.get_child(0)
		var full_text: String = menu.I18n.t(option.label)
		label.render_priority = 32
		label.font_size = OPTION_FONT_SIZE
		label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		label.position.x = -(width - 2 * POPUP_PADDING) / 2 + 0.022
		label.text = menu._fit_title(full_text, "", width - 0.10, OPTION_FONT_SIZE)
		if same(popup.value, option.value):
			label.modulate = menu.ACCENT_HOVER
			var mark: MeshInstance3D = menu._icon(
				"check", Vector3(width / 2 - 0.045, 0, 0.006), 0.028, menu.ACCENT, node
			)
			mark.material_override.render_priority = 32
		menu._tips[target] = (
			full_text if label.text != full_text else menu.I18n.t(str(option.get("hint", "")))
		)
	if not footer.is_empty():
		var hint: Label3D = menu._label(
			menu.I18n.t(footer),
			Vector3(x, top - height + scroll_height + footer_height / 2, 0.039),
			16
		)
		hint.modulate = menu.MUTED
		hint.render_priority = 32
	if options.size() > capacity:
		_button(
			{"kind": "scroll", "step": -1},
			"↑",
			Vector2(x - width / 2 + 0.07, top - height + 0.04),
			Vector2(0.07, menu.CONTROL_HEIGHT)
		)
		menu._buttons.back().node.position.z = 0.038
		menu._buttons.back().node.material_override.render_priority = 31
		(menu._buttons.back().node.get_child(0) as Label3D).render_priority = 32
		_button(
			{"kind": "scroll", "step": 1},
			"↓",
			Vector2(x + width / 2 - 0.07, top - height + 0.04),
			Vector2(0.07, menu.CONTROL_HEIGHT)
		)
		menu._buttons.back().node.position.z = 0.038
		menu._buttons.back().node.material_override.render_priority = 31
		(menu._buttons.back().node.get_child(0) as Label3D).render_priority = 32


func action(target: int) -> bool:
	if not targets.has(target):
		return false
	var item: Dictionary = targets[target]
	match item.kind:
		"reset":
			if not menu._buttons.any(
				func(button): return button.target == target and button.enabled
			):
				return true
			_finish_slider()
			changed.emit(str(item.key), item.value)
			menu.refresh()
		"open":
			opened = "" if opened == item.key else str(item.key)
			offset = 0
			menu.refresh()
		"choose":
			var key: String = item.key
			var value: Variant = item.value
			reset()
			changed.emit(key, value)
			menu.refresh()
		"scroll":
			offset = clampi(
				offset + int(item.step),
				0,
				maxi(0, popup.choices.size() - int(popup.get("rows", POPUP_ROWS)))
			)
			menu.refresh()
	return true


func press(hand: String, origin: Vector3, direction: Vector3, tracked: bool) -> bool:
	if not capture.is_empty():
		return true
	var hit: Dictionary = menu.ray_hit(origin, direction) if tracked else {}
	var target := int(hit.get("target", -1))
	if not targets.has(target):
		if not opened.is_empty():
			reset()
			menu.refresh()
			return target >= 100 or target < 0  # Consume outside content presses; navigation can proceed.
		return false
	capture = {
		"hand": hand,
		"target": target,
		"scope": scope,
		"item": targets[target].duplicate(true),
		"point": hit.point,
		"offset": offset,
		"moved": false
	}
	if capture.item.kind == "slider":
		var slider: Dictionary = sliders[target]
		capture.left = menu.to_local(slider.node.global_position).x + slider.left
		capture.width = slider.width
		_preview_slider(hit.point)
	return true


func update(hand: String, origin: Vector3, direction: Vector3, tracked: bool) -> void:
	if capture.is_empty() or capture.hand != hand:
		return
	if not tracked or not menu.visible or capture.scope != scope:
		if not _finish_slider():
			capture.clear()
		return
	var point: Variant = _capture_point(origin, direction)
	if point == null:
		if not _finish_slider():
			capture.clear()
		return
	if capture.item.kind == "slider":
		_preview_slider(point)
		return
	var delta: Vector2 = Vector2(point.x - capture.point.x, point.y - capture.point.y)
	if delta.length() > 0.018:
		capture.moved = true
	if capture.moved and not opened.is_empty():
		var next := clampi(
			int(capture.offset) + roundi(delta.y / PITCH),
			0,
			maxi(0, popup.choices.size() - int(popup.get("rows", POPUP_ROWS)))
		)
		if next != offset:
			offset = next
			menu.refresh()


func _capture_point(origin: Vector3, direction: Vector3) -> Variant:
	# Keep the pressed control's depth, but first map physical XR rays to canvas.
	return menu.pointer_plane_point(origin, direction, float(capture.point.z))


func release(hand: String, origin: Vector3, direction: Vector3, tracked: bool) -> void:
	if capture.is_empty() or capture.hand != hand:
		return
	if _finish_slider():
		return
	var request := capture.duplicate(true)
	capture.clear()
	if not tracked or not menu.visible or request.scope != scope or request.moved:
		return
	var hit: Dictionary = menu.ray_hit(origin, direction)
	if (
		int(hit.get("target", -1)) != request.target
		or targets.get(request.target, {}) != request.item
	):
		return
	if Vector2(hit.point.x - request.point.x, hit.point.y - request.point.y).length() > 0.018:
		return
	action(int(request.target))


func cancel(hand: String) -> void:
	if capture.get("hand", "") == hand:
		if not _finish_slider():
			capture.clear()


func stick_scroll(y: float, delta: float) -> bool:
	if opened.is_empty():
		return false
	if not capture.is_empty() or not is_finite(y) or absf(y) < 0.3:
		return true
	scroll -= y * delta * 7
	if absf(scroll) >= 1:
		offset = clampi(
			offset + int(scroll),
			0,
			maxi(0, popup.choices.size() - int(popup.get("rows", POPUP_ROWS)))
		)
		scroll -= int(scroll)
		menu.refresh()
	return true
