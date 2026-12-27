extends RefCounted
const I18n := preload("res://scripts/i18n.gd")
const SubtitleDepth := preload("res://scripts/subtitle_depth.gd")
## Small, mutually exclusive controls above the persistent playback timeline.
const GRADE_PREVIOUS := 218
const GRADE_NEXT := 219
const GRADE_PAGE_RESET := 220
const SCREEN_SAVE_DEFAULT := 221
const SCREEN_GRID := 222
const ROTATE_LEFT := 228
const ROTATE_RIGHT := 229
const GRADE_SAVE_DEFAULT := 441
const GRADE_CLEAR_FILE := 442
const GRADE_PAGES := [
	["temperature", "tint", "exposure"],
	["contrast", "gamma", "saturation"],
	["red_gain", "green_gain", "blue_gain"],
	["red_gamma", "green_gamma", "blue_gamma"],
	["red_offset", "green_offset", "blue_offset"]
]
const GRADE_TITLES := ["Basic", "Basic", "RGB gain", "RGB gamma / offset", "RGB gamma / offset"]
var menu: Node3D


func _init(owner: Node3D) -> void:
	menu = owner


const HUBS := [
	["speed", "playback", "audio", "sync"],
	["mode", "screen", "picture", "passthrough"],
	["ipd"],
	["subtitles", "appearance", "caption_depth"],
	["info", "color", "chapters", "repeat", "toolbar"]
]
const HUB_HEIGHTS := {"speed": .58, "mode": .86, "ipd": .86, "subtitles": .66, "info": .78}
const PAGE_SIZE := 5
const TAB_LABELS := {
	"speed": "Playback speed",
	"playback": "Skip / Frame",
	"audio": "Audio",
	"sync": "Synchronization",
	"mode": "Video mode",
	"screen": "Screen layout",
	"picture": "Picture",
	"ipd": "IPD",
	"color": "Color grading",
	"passthrough": "Passthrough",
	"subtitles": "Subtitles",
	"appearance": "Subtitle style",
	"caption_depth": "3D / PGS",
	"info": "Info",
	"chapters": "Chapters",
	"repeat": "Repeat",
	"toolbar": "Playback bar"
}
const TAB_BASE := 860


static func tab_target(key: String) -> int:
	return TAB_BASE + TAB_LABELS.keys().find(key)


func hub(key: String) -> Array:
	if key == "tools":
		key = "info"
	for group in HUBS:
		if key in group:
			return group
	return []


func activate_tab(target: int) -> bool:
	var index := target - TAB_BASE
	if index < 0 or index >= TAB_LABELS.size():
		return false
	var key: String = TAB_LABELS.keys()[index]
	if not menu._popup_is_open(key):
		page = 0
		start_id = ""
		menu._toggle_popup(key)
	return true


const PANEL_BOTTOM := .285
const PANEL_W := 1.12
const PAD_X := .05
const X_LEFT := -PANEL_W / 2 + PAD_X
const X_RIGHT := -X_LEFT
const CONTENT_W := X_RIGHT - X_LEFT
const HEADER_DROP := .048
const HEADER_DIV_DROP := .094
const BODY_DROP := .132
const CLOSE_SIZE := .058
const TAB_TRAY_W := .935
const TAB_INSET := .006
const FOOTER_Y := .338
const FOOTER_DIV_Y := .378
const UPPER_ACTION_Y := FOOTER_Y + .074
const FOOTER_GAP := .018
const ROW_H := .064
const ROW_PITCH := .074
const SCREEN_PITCH := .072
const LIST_PITCH := .082
const LABEL_PAD := .024
const FIELD_PAD := .016
const FIELD_W := .60
const FIELD_RIGHT := X_RIGHT - FIELD_PAD
const FIELD_X := FIELD_RIGHT - FIELD_W / 2
const CONTROL_H := .050
const ARROW_W := .09
const GAP := .015
const INFO_BOTTOM := .405
const INFO_PIXELS := int((CONTENT_W - 2 * LABEL_PAD) / .0012)
const PAGE_SIZE_REPEAT := 4
var cursor_y := 0.0
var pitch := ROW_PITCH
var visible_tracks := 3


func take_row(step: float = 0.0) -> float:
	var y := cursor_y
	cursor_y -= step if step > 0 else pitch
	return y


func _glass(node: MeshInstance3D) -> void:
	var surface := node.material_override
	surface.set_shader_parameter("corner_radius", .018)
	surface.set_shader_parameter("border_width", .0014)
	surface.set_shader_parameter("sheen", .025)


func _row_card(y: float, height: float = ROW_H, x: float = 0, width: float = CONTENT_W) -> void:
	var node: MeshInstance3D = menu._quad(
		Vector2(width, height), Vector3(x, y, .0015), menu.CARD, 11
	)
	_glass(node)
	menu.add_child(node)
	menu._decorations.append(node)


func _text(text: String, x: float, y: float, width: float, size: int = 17) -> Label3D:
	var label: Label3D = menu._label(
		menu._fit_title(text, "", width, size), Vector3(x, y, .004), size
	)
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	label.modulate = menu.TEXT
	return label


func _button(
	target: int,
	text: String,
	centre: Vector2,
	width: float,
	enabled: bool = true,
	height: float = CONTROL_H,
	icon: String = ""
) -> Dictionary:
	var inset := .084 if not icon.is_empty() else .024
	var title: String = menu._fit_title(text, "", width - inset, 17)
	menu._button(target, title, centre, Vector2(width, height), enabled)
	var button: Dictionary = menu._buttons.back()
	button.keep_visible = true
	button.node.material_override.render_priority = 12
	button.node.material_override.set_shader_parameter("corner_radius", .016)
	var label: Label3D = button.node.get_child(0)
	label.render_priority = 14
	label.font_size = 17
	if title != text:
		menu._tips[target] = text
	if not icon.is_empty():
		label.position.x = .02
		menu._icon(icon, Vector3(-width / 2 + .032, 0, .004), .03, menu.ACCENT, button.node)
	return button


func _selected(button: Dictionary) -> void:
	button.base_color = menu.SELECTED
	button.foreground = menu.ACCENT_HOVER
	var label: Label3D = button.node.get_child(0)
	label.modulate = menu.ACCENT_HOVER
	label.font = menu.ui_font_bold()


func list_button(
	target: int,
	text: String,
	y: float,
	width: float = CONTENT_W,
	enabled: bool = true,
	selected: bool = false
) -> Dictionary:
	var button := _button(target, text, Vector2(X_LEFT + width / 2, y), width, enabled, ROW_H)
	_glass(button.node)
	button.base_color = menu.CARD
	var label: Label3D = button.node.get_child(0)
	label.position.x = -width / 2 + LABEL_PAD
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	label.text = menu._fit_title(text, "", width - 2 * LABEL_PAD, 17)
	if selected:
		_selected(button)
	return button


func _frame(height: float, close_target: int, footer: bool = true) -> float:
	var top := PANEL_BOTTOM + height
	var panel: MeshInstance3D = menu._quad(
		Vector2(PANEL_W, height),
		Vector3(0, PANEL_BOTTOM + height / 2, .001),
		Color(menu.PANEL, .96),
		10
	)
	panel.material_override.set_shader_parameter("corner_radius", .036)
	menu.add_child(panel)
	menu._decorations.append(panel)
	menu._round(
		close_target,
		"close",
		Vector2(X_RIGHT - CLOSE_SIZE / 2, top - HEADER_DROP),
		CLOSE_SIZE,
		true,
		false,
		I18n.t("Close")
	)
	menu._decoration(Vector2(CONTENT_W, .0018), Vector2(0, top - HEADER_DIV_DROP), menu.DIVIDER)
	if footer:
		menu._decoration(Vector2(CONTENT_W, .0018), Vector2(0, FOOTER_DIV_Y), menu.DIVIDER)
	menu.choices.bounds = Vector2(PANEL_BOTTOM + .01, top - HEADER_DIV_DROP)
	cursor_y = top - BODY_DROP
	pitch = ROW_PITCH
	return top


func list_panel(title: String, count: int, close_target: int) -> float:
	var y := _frame(.66, close_target) - HEADER_DROP
	var heading := _text(I18n.t(title) + " · %d" % count, X_LEFT, y, CONTENT_W / 2, 20)
	heading.font = menu.ui_font_bold()
	return y


func empty_message(title: String) -> void:
	menu._label(I18n.t(title), Vector3(0, (cursor_y + FOOTER_DIV_Y) / 2, .004), 18).modulate = (
		menu.MUTED
	)


func _tabs(key: String, top: float) -> void:
	var tabs := hub(key).duplicate()
	if not menu._state.get("has_video", false):
		tabs = ["info"]
	if not menu._enabled("screen_curve"):
		tabs.erase("screen")
	if not menu._enabled("stereo_view"):
		tabs.erase("ipd")
	if tabs.is_empty():
		return
	var y := top - HEADER_DROP
	var tray: MeshInstance3D = menu._quad(
		Vector2(TAB_TRAY_W, .066), Vector3(X_LEFT + TAB_TRAY_W / 2, y, .0015), menu.WELL, 11
	)
	tray.material_override.set_shader_parameter("corner_radius", .026)
	tray.material_override.set_shader_parameter("border_color", menu.PANEL_EDGE)
	menu.add_child(tray)
	menu._decorations.append(tray)
	var width := (TAB_TRAY_W - (tabs.size() + 1) * TAB_INSET) / tabs.size()
	for i in tabs.size():
		var tab: String = tabs[i]
		var x := X_LEFT + TAB_INSET + width / 2 + i * (width + TAB_INSET)
		var button := _button(
			tab_target(tab),
			I18n.t(TAB_LABELS[tab]),
			Vector2(x, y),
			width,
			true,
			.066 - 2 * TAB_INSET
		)
		button.fixed_current = tab == key
		button.base_color = Color(menu.TILE, 0)
		if tab == key:
			_selected(button)


func hub_height(key: String) -> float:
	return HUB_HEIGHTS[hub(key)[0]]


func _panel(key: String) -> void:
	var top := _frame(
		hub_height(key),
		menu.QUICK_CLOSE,
		key not in ["appearance", "caption_depth", "picture", "audio"]
	)
	_tabs(key, top)
	if key == "screen":
		pitch = SCREEN_PITCH


func _footer_buttons(specs: Array, y: float = FOOTER_Y) -> void:
	var width := (
		.50 if specs.size() == 1 else (CONTENT_W - (specs.size() - 1) * FOOTER_GAP) / specs.size()
	)
	for i in specs.size():
		var spec: Array = specs[i]
		var x := (i - (specs.size() - 1) * .5) * (width + FOOTER_GAP)
		_button(
			spec[0],
			I18n.t(spec[1]),
			Vector2(x, y),
			width,
			spec.size() < 3 or spec[2],
			.052,
			spec[3] if spec.size() > 3 else ""
		)


func _footer_pager(prev_target: int, next_target: int, current_page: int, total_pages: int) -> void:
	_button(prev_target, "‹", Vector2(-.10, FOOTER_Y), .08, current_page > 1)
	menu._label("%d / %d" % [current_page, total_pages], Vector3(0, FOOTER_Y, .004), 16)
	_button(next_target, "›", Vector2(.10, FOOTER_Y), .08, current_page < total_pages)


func _row_label(title: String, y: float) -> void:
	_row_card(y, pitch - .010)
	_text(I18n.t(title), X_LEFT + LABEL_PAD, y, .36)


func _row(title: String, field: Dictionary, y: float) -> void:
	_row_label(title, y)
	menu.choices.field(null, field, Vector2(FIELD_X, y), FIELD_W, CONTROL_H)


func _segments(key: String, value: Variant, options: Array) -> void:
	menu.choices.field(
		null,
		{"key": key, "value": value, "choices": options, "compact": true},
		Vector2(0, take_row()),
		CONTENT_W,
		ROW_H
	)


func _slider(
	title: String,
	key: String,
	span: Vector3,
	fallback: float,
	unit: String,
	y: float,
	precision: int = 1,
	signed: bool = false
) -> void:
	var field := {
		"key": key,
		"value": menu._state.get(key, fallback),
		"slider": true,
		"logarithmic": key in ["screen_distance", "screen_scale"],
		"span": span,
		"unit": unit,
		"precision": precision,
		"signed": signed
	}
	# Speed keeps its familiar, separate Restore 1× action.
	if key != "playback_speed":
		field["reset_value"] = fallback
	_row(title, field, y)


const Style := preload("res://scripts/subtitle_style.gd")
const Aspect := preload("res://scripts/video_aspect.gd")
const Tools := ["playback", "picture", "passthrough", "appearance", "chapters", "repeat", "toolbar"]
const TOOL_BASE := 810
const ITEM := 830
var page := 0
var start_id := ""
var loop_scope := ""
var rows := []


func _choice(
	title: String, key: String, options: Array, y: float, initial: Variant = false
) -> void:
	_row(
		title,
		{
			"key": key,
			"value": menu._state.get("audio_track_id" if key == "audio_track" else key, initial),
			"choices": options
		},
		y
	)


func _switch(title: String, key: String, y: float) -> void:
	_choice(title, key, [{"value": false, "label": "Off"}, {"value": true, "label": "On"}], y)


func _skip_row(intro: bool) -> void:
	const SLIDER_W := .42
	const SET_W := .165
	var y := take_row()
	_row_label("Skip intro" if intro else "Skip outro", y)
	var key := "skip_intro" if intro else "skip_outro"
	menu.choices.field(
		null,
		{
			"key": key,
			"slider": true,
			"value": menu._state.get(key, 0),
			"reset_value": 0,
			"span": Vector3(0, 300, 1),
			"precision": 0,
			"unit": " s"
		},
		Vector2(FIELD_RIGHT - FIELD_W + SLIDER_W / 2, y),
		SLIDER_W,
		CONTROL_H
	)
	_button(
		820 if intro else 821,
		I18n.t("Set here"),
		Vector2(FIELD_RIGHT - SET_W / 2, y),
		SET_W,
		menu._state.get("intro_here" if intro else "outro_here", -1) >= 0
	)


func _crop_pair(names: Array) -> void:
	const HALF_W := .50
	const SLIDER_W := .34
	var y := take_row()
	for i in 2:
		var x := (X_LEFT + HALF_W / 2) if i == 0 else (X_RIGHT - HALF_W / 2)
		_row_card(y, ROW_H, x, HALF_W)
		_text(
			I18n.t(names[i]),
			x - HALF_W / 2 + LABEL_PAD,
			y,
			HALF_W - SLIDER_W - LABEL_PAD - FIELD_PAD,
			16
		)
		var key: String = "crop_" + names[i].to_lower()
		menu.choices.field(
			null,
			{
				"key": key,
				"slider": true,
				"value": menu._state.get(key, 0),
				"reset_value": 0,
				"span": Vector3(0, .8, .001),
				"precision": 3,
				"unit": ""
			},
			Vector2(x + HALF_W / 2 - FIELD_PAD - SLIDER_W / 2, y),
			SLIDER_W,
			CONTROL_H
		)


func _picture(state: Dictionary) -> void:
	_switch("Flip horizontally", "mirror_h", take_row())
	_switch("Flip vertically", "mirror_v", take_row())
	if int(state.get("geometry", 0)) == 0:
		_choice("Per-eye aspect", "video_aspect_preset", Aspect.choices(), take_row(), "original")
		_slider("Fine ratio", "video_aspect_factor", Aspect.LIMITS, 1, "×", take_row(), 3)
		_choice(
			"Crop black bars",
			"crop_mode",
			[
				{"value": "off", "label": "Off"},
				{"value": "auto", "label": "Auto"},
				{"value": "manual", "label": "Manual"}
			],
			take_row(),
			"off"
		)
		if state.get("crop_mode") == "manual":
			_crop_pair(["Left", "Right"])
			_crop_pair(["Top", "Bottom"])
	else:
		_switch("Space lock", "space_lock", take_row())
		_slider(
			"Lock distance",
			"lock_distance",
			preload("res://scripts/space_lock_menu.gd").DISTANCE,
			1,
			" m",
			take_row(),
			2
		)
		_slider("Depth / zoom", "view_zoom", Vector3(-.5, 3, .01), 0, "", take_row(), 2)
	_switch("Lock hand gestures", "viewing_lock", take_row())


func _screen() -> void:
	var presets := []
	for item in preload("res://scripts/screen_presets.gd").ITEMS:
		presets.append({"value": item.id, "label": item.title, "hint": item.detail})
	_choice("Screen preset", "screen_preset", presets, take_row(), "")
	_slider("Distance", "screen_distance", Vector3(.1, 50, .05), 2, " m", take_row(), 2)
	_slider("Size", "screen_scale", Vector3(5, 3000, 5), 100, "%", take_row(), 0)
	_slider("Eye level", "screen_eye_level", Vector3(0, 1, .05), .5, "", take_row(), 2)
	_choice(
		"Curvature",
		"screen_curve",
		[
			{"value": 0.0, "label": "Off"},
			{"value": .35, "label": "Slight"},
			{"value": .7, "label": "Medium"},
			{"value": 1.0, "label": "Surround"}
		],
		take_row(),
		0
	)
	_switch("Fix viewing defaults", "screen_fixed", take_row())
	_switch("Lock screen edits", "edit_locked", take_row())
	_footer_buttons(
		[[ROTATE_LEFT, "Rotate 90° left"], [ROTATE_RIGHT, "Rotate 90° right"]], FOOTER_DIV_Y + .040
	)
	_footer_buttons([[SCREEN_SAVE_DEFAULT, "Save as default"], [SCREEN_GRID, "Positioning grid"]])


func _ipd(state: Dictionary) -> void:
	if not menu._enabled("stereo_view"):
		empty_message("Select a stereo video layout to adjust IPD.")
		return
	var modes := []
	for i in menu.StereoView.MODES.size():
		modes.append({"value": i, "label": menu.StereoView.MODES[i]})
	_segments("viewing_eye", state.get("viewing_eye", 0), modes)
	var y := take_row()
	_row_label("Swap eyes", y)
	_button(
		menu.EYE_SWAP, menu._caption("eyes"), Vector2(FIELD_X, y), FIELD_W, menu._enabled("eyes")
	)
	if int(state.get("viewing_eye", 0)) != 0:
		empty_message("Same view in both eyes")
		return
	var geometry := int(state.get("geometry", 0))
	var limit: float = 10.0 if geometry != 0 else menu.StereoView.LIMIT
	_slider(
		"IPD compensation",
		"stereo_horizontal",
		Vector3(-limit, limit, menu.StereoView.STEP),
		0,
		"%",
		take_row(),
		2,
		true
	)
	_slider(
		"Vertical alignment",
		"stereo_vertical",
		Vector3(-menu.StereoView.LIMIT, menu.StereoView.LIMIT, menu.StereoView.STEP),
		0,
		"%",
		take_row(),
		2,
		true
	)
	if geometry != 0:
		_choice(
			"Stereo focus",
			"stereo_focus_mode",
			[
				{"value": 0, "label": "Off"},
				{"value": 1, "label": "Auto"},
				{"value": 2, "label": "Manual"}
			],
			take_row(),
			0
		)
		if int(state.get("stereo_focus_mode", 0)) == 2:
			_slider("Focus distance", "stereo_focus", Vector3(.3, 50, .1), 1.5, " m", take_row())
		if geometry in [1, 2]:
			_slider("Stereo size", "stereo_size", menu.StereoView.SIZE, 0, "", take_row(), 0, true)
		if geometry == 1:
			_switch("Auto vertical alignment", "auto_vertical", take_row())
	_footer_buttons([[menu.ALIGNMENT_RESET, "Reset alignment"]])


func _color(state: Dictionary) -> void:
	_switch("HDR to SDR", "hdr_to_sdr", take_row())
	var options := []
	for name in menu.Grade.PRESETS:
		options.append({"value": name, "label": name})
	_segments("grade_preset", state.get("color_grade", {}).get("preset", "Original"), options)
	var current := clampi(menu._grade_page, 0, GRADE_PAGES.size() - 1)
	var y := take_row()
	_button(GRADE_PREVIOUS, "‹", Vector2(X_LEFT + ARROW_W / 2, y), ARROW_W, current > 0)
	menu._label(
		I18n.t(GRADE_TITLES[current]) + " · %d / %d" % [current + 1, GRADE_PAGES.size()],
		Vector3(0, y, .004),
		16
	)
	_button(
		GRADE_NEXT,
		"›",
		Vector2(X_RIGHT - ARROW_W / 2, y),
		ARROW_W,
		current + 1 < GRADE_PAGES.size()
	)
	var values: Dictionary = state.get("grade_values", menu.Grade.DEFAULTS)
	for field in GRADE_PAGES[current]:
		var precision := (
			0 if field in ["temperature", "tint"] else (3 if field.ends_with("offset") else 2)
		)
		_row(
			menu.Grade.NAMES[field],
			{
				"key": field,
				"value": values.get(field, menu.Grade.DEFAULTS[field]),
				"slider": true,
				"span": menu.Grade.limits(field),
				"unit": " K" if field == "temperature" else "",
				"precision": precision,
				"reset_value": menu.Grade.DEFAULTS[field]
			},
			take_row()
		)
	_footer_buttons(
		[[GRADE_SAVE_DEFAULT, "Save as default"], [440, "Reset custom"]], UPPER_ACTION_Y
	)
	_footer_buttons(
		[
			[GRADE_PAGE_RESET, "Reset page", _grade_page_needs_reset()],
			[GRADE_CLEAR_FILE, "Clear this video's grade", state.get("has_file_color_grade", false)]
		]
	)


func _page_size(key: String) -> int:
	return PAGE_SIZE_REPEAT if key == "repeat" else PAGE_SIZE


func _list(key: String, state: Dictionary) -> void:
	if loop_scope != str(state.get("bookmark_scope", "")):
		loop_scope = str(state.get("bookmark_scope", ""))
		start_id = ""
	if key == "chapters":
		rows = preload("res://scripts/timeline_points.gd").chapter_rows(
			state.get("chapters", []), state.get("position_ms", 0)
		)
		if rows.is_empty():
			empty_message("No chapters")
	elif key == "repeat":
		var add := _button(
			827,
			I18n.t("Add bookmark"),
			Vector2(0, take_row(LIST_PITCH)),
			CONTENT_W,
			true,
			ROW_H,
			"bookmark_add"
		)
		_selected(add)
		rows = menu.BookmarkMenu.loop_rows(state, start_id)
	else:
		rows = menu.toolbar.rows()
	var size := _page_size(key)
	var pages := maxi(1, ceili(float(rows.size()) / size))
	page = clampi(page, 0, pages - 1)
	for slot in mini(size, rows.size() - page * size):
		var index := page * size + slot
		var item: Dictionary = rows[index]
		var y := take_row(LIST_PITCH)
		var label := str(item.label) if key == "chapters" else I18n.t(item.label)
		if item.has("position_ms"):
			label = menu._time(item.position_ms) + "   " + label
		elif item.has("a_ms"):
			label += "   " + menu._time(item.a_ms) + " – " + menu._time(item.b_ms)
		if key == "toolbar":
			list_button(
				ITEM + slot,
				("✓  " if item.value else "") + label,
				y,
				CONTENT_W - 2 * (ARROW_W + GAP)
			)
			_button(
				840 + slot,
				"↑",
				Vector2(X_RIGHT - 1.5 * ARROW_W - GAP, y),
				ARROW_W,
				item.value and index > 0,
				ROW_H
			)
			_button(
				850 + slot,
				"↓",
				Vector2(X_RIGHT - ARROW_W / 2, y),
				ARROW_W,
				item.value and index + 1 < menu.toolbar.buttons.size(),
				ROW_H
			)
		else:
			list_button(ITEM + slot, label, y)
	_footer_pager(828, 829, page + 1, pages)


func draw(key: String) -> void:
	var state: Dictionary = menu._state
	_panel(key)
	var ready := not bool(state.get("subtitle_loading", false))
	match key:
		"speed":
			_slider("Playback speed", "playback_speed", Vector3(.25, 3, .05), 1, "×", take_row(), 2)
			var speed := float(state.get("playback_speed", 1))
			_row(
				"Presets",
				{
					"key": "playback_speed",
					"value": speed,
					"compact": true,
					"choices":
					[
						{"value": .5, "label": "0.5×"},
						{"value": 1.0, "label": "1×"},
						{"value": 1.5, "label": "1.5×"},
						{"value": 2.0, "label": "2×"}
					]
				},
				take_row()
			)
			_footer_buttons([[menu.SPEED_RESET, "Restore 1×", not is_equal_approx(speed, 1)]])
		"audio":
			_choice("Audio", "audio_track", state.get("audio_options", []), take_row(), -1)
			_slider("Video volume", "gain_step", Vector3(-100, 100, 1), 0, "", take_row(), 0, true)
			_switch("Boost quiet sounds", "quiet_boost", take_row())
		"playback":
			_switch(state.get("skip_label", "Skip in this video"), "skip_range", take_row())
			_skip_row(true)
			_skip_row(false)
			var paused := not bool(state.get("playing", true))
			_footer_buttons([[822, "Previous frame", paused], [823, "Next frame", paused]])
		"sync":
			_slider(
				"Subtitle delay",
				"subtitle_delay_ms",
				Vector3(-60000, 60000, 100),
				0,
				" ms",
				take_row(),
				0,
				true
			)
			if state.get("secondary_sync", false):
				_slider(
					"Secondary delay",
					"secondary_delay_ms",
					Vector3(-60000, 60000, 100),
					0,
					" ms",
					take_row(),
					0,
					true
				)
			_slider(
				"Audio delay",
				"audio_delay_ms",
				Vector3(-10000, 10000, 50),
				0,
				" ms",
				take_row(),
				0,
				true
			)
			_footer_buttons(
				[
					[menu.SUBTITLE_LOAD, "Load subtitle file", ready],
					[
						menu.SUBTITLE_FORGET,
						"Forget subtitle file",
						ready and state.get("external_subtitle", false)
					]
				]
			)
		"screen":
			_screen()
		"picture":
			_picture(state)
		"ipd":
			_ipd(state)
		"color":
			_color(state)
		"passthrough":
			_switch("Chroma key", "chroma", take_row())
			_choice(
				"Key color",
				"chroma_preset",
				[{"value": "green", "label": "Green"}, {"value": "blue", "label": "Blue"}],
				take_row(),
				"green"
			)
			_slider(
				"Similarity", "chroma_similarity", Vector3(.05, .9, .005), .55, "", take_row(), 3
			)
			_slider(
				"Smoothness", "chroma_smoothness", Vector3(.01, .35, .005), .1, "", take_row(), 3
			)
			_slider("Despill", "chroma_despill", Vector3(0, 1, .005), .55, "", take_row(), 3)
			_footer_buttons(
				[
					[824, "Close window" if state.get("window", false) else "Window passthrough"],
					[825, "Draw window"]
				],
				UPPER_ACTION_Y
			)
			var available: bool = (
				int(state.get("geometry", 0)) != 0
				and not state.get("chroma", false)
				and not state.get("packed_alpha", false)
			)
			_footer_buttons([[826, "Temporary passthrough", available]])
		"appearance":
			_slider("Text size", "subtitle_size", Vector3(50, 200, 5), 100, "%", take_row(), 0)
			if not _bitmap():
				_row(
					"Text color",
					preload("res://scripts/caption_palette.gd").choices(
						int(state.get("subtitle_palette", 0))
					),
					take_row()
				)
			var presets := []
			for item in Style.PRESETS:
				presets.append({"value": item.value, "label": item.hint})
			_choice("Subtitle style", "subtitle_style", presets, take_row(), Style.DEFAULT)
			_switch("Text subtitle backdrop", "subtitle_backdrop", take_row())
			_slider(
				"Subtitle transparency",
				"subtitle_transparency",
				Vector3(0, 80, 5),
				0,
				"%",
				take_row(),
				0
			)
			_choice("Bilingual lines", "subtitle_line", Style.LINE_CHOICES, take_row(), 0)
		"caption_depth":
			_draw_position(state)
		"chapters", "repeat", "toolbar":
			_list(key, state)
		"info":
			var info_top := cursor_y + ROW_H / 2
			_row_card((info_top + INFO_BOTTOM) / 2, info_top - INFO_BOTTOM)
			menu._info = menu._label(
				info_text(), Vector3(X_LEFT + LABEL_PAD, info_top - LABEL_PAD, .004), 16
			)
			menu._info.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
			menu._info.vertical_alignment = VERTICAL_ALIGNMENT_TOP
			menu._info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
			menu._info.width = INFO_PIXELS
			var actions := [
				[menu.INFO_REFRESH, "Refresh device info", menu._enabled("capabilities")]
			]
			if state.get("sound_warning", false):
				actions.push_front([819, "Continue without sound"])
			_footer_buttons(actions)
	menu.choices.finish()


func _tool_action(target: int, key: String) -> bool:
	if target == 809 or (target >= TOOL_BASE and target < TOOL_BASE + Tools.size()):
		page = 0
		start_id = ""
		menu._toggle_popup("info" if target == 809 else Tools[target - TOOL_BASE])
	elif target >= 819 and target <= 827:
		menu.action_requested.emit(
			[
				"silent",
				"here_intro",
				"here_outro",
				"frame_back",
				"frame_forward",
				"window",
				"draw_window",
				"globe",
				"add_bookmark"
			][target - 819]
		)
	elif target == 828 or target == 829:
		page += 1 if target == 829 else -1
	elif target >= ITEM and target < 856:
		var index := page * _page_size(key) + (target - ITEM) % 10
		if index >= rows.size():
			return true
		var item: Dictionary = rows[index]
		if key == "toolbar":
			if target < 840:
				menu.toolbar.include_button(item.key, not item.value)
			else:
				menu.toolbar.move(item.key, index + (-1 if target < 850 else 1))
			menu.setting_requested.emit("toolbar", menu.toolbar.buttons.duplicate())
		elif key == "chapters":
			menu.seek_requested.emit(item.position_ms)
		elif item.operation == "select_a":
			start_id = item.payload.a
			page = 0
		else:
			start_id = ""
			menu.loop_requested.emit(item.operation, item.payload, item.scope)
	else:
		return false
	menu.refresh()
	return true


func info_text() -> String:
	var lines := PackedStringArray()
	if not str(menu._state.get("error", "")).is_empty():
		lines.append(str(menu._state.error))
		var detail := str(menu._state.get("error_detail", ""))
		if not detail.is_empty():
			lines.append(detail)
		return _bounded_info("\n".join(lines))
	var stats: Dictionary = menu._state.get("network", {})
	if not stats.is_empty():
		lines.append(
			(
				I18n.t("Read speed")
				+ "  %.2f MiB/s" % (float(stats.get("read_bytes_per_second", 0)) / 1048576.0)
			)
		)
		var buffer: Variant = stats.get("buffer", {})
		var amount := float(buffer.get("cached_bytes", 0)) if buffer is Dictionary else 0.0
		lines.append(
			(
				I18n.t("Buffer")
				+ "  %.1f / %d MiB" % [amount / 1048576.0, int(stats.get("network_cache_mib", 0))]
			)
		)
	for line in menu._info_text().split("\n"):
		lines.append(menu._fit_title(line, "", CONTENT_W - 2 * LABEL_PAD, 16))
	return _bounded_info("\n".join(lines))


# Leave room for both actions even when a decoder supplies a long diagnostic.
func _bounded_info(text: String) -> String:
	var fits := func(value: String) -> bool:
		return (
			(
				(
					menu
					. ui_font()
					. get_multiline_string_size(
						value,
						HORIZONTAL_ALIGNMENT_LEFT,
						INFO_PIXELS,
						16,
						-1,
						(
							TextServer.BREAK_MANDATORY
							| TextServer.BREAK_WORD_BOUND
							| TextServer.BREAK_ADAPTIVE
						)
					)
					. y
				)
				* .0012
			)
			<= .33
		)
	if fits.call(text):
		return text
	var low := 0
	var high := text.length()
	while low < high:
		var mid := (low + high + 1) / 2
		if fits.call(text.left(mid) + "…"):
			low = mid
		else:
			high = mid - 1
	return text.left(low) + "…"


func refresh_values() -> void:
	var grades: Dictionary = menu._state.get("grade_values", menu.Grade.DEFAULTS)
	for target in menu.choices.sliders:
		if int(menu.choices.capture.get("target", -1)) == target:
			continue
		var key: String = menu.choices.targets[target].key
		if menu._state.has(key):
			menu.choices._refresh_slider(target, float(menu._state[key]))
		elif grades.has(key):
			menu.choices._refresh_slider(target, float(grades[key]))
	for button in menu._buttons:
		if button.target == GRADE_PAGE_RESET:
			button.enabled = _grade_page_needs_reset()
			button.node.visible = true
			button.node.get_child(0).modulate = button.foreground if button.enabled else menu.MUTED
		if button.target == menu.SPEED_RESET:
			button.enabled = not is_equal_approx(float(menu._state.get("playback_speed", 1)), 1)
			button.node.visible = true
			button.node.get_child(0).modulate = button.foreground if button.enabled else menu.MUTED


func _grade_page_needs_reset() -> bool:
	var page := clampi(menu._grade_page, 0, GRADE_PAGES.size() - 1)
	var values: Dictionary = menu._state.get("grade_values", menu.Grade.DEFAULTS)
	return (
		menu._state.get("has_video", false)
		and GRADE_PAGES[page].any(
			func(key):
				return not is_equal_approx(
					float(values.get(key, menu.Grade.DEFAULTS[key])), menu.Grade.DEFAULTS[key]
				),
		)
	)


func action(target: int) -> bool:
	var key: String = menu._quick_open
	if _tool_action(target, key):
		return true
	var adjustment := ""
	var value: Variant = 0.0
	if key == "screen" and target in [SCREEN_SAVE_DEFAULT, SCREEN_GRID]:
		adjustment = "screen_save_default" if target == SCREEN_SAVE_DEFAULT else "screen_grid"
		value = true
	elif key == "screen" and target in [ROTATE_LEFT, ROTATE_RIGHT]:
		adjustment = "flat_quarter_turn"
		value = -1 if target == ROTATE_LEFT else 1
	elif key == "speed" and target == menu.SPEED_RESET:
		adjustment = "playback_speed"
		value = 1.0
	elif key == "sync" and target in [menu.SUBTITLE_DELAY_RESET, menu.AUDIO_DELAY_RESET]:
		adjustment = (
			"subtitle_delay_ms" if target == menu.SUBTITLE_DELAY_RESET else "audio_delay_ms"
		)
	elif key == "ipd" and target == menu.EYE_SWAP:
		menu.action_requested.emit("eyes")
	elif key == "ipd" and target == menu.ALIGNMENT_RESET:
		adjustment = "stereo_reset"
		value = true
	elif key == "color" and target in [GRADE_PREVIOUS, GRADE_NEXT]:
		menu._grade_page = clampi(
			menu._grade_page + (-1 if target == GRADE_PREVIOUS else 1), 0, GRADE_PAGES.size() - 1
		)
	elif key == "color" and target == 440:
		adjustment = "grade_reset"
		value = true
	elif key == "color" and target == GRADE_SAVE_DEFAULT:
		adjustment = "grade_default"
		value = true
	elif key == "color" and target == GRADE_CLEAR_FILE:
		adjustment = "grade_clear_file"
		value = true
	elif key == "color" and target == GRADE_PAGE_RESET:
		if not _grade_page_needs_reset():
			return true
		adjustment = "grade_reset_fields"
		value = GRADE_PAGES[clampi(menu._grade_page, 0, GRADE_PAGES.size() - 1)].duplicate()
	elif key == "info" and target == menu.INFO_REFRESH:
		menu.action_requested.emit("capabilities")
	else:
		return false
	if not adjustment.is_empty():
		menu.adjustment_requested.emit(adjustment, value)
		menu.adjustment_committed.emit()
	menu.refresh()
	return true


func draw_active() -> void:
	menu._reset_popup_fields()
	menu.bookmarks.draw_popup()
	if not menu._quick_open.is_empty():
		draw_quick()
	if menu._mode_open:
		draw_modes()
	if menu._subtitle_open:
		draw_subtitles()
	menu._bar_drawn = menu._bar_key()


## Compact controls share the normal setting/adjustment signals and persistence.
func draw_quick() -> void:
	if not menu._state.get("has_video", false) and menu._quick_open != "info":
		menu._quick_open = ""
		return
	if menu._quick_open == "queue":
		menu.queue_menu.draw()
	else:
		menu.playback_popups.draw(menu._quick_open)


func subtitle_tracks() -> Array:
	var tracks: Array = menu._state.get("subtitle_options", [])
	if menu._subtitle_secondary:
		return tracks.filter(func(track): return track.get("codec", "") != "hdmv_pgs_subtitle")
	return tracks


func subtitle_label(track: Dictionary) -> String:
	var title := str(track.get("title", "")).strip_edges()
	if title.is_empty():
		title = str(track.get("language", "")).strip_edges()
	if title.is_empty():
		title = I18n.t("Subtitles") + " %d" % int(track.id)
	var codec := str(track.get("codec", "")).to_upper().replace("SUBRIP", "SRT").replace(
		"WEBVTT", "VTT"
	)
	return menu._fit_title(
		title.replace("\n", " "),
		" · " + (I18n.t("Encoding invalid") if track.get("encoding_invalid", false) else codec),
		0.76,
		20
	)


func _bitmap() -> bool:
	if menu._state.get("primary_bitmap", false):
		return true
	var primary := int(menu._state.get("primary_subtitle_id", 0))
	for track in menu._state.get("subtitle_options", []):
		if int(track.id) == primary and track.get("codec") == "hdmv_pgs_subtitle":
			return true
	return false


func _draw_position(state: Dictionary) -> void:
	var eye := SubtitleDepth.eye_row(state.get("subtitle_eye", 0))
	if immersive_subtitles():
		var direction := int(state.get("subtitle_direction", 0))
		_row(
			"Distance",
			SubtitleDepth.slider_row("subtitle_distance", state.get("subtitle_distance", 5.0)),
			take_row()
		)
		_row(
			"Horizontal position" if direction == 1 else "Subtitle position",
			SubtitleDepth.slider_row("subtitle_position", state.get("subtitle_position", 0.0)),
			take_row()
		)
		_switch("Follow view", "subtitle_follow_view", take_row())
		_row(
			"Subtitle depth",
			SubtitleDepth.mode_row(state.get("subtitle_depth_mode", 0)),
			take_row()
		)
		_row("Subtitle direction", SubtitleDepth.direction_row(direction), take_row())
		_row("Subtitle eye", eye, take_row())
		return
	var bitmap := _bitmap()
	var position := float(state.get("subtitle_flat_position", 0))
	_row(
		"Vertical position",
		{
			"key": "subtitle_flat_position",
			"enabled": bitmap or not state.get("subtitle_below_screen", false),
			"display_value": "%.0f%%" % position,
			"value": position,
			"slider": true,
			"span": Vector3(0, 100, 1),
			"unit": "%",
			"reset_value": 0.0
		},
		take_row()
	)
	if not bitmap:
		_switch("Subtitles below screen", "subtitle_below_screen", take_row())
	_row("Subtitle eye", eye, take_row())
	_slider(
		"Subtitle pop-out", "subtitle_pop_out", SubtitleDepth.POP_OUT_SPAN, 0, "%", take_row(), 0
	)
	_choice("PGS tint", "subtitle_tint", Style.PGS_PRESETS, take_row(), "original")


func draw_subtitles() -> void:
	_panel("subtitles")
	var state: Dictionary = menu._state
	var bitmap := _bitmap()
	var available: bool = state.get("dual_subtitles_available", false) and not bitmap
	var dual: bool = available and state.get("dual_subtitles", false)
	if not dual:
		menu._subtitle_secondary = false
	var encoding: Dictionary = state.get(
		"secondary_subtitle_encoding_row" if menu._subtitle_secondary else "subtitle_encoding_row",
		{}
	)
	visible_tracks = 2 if dual or not encoding.is_empty() else menu.SUBTITLE_ROWS
	var tracks := subtitle_tracks()
	var last := maxi(0, tracks.size() - visible_tracks)
	menu._subtitle_offset = clampi(menu._subtitle_offset, 0, last)
	_row(
		"PGS: primary subtitle only" if bitmap else "Dual subtitles",
		{
			"key": "dual_subtitles",
			"value": dual,
			"enabled": available,
			"choices": [{"value": false, "label": "Off"}, {"value": true, "label": "On"}]
		},
		take_row()
	)
	if dual:
		_segments(
			"subtitle_target",
			menu._subtitle_secondary,
			[
				{"value": false, "label": "Primary subtitle"},
				{"value": true, "label": "Secondary subtitle"}
			]
		)
	var first := take_row()
	var width := CONTENT_W - (ARROW_W + GAP if last > 0 else 0.0)
	subtitle_row(menu.SUBTITLE_ROW, 0, I18n.t("Off"), first, width)
	var y := first
	for index in range(
		menu._subtitle_offset, mini(tracks.size(), menu._subtitle_offset + visible_tracks)
	):
		y = take_row()
		var track: Dictionary = tracks[index]
		subtitle_row(menu.SUBTITLE_ROW + index + 1, int(track.id), subtitle_label(track), y, width)
	if last > 0:
		var x := X_RIGHT - ARROW_W / 2
		_button(menu.SUBTITLE_UP, "↑", Vector2(x, first), ARROW_W, menu._subtitle_offset > 0, ROW_H)
		_button(
			menu.SUBTITLE_DOWN, "↓", Vector2(x, y), ARROW_W, menu._subtitle_offset < last, ROW_H
		)
	if not encoding.is_empty():
		_row("Encoding (reopen video)", encoding, take_row())
	_footer_buttons(
		[
			[menu.SUBTITLE_LOAD, "Load subtitle file", not state.get("subtitle_loading", false)],
			[menu.SYNC_SETTINGS, "Synchronization"]
		]
	)
	menu.choices.finish()


func immersive_subtitles() -> bool:
	return menu._state.get("has_video", false) and int(menu._state.get("geometry", 0)) != 0


func subtitle_row(target: int, id: int, text: String, y: float, width: float) -> void:
	menu._subtitle_ids[target] = id
	var enabled: bool = (
		not menu._subtitle_secondary
		or (
			menu._state.get("dual_subtitles", false)
			and (id == 0 or id != int(menu._state.get("primary_subtitle_id", 0)))
		)
	)
	var selected := (
		id
		== int(
			menu._state.get(
				"secondary_subtitle_track" if menu._subtitle_secondary else "subtitle_track", 0
			)
		)
	)
	var button := list_button(target, text, y, width, enabled, selected)
	if selected:
		menu._icon("check", Vector3(width / 2 - .035, 0, .004), .029, menu.ACCENT, button.node)


func supports_half_layouts() -> bool:
	return true


func _tiles(
	title: String, base: int, items: Array, selected: int, gap: float, height: float
) -> void:
	const LABEL_SPACE := .036
	const SECTION_GAP := .050
	var heading := _text(I18n.t(title), X_LEFT, cursor_y, CONTENT_W, 16)
	heading.font = menu.ui_font_bold()
	heading.modulate = menu.MUTED
	var y := take_row(LABEL_SPACE + height + SECTION_GAP) - LABEL_SPACE - height / 2
	var width := (CONTENT_W - gap * (items.size() - 1)) / items.size()
	for i in items.size():
		var item: Array = items[i]
		var target: int = base + item[0]
		var centre := Vector2(X_LEFT + width / 2 + i * (width + gap), y)
		var icon: String = item[2] if item.size() > 2 else ""
		menu._button(
			target,
			menu._fit_title(I18n.t(item[1]), "", width - .024, 17),
			centre,
			Vector2(width, height),
			true,
			icon
		)
		var button: Dictionary = menu._buttons.back()
		_glass(button.node)
		button.base_color = menu.CARD
		button.node.get_child(0).font_size = 17
		if item[0] == selected:
			_selected(button)
			if not icon.is_empty():
				button.node.get_child(1).material_override.albedo_color = menu.ACCENT
				menu._lit_modes[target] = true


func draw_modes() -> void:
	_panel("mode")
	menu._lit_modes = {}
	var state: Dictionary = menu._state
	var geometry := int(state.get("geometry", 0))
	_tiles(
		"Projection",
		menu.MODE_PROJECTION,
		[
			[0, "Flat", "screen"],
			[1, "180°", "dome"],
			[3, "360°", "panorama"],
			[2, "Fisheye", "fisheye"]
		],
		geometry,
		.017,
		.12
	)
	var layout := 0
	if state.get("stereo", false):
		var half: bool = state.get("stereo_half", false)
		layout = (6 if half else 4) if state.get("top_bottom", false) else (5 if half else 1)
	_tiles(
		"Stereo",
		menu.MODE_STEREO,
		[
			[0, "2D", "screen"],
			[1, "3D SBS", "stereo"],
			[5, "Half SBS", "stereo"],
			[4, "3D TB", "stacked"],
			[6, "Half TB", "stacked"]
		],
		layout,
		.015,
		.12
	)
	if geometry == 2:
		var lenses := []
		for i in menu.LENS_FOVS.size():
			lenses.append([i, "%d°" % menu.LENS_FOVS[i]])
		_tiles(
			"Lens FOV",
			menu.MODE_LENS,
			lenses,
			menu.LENS_FOVS.find(int(state.get("fisheye_fov", 180))),
			.017,
			ROW_H
		)
	_footer_buttons([[menu.MODE_STEREO + 7, "Auto detect", true, "refresh"]])
	var lock: Dictionary = state.get("mode_lock", {})
	if lock.is_empty():
		return
	var locked := [
		menu.MODE_PROJECTION + int(lock.geometry),
		menu.MODE_STEREO + [0, 1, 4, 5, 6][int(lock.layout)]
	]
	for button in menu._buttons:
		if button.target in locked:
			var half: Vector2 = button.rect.size / 2
			menu._icon(
				"lock", Vector3(half.x - .022, half.y - .022, .005), .026, menu.ACCENT, button.node
			)


func draw_adjustments() -> void:
	menu._quick_open = {"sync": "sync", "stereo_view": "ipd", "color_grade": "color"}.get(
		menu._adjustment, ""
	)
	menu._adjustment = ""
	menu.section = 0
	menu._draw_bar()
