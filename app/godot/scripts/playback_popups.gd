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
	["mode", "screen", "picture", "ipd"],
	["color", "passthrough"],
	["subtitles", "appearance", "caption_depth"],
	["info", "chapters", "repeat", "toolbar"]
]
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
	var width := .92 / tabs.size()
	var y := top - .046
	var strip: MeshInstance3D = menu._quad(
		Vector2(.93, .073), Vector3(-.045, y, .0015), Color(menu.TILE, .65), 10
	)
	strip.material_override.set_shader_parameter("corner_radius", .032)
	menu.add_child(strip)
	menu._decorations.append(strip)
	for i in tabs.size():
		var tab: String = tabs[i]
		var target := tab_target(tab)
		menu._control_button(
			target, I18n.t(TAB_LABELS[tab]), Vector2(-.505 + (i + .5) * width, y), width - .006
		)
		var button: Dictionary = menu._buttons.back()
		button.base_color = menu.SELECTED if tab == key else Color(menu.TILE, 0)
		button.fixed_current = tab == key
		button.node.material_override.set_shader_parameter("corner_radius", .025)
	menu._glyph(menu.QUICK_CLOSE, "close", Vector2(.47, y), .06, true, I18n.t("Close"))


func _panel(height: float) -> float:
	var top := 0.285 + height
	var panel: MeshInstance3D = menu._quad(
		Vector2(1.12, height), Vector3(0, 0.285 + height / 2, 0.001), Color(menu.PANEL, 0.96), 10
	)
	panel.material_override.set_shader_parameter("corner_radius", 0.036)
	menu.add_child(panel)
	menu._decorations.append(panel)
	_tabs(menu._quick_open, top)
	menu.choices.bounds = Vector2(0.30, top - 0.09)
	return top - 0.13


func _row(title: String, field: Dictionary, y: float) -> void:
	var label: Label3D = menu._label(
		menu._fit_title(menu.I18n.t(title), "", 0.35, 16), Vector3(-0.49, y, 0.004), 16
	)
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	menu.choices.field(null, field, Vector2(0.22, y), 0.64)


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


func _button(
	target: int, title: String, centre: Vector2, width: float, enabled: bool = true
) -> void:
	menu._control_button(target, menu.I18n.t(title), centre, width, enabled)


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


func _draw_tools(key: String) -> void:
	var state: Dictionary = menu._state
	var y := _panel(
		(
			{
				"audio": .36,
				"playback": .57,
				"appearance": .39,
				"caption_depth": .39,
				"passthrough": .79
			}
			. get(key, .91)
		)
	)
	match key:
		"audio":
			_choice("Audio", "audio_track", state.get("audio_options", []), y, -1)
			_slider("Video volume", "gain_step", Vector3(-100, 100, 1), 0, "", y - 0.08, 0, true)
			_switch("Boost quiet sounds", "quiet_boost", y - 0.16)
		"playback":
			_switch(state.get("skip_label", "Skip in this video"), "skip_range", y)
			for i in 2:
				var line := y - 0.08 - i * 0.14
				_slider(
					"Skip intro" if i == 0 else "Skip outro",
					"skip_intro" if i == 0 else "skip_outro",
					Vector3(0, 300, 1),
					0,
					" s",
					line,
					0
				)
				_button(
					820 + i,
					"Set here",
					Vector2(0.26, line - 0.068),
					0.36,
					state.get("intro_here" if i == 0 else "outro_here", -1) >= 0
				)
			_button(
				822,
				"Previous frame",
				Vector2(-0.25, y - 0.38),
				0.45,
				not state.get("playing", true)
			)
			_button(
				823, "Next frame", Vector2(0.25, y - 0.38), 0.45, not state.get("playing", true)
			)
		"picture":
			_switch("Flip horizontally", "mirror_h", y)
			_switch("Flip vertically", "mirror_v", y - 0.08)
			if int(state.get("geometry", 0)) == 0:
				_choice(
					"Per-eye aspect", "video_aspect_preset", Aspect.choices(), y - 0.16, "original"
				)
				_slider("Fine ratio", "video_aspect_factor", Aspect.LIMITS, 1, "×", y - 0.24, 3)
				_choice(
					"Crop black bars",
					"crop_mode",
					[
						{"value": "off", "label": "Off"},
						{"value": "auto", "label": "Auto"},
						{"value": "manual", "label": "Manual"}
					],
					y - 0.32,
					"off"
				)
				if state.get("crop_mode", "off") == "manual":
					for i in 4:
						_slider(
							["Left", "Top", "Right", "Bottom"][i],
							["crop_left", "crop_top", "crop_right", "crop_bottom"][i],
							Vector3(0, 0.8, 0.001),
							0,
							"",
							y - 0.4 - 0.075 * i,
							3
						)
			else:
				_switch("Space lock", "space_lock", y - 0.16)
				_slider(
					"Lock distance",
					"lock_distance",
					preload("res://scripts/space_lock_menu.gd").DISTANCE,
					1,
					" m",
					y - 0.24,
					2
				)
				_slider("Depth / zoom", "view_zoom", Vector3(-0.5, 3, 0.01), 0, "", y - 0.32, 2)
			_switch("Lock hand gestures", "viewing_lock", y - 0.70)
		"passthrough":
			_switch("Chroma key", "chroma", y)
			_choice(
				"Key color",
				"chroma_preset",
				[{"value": "green", "label": "Green"}, {"value": "blue", "label": "Blue"}],
				y - 0.08,
				"green"
			)
			_slider(
				"Similarity", "chroma_similarity", Vector3(0.05, 0.9, 0.005), 0.55, "", y - 0.16, 3
			)
			_slider(
				"Smoothness", "chroma_smoothness", Vector3(0.01, 0.35, 0.005), 0.1, "", y - 0.24, 3
			)
			_slider("Despill", "chroma_despill", Vector3(0, 1, 0.005), 0.55, "", y - 0.32, 3)
			_button(
				824,
				"Close window" if state.get("window", false) else "Window passthrough",
				Vector2(0, y - 0.43),
				0.74
			)
			_button(825, "Draw window", Vector2(0, y - 0.51), 0.74)
			_button(
				826,
				"Temporary passthrough",
				Vector2(0, y - 0.59),
				0.74,
				(
					int(state.get("geometry", 0)) != 0
					and not state.get("chroma", false)
					and not state.get("packed_alpha", false)
				)
			)
		"appearance":
			var presets := []
			for item in Style.PRESETS:
				presets.append({"value": item.value, "label": item.hint})
			_choice("Subtitle style", "subtitle_style", presets, y, Style.DEFAULT)
			_switch("Text subtitle backdrop", "subtitle_backdrop", y - 0.09)
			_choice("Bilingual lines", "subtitle_line", Style.LINE_CHOICES, y - 0.18, 0)
		"caption_depth":
			_row("Subtitle eye", SubtitleDepth.eye_row(state.get("subtitle_eye", 0)), y)
			_slider(
				"Subtitle pop-out",
				"subtitle_pop_out",
				SubtitleDepth.POP_OUT_SPAN,
				0,
				"%",
				y - 0.09,
				0
			)
			_choice("PGS tint", "subtitle_tint", Style.PGS_PRESETS, y - 0.18, "original")
		"chapters", "repeat", "toolbar":
			if loop_scope != str(state.get("bookmark_scope", "")):
				loop_scope = str(state.get("bookmark_scope", ""))
				start_id = ""
			if key == "chapters":
				rows = preload("res://scripts/timeline_points.gd").chapter_rows(
					state.get("chapters", []), state.get("position_ms", 0)
				)
			elif key == "repeat":
				_button(827, "Add bookmark", Vector2(0, y), 0.65)
				y -= 0.09
				rows = menu.BookmarkMenu.loop_rows(state, start_id)
			else:
				rows = menu.toolbar.rows()
			page = clampi(page, 0, maxi(0, (rows.size() - 1) / 6))
			for index in range(page * 6, mini(page * 6 + 6, rows.size())):
				var item: Dictionary = rows[index]
				var label := str(item.label) if key == "chapters" else I18n.t(item.label)
				if item.has("position_ms"):
					label = menu._time(item.position_ms) + "   " + label
				elif item.has("a_ms"):
					label += "   " + menu._time(item.a_ms) + " – " + menu._time(item.b_ms)
				var line := y - (index % 6) * 0.085
				if key == "toolbar":
					_button(
						ITEM + index % 6,
						("✓  " if item.value else "") + label,
						Vector2(-0.1, line),
						0.74
					)
					_button(
						840 + index % 6, "↑", Vector2(0.35, line), 0.09, item.value and index > 0
					)
					_button(
						850 + index % 6,
						"↓",
						Vector2(0.46, line),
						0.09,
						item.value and index + 1 < menu.toolbar.buttons.size()
					)
				else:
					_button(
						ITEM + index % 6,
						menu._fit_title(label, "", 0.91, 16),
						Vector2(0, line),
						0.98
					)
			_button(828, "‹", Vector2(0.24, 0.35), 0.13, page > 0)
			_button(829, "›", Vector2(0.40, 0.35), 0.13, (page + 1) * 6 < rows.size())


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
		var index := page * 6 + (target - ITEM) % 10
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


func draw(key: String) -> void:
	if key in ["audio", "caption_depth"] or key in Tools:
		_draw_tools(key)
		menu.choices.finish()
		return
	match key:
		"screen":
			var y := _panel(1.0)
			var presets: Array = []
			for item in preload("res://scripts/screen_presets.gd").ITEMS:
				presets.append({"value": item.id, "label": item.title, "hint": item.detail})
			_row(
				"Screen preset",
				{
					"key": "screen_preset",
					"value": menu._state.get("screen_preset", ""),
					"choices": presets
				},
				y
			)
			_slider("Distance", "screen_distance", Vector3(0.1, 50, 0.05), 2, " m", y - 0.09, 2)
			_slider("Size", "screen_scale", Vector3(5, 3000, 5), 100, "%", y - 0.18, 0)
			_slider("Eye level", "screen_eye_level", Vector3(0, 1, 0.05), 0.5, "", y - 0.27, 2)
			_row(
				"Curvature",
				{
					"key": "screen_curve",
					"value": menu._state.get("screen_curve", 0),
					"choices":
					[
						{"value": 0.0, "label": "Off"},
						{"value": 0.35, "label": "Slight"},
						{"value": 0.7, "label": "Medium"},
						{"value": 1.0, "label": "Surround"}
					]
				},
				y - 0.36
			)
			_row(
				"Fix viewing defaults",
				{
					"key": "screen_fixed",
					"value": menu._state.get("screen_fixed", false),
					"choices": [{"value": false, "label": "Off"}, {"value": true, "label": "On"}]
				},
				y - 0.45
			)
			var rotation_y := y - 0.56
			var tools_y := rotation_y - 0.10
			_button(ROTATE_LEFT, "Rotate 90° left", Vector2(-0.26, rotation_y), 0.48)
			_button(ROTATE_RIGHT, "Rotate 90° right", Vector2(0.26, rotation_y), 0.48)
			_button(SCREEN_SAVE_DEFAULT, "Save as default", Vector2(-0.26, tools_y), 0.48)
			_button(SCREEN_GRID, "Positioning grid", Vector2(0.26, tools_y), 0.48)
			_switch("Lock screen edits", "edit_locked", y - 0.77)
		"speed":
			var y := _panel(0.33)
			_slider("Playback speed", "playback_speed", Vector3(0.25, 3, 0.05), 1, "×", y, 2)
			menu.choices.field(
				null,
				{
					"key": "playback_speed",
					"value": menu._state.get("playback_speed", 1.0),
					"compact": true,
					"choices":
					[
						{"value": 0.5, "label": "0.5×"},
						{"value": 1.0, "label": "1×"},
						{"value": 1.5, "label": "1.5×"},
						{"value": 2.0, "label": "2×"}
					]
				},
				Vector2(0, y - 0.08),
				1.0
			)
			_button(
				menu.SPEED_RESET,
				"Restore 1×",
				Vector2(0, 0.335),
				0.40,
				not is_equal_approx(float(menu._state.get("playback_speed", 1)), 1)
			)
		"sync":
			var y := _panel(0.50)
			_slider(
				"Subtitle delay",
				"subtitle_delay_ms",
				Vector3(-60000, 60000, 100),
				0,
				" ms",
				y,
				0,
				true
			)
			if menu._state.get("secondary_sync", false):
				_slider(
					"Secondary delay",
					"secondary_delay_ms",
					Vector3(-60000, 60000, 100),
					0,
					" ms",
					y - 0.085,
					0,
					true
				)
			_slider(
				"Audio delay",
				"audio_delay_ms",
				Vector3(-10000, 10000, 50),
				0,
				" ms",
				y - 0.17,
				0,
				true
			)
			menu._label(menu.I18n.t("Positive: later · Negative: earlier"), Vector3(0, y - 0.24, 0.004), 14).modulate = (
				menu.MUTED
			)
			_button(
				menu.SUBTITLE_LOAD,
				"Load subtitle file",
				Vector2(-0.26, 0.335),
				0.49,
				not menu._state.get("subtitle_loading", false)
			)
			_button(
				menu.SUBTITLE_FORGET,
				"Forget subtitle file",
				Vector2(0.26, 0.335),
				0.49,
				(
					menu._state.get("external_subtitle", false)
					and not menu._state.get("subtitle_loading", false)
				)
			)
		"ipd":
			var stereo: bool = menu._enabled("stereo_view")
			var focus: bool = (
				stereo
				and int(menu._state.get("geometry", 0)) != 0
				and int(menu._state.get("viewing_eye", 0)) == 0
			)
			var y := _panel(0.89 if focus else (0.49 if stereo else 0.23))
			if stereo:
				var modes: Array = []
				for i in menu.StereoView.MODES.size():
					modes.append({"value": i, "label": menu.StereoView.MODES[i]})
				menu.choices.field(
					null,
					{
						"key": "viewing_eye",
						"value": menu._state.get("viewing_eye", 0),
						"choices": modes,
						"compact": true
					},
					Vector2(0, y),
					1.0
				)
				_button(
					menu.EYE_SWAP,
					menu.I18n.t("Swap eyes") + "  " + menu._caption("eyes"),
					Vector2(0, y - 0.08),
					0.60,
					menu._enabled("eyes")
				)
				if int(menu._state.get("viewing_eye", 0)) == 0:
					_slider(
						"IPD compensation",
						"stereo_horizontal",
						Vector3(
							(
								-10.0
								if int(menu._state.get("geometry", 0)) != 0
								else -menu.StereoView.LIMIT
							),
							(
								10.0
								if int(menu._state.get("geometry", 0)) != 0
								else menu.StereoView.LIMIT
							),
							menu.StereoView.STEP
						),
						0,
						"%",
						y - 0.16,
						2,
						true
					)
					_slider(
						"Vertical alignment",
						"stereo_vertical",
						Vector3(
							-menu.StereoView.LIMIT, menu.StereoView.LIMIT, menu.StereoView.STEP
						),
						0,
						"%",
						y - 0.235,
						2,
						true
					)
					if focus:
						_row(
							"Stereo focus",
							{
								"key": "stereo_focus_mode",
								"value": menu._state.get("stereo_focus_mode", 0),
								"choices":
								[
									{"value": 0, "label": "Off"},
									{"value": 1, "label": "Auto"},
									{"value": 2, "label": "Manual"}
								]
							},
							y - 0.31
						)
						if int(menu._state.get("stereo_focus_mode", 0)) == 2:
							_slider(
								"Focus distance",
								"stereo_focus",
								Vector3(0.3, 50, 0.1),
								1.5,
								" m",
								y - 0.395
							)
						if int(menu._state.get("geometry", 0)) in [1, 2]:
							_slider(
								"Stereo size",
								"stereo_size",
								menu.StereoView.SIZE,
								0,
								"",
								y - 0.48,
								0,
								true
							)
						if int(menu._state.get("geometry", 0)) == 1:
							_switch("Auto vertical alignment", "auto_vertical", y - 0.56)
					_button(menu.ALIGNMENT_RESET, "Reset alignment", Vector2(0, 0.335), 0.45)
				else:
					menu._label(menu.I18n.t("Same view in both eyes"), Vector3(0, y - 0.18, 0.004), 17).modulate = (
						menu.MUTED
					)
			else:
				menu._label(menu._fit_title(menu.I18n.t("Select a stereo video layout to adjust IPD."), "", 1.0, 16), Vector3(0, y, 0.004), 16).modulate = (
					menu.MUTED
				)
		"color":
			var y := _panel(0.75)
			_row(
				"HDR to SDR",
				{
					"key": "hdr_to_sdr",
					"value": menu._state.get("hdr_to_sdr", false),
					"choices": [{"value": false, "label": "Off"}, {"value": true, "label": "On"}]
				},
				y
			)
			y -= 0.1
			var options: Array = []
			for name in menu.Grade.PRESETS:
				options.append({"value": name, "label": name})
			menu.choices.field(
				null,
				{
					"key": "grade_preset",
					"value": menu._state.get("color_grade", {}).get("preset", "Original"),
					"choices": options,
					"compact": true
				},
				Vector2(0, y),
				1.0
			)
			var page: int = clampi(menu._grade_page, 0, GRADE_PAGES.size() - 1)
			_button(GRADE_PREVIOUS, "‹", Vector2(-0.46, y - 0.08), 0.08, page > 0)
			menu._label(
				menu.I18n.t(GRADE_TITLES[page]) + " · %d / %d" % [page + 1, GRADE_PAGES.size()],
				Vector3(0, y - 0.08, 0.004),
				16
			)
			_button(GRADE_NEXT, "›", Vector2(0.46, y - 0.08), 0.08, page + 1 < GRADE_PAGES.size())
			var values: Dictionary = menu._state.get("grade_values", menu.Grade.DEFAULTS)
			for i in GRADE_PAGES[page].size():
				var field: String = GRADE_PAGES[page][i]
				_row(
					menu.Grade.NAMES[field],
					{
						"key": field,
						"value": values.get(field, menu.Grade.DEFAULTS[field]),
						"slider": true,
						"logarithmic": key in ["screen_distance", "screen_scale"],
						"span": menu.Grade.limits(field),
						"unit": " K" if field == "temperature" else "",
						"precision":
						(
							0
							if field in ["temperature", "tint"]
							else (3 if field.ends_with("offset") else 2)
						),
						"reset_value": menu.Grade.DEFAULTS[field]
					},
					y - 0.16 - i * 0.075
				)
			_button(
				GRADE_PAGE_RESET,
				"Reset page",
				Vector2(-0.26, 0.335),
				0.46,
				_grade_page_needs_reset()
			)
			_button(GRADE_SAVE_DEFAULT, "Save as default", Vector2(-0.26, 0.415), 0.46)
			_button(440, "Reset custom", Vector2(0.26, 0.415), 0.46)
			_button(
				GRADE_CLEAR_FILE,
				"Clear this video's grade",
				Vector2(0.26, 0.335),
				0.46,
				menu._state.get("has_file_color_grade", false)
			)
		"info":
			var y := _panel(0.60)
			menu._info = menu._label(info_text(), Vector3(-0.49, y + 0.025, 0.004), 16)
			menu._info.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
			menu._info.vertical_alignment = VERTICAL_ALIGNMENT_TOP
			menu._info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
			menu._info.width = 800
			if menu._state.get("sound_warning", false):
				_button(819, "Continue without sound", Vector2(0, .405), .84)
			else:
				_button(menu.BROWSE, "Library", Vector2(0, 0.405), 0.5)
			_button(
				menu.INFO_REFRESH,
				"Refresh device info",
				Vector2(0, 0.335),
				0.65,
				menu._enabled("capabilities")
			)
	menu.choices.finish()


func info_text() -> String:
	var lines := PackedStringArray()
	if not str(menu._state.get("error", "")).is_empty():
		lines.append(str(menu._state.error))
		var detail := str(menu._state.get("error_detail", ""))
		# Let Label3D wrap complete diagnostics rather than silently ellipsizing them.
		if not detail.is_empty():
			lines.append(detail)
		return "\n".join(lines)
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
		lines.append(menu._fit_title(line, "", 1.0, 16))
	return "\n".join(lines)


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
			button.node.visible = button.enabled
			button.node.get_child(0).modulate = button.foreground if button.enabled else menu.MUTED
		if button.target == menu.SPEED_RESET:
			button.enabled = not is_equal_approx(float(menu._state.get("playback_speed", 1)), 1)
			button.node.visible = button.enabled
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


func subtitle_controls() -> Array:
	var rows: Array = []
	var primary := int(menu._state.get("primary_subtitle_id", 0))
	var bitmap := false
	for track in subtitle_tracks():
		if int(track.id) == primary and track.get("codec") == "hdmv_pgs_subtitle":
			bitmap = not menu._subtitle_secondary
			break
	var encoding: Dictionary = menu._state.get(
		"secondary_subtitle_encoding_row" if menu._subtitle_secondary else "subtitle_encoding_row",
		{}
	)
	if not encoding.is_empty():
		rows.append({"title": "Encoding (reopen video)", "field": encoding})
	rows.append(
		{
			"title": "Subtitle transparency",
			"field":
			{
				"key": "subtitle_transparency",
				"value": menu._state.get("subtitle_transparency", 0.0),
				"slider": true,
				"span": Vector3(0, 80, 5),
				"unit": "%",
				"reset_value": 0.0
			}
		}
	)
	if immersive_subtitles():
		rows.append(
			{
				"title": "Subtitle depth",
				"field": SubtitleDepth.mode_row(int(menu._state.get("subtitle_depth_mode", 0)))
			}
		)
		rows.append(
			{
				"title": "Follow view",
				"field":
				{
					"key": "subtitle_follow_view",
					"value": menu._state.get("subtitle_follow_view", false),
					"choices": [{"value": false, "label": "Off"}, {"value": true, "label": "On"}]
				}
			}
		)
		rows.append(
			{
				"title": "Subtitle direction",
				"field": SubtitleDepth.direction_row(int(menu._state.get("subtitle_direction", 0)))
			}
		)
		rows.append(
			{
				"title":
				(
					"Horizontal position"
					if int(menu._state.get("subtitle_direction", 0)) == 1
					else "Subtitle position"
				),
				"field":
				SubtitleDepth.slider_row(
					"subtitle_position", float(menu._state.get("subtitle_position", 0.0))
				)
			}
		)
		rows.append(
			{
				"title": "Distance",
				"field":
				SubtitleDepth.slider_row(
					"subtitle_distance", float(menu._state.get("subtitle_distance", 5.0))
				)
			}
		)
	else:
		rows.append(
			{
				"title": "Vertical position",
				"field":
				{
					"key": "subtitle_flat_position",
					"enabled": bitmap or not menu._state.get("subtitle_below_screen", false),
					"display_value":
					"%.0f%%" % float(menu._state.get("subtitle_flat_position", 0.0)),
					"value": menu._state.get("subtitle_flat_position", 0.0),
					"slider": true,
					"span": Vector3(0, 100, 1),
					"unit": "%",
					"reset_value": 0.0
				}
			}
		)
	rows.append(
		{
			"title": "Size" if bitmap else "Text size",
			"field":
			{
				"key": "subtitle_size",
				"value": menu._state.get("subtitle_size", 100.0),
				"slider": true,
				"span": Vector3(50, 200, 5),
				"unit": "%",
				"reset_value": 100.0
			}
		}
	)
	if bitmap:
		return rows
	rows.append(
		{
			"title": "Text color",
			"field":
			preload("res://scripts/caption_palette.gd").choices(
				int(menu._state.get("subtitle_palette", 0))
			)
		}
	)
	rows.append(
		{
			"title": "Subtitles below screen",
			"field":
			{
				"key": "subtitle_below_screen",
				"value": menu._state.get("subtitle_below_screen", false),
				"enabled": menu._state.get("has_video", false) and not immersive_subtitles(),
				"hint": "Available for flat video only" if immersive_subtitles() else "",
				"choices": [{"value": false, "label": "Off"}, {"value": true, "label": "On"}]
			}
		}
	)
	return rows


func draw_subtitles() -> void:
	var bitmap: bool = menu._state.get("primary_bitmap", false)
	if bitmap:
		menu._subtitle_secondary = false
	var dual_available: bool = menu._state.get("dual_subtitles_available", false) and not bitmap
	var tracks := subtitle_tracks()
	menu._subtitle_offset = clampi(
		menu._subtitle_offset, 0, maxi(0, tracks.size() - menu.SUBTITLE_ROWS)
	)
	var rows := subtitle_controls()
	var scrolling: bool = tracks.size() > menu.SUBTITLE_ROWS
	var height := (
		0.26
		+ (1 + mini(tracks.size(), menu.SUBTITLE_ROWS)) * 0.075
		+ rows.size() * 0.10
		+ 0.18
		+ (0.06 if scrolling else 0.0)
	)
	var top := 0.285 + height
	var panel: MeshInstance3D = menu._quad(
		Vector2(1.10, height), Vector3(0, 0.285 + height / 2, 0.001), Color(menu.PANEL, 0.96), 10
	)
	panel.material_override.set_shader_parameter("corner_radius", 0.036)
	menu.add_child(panel)
	menu._decorations.append(panel)
	_tabs("subtitles", top)
	var y := top - 0.125
	menu.choices.field(
		null,
		{
			"key": "dual_subtitles",
			"value": menu._state.get("dual_subtitles", false),
			"enabled": dual_available,
			"choices": [{"value": false, "label": "Off"}, {"value": true, "label": "On"}]
		},
		Vector2(0.14, y),
		0.64
	)
	var dual_caption := I18n.t("PGS: primary subtitle only") if bitmap else I18n.t("Dual subtitles")
	var dual_title: Label3D = menu._label(dual_caption, Vector3(-0.48, y, 0.004), 17)
	dual_title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	y -= 0.09
	menu.choices.field(
		null,
		{
			"key": "subtitle_target",
			"value": menu._subtitle_secondary,
			"enabled": dual_available,
			"choices":
			[
				{"value": false, "label": "Primary subtitle"},
				{"value": true, "label": "Secondary subtitle"}
			]
		},
		Vector2(0, y),
		0.96
	)
	y -= 0.09
	subtitle_row(menu.SUBTITLE_ROW, 0, I18n.t("Off"), y)
	y -= 0.075
	for index in range(
		menu._subtitle_offset, mini(tracks.size(), menu._subtitle_offset + menu.SUBTITLE_ROWS)
	):
		var track: Dictionary = tracks[index]
		subtitle_row(menu.SUBTITLE_ROW + index + 1, int(track.id), subtitle_label(track), y)
		y -= 0.075
	if scrolling:
		menu._button(
			menu.SUBTITLE_UP,
			"↑",
			Vector2(-0.07, y + 0.015),
			Vector2(0.10, 0.05),
			menu._subtitle_offset > 0
		)
		menu._button(
			menu.SUBTITLE_DOWN,
			"↓",
			Vector2(0.07, y + 0.015),
			Vector2(0.10, 0.05),
			menu._subtitle_offset + menu.SUBTITLE_ROWS < tracks.size()
		)
		y -= 0.06
	y -= 0.01
	for row in rows:
		var title: Label3D = menu._label(I18n.t(row.title), Vector3(-0.48, y, 0.004), 17)
		if row.field.get("key", "") == "subtitle_below_screen" and immersive_subtitles():
			var unavailable: Label3D = menu._label(
				I18n.t("Available for flat video only"), Vector3(0.14, y - 0.032, 0.004), 12
			)
			unavailable.modulate = menu.MUTED
		title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		menu.choices.field(null, row.field, Vector2(0.14, y), 0.64, 0.075)
		y -= 0.10
	menu._button(
		menu.SUBTITLE_LOAD,
		I18n.t("Load subtitle file"),
		Vector2(-0.25, 0.365),
		Vector2(0.47, 0.065),
		not menu._state.get("subtitle_loading", false)
	)
	menu._button(
		menu.SYNC_SETTINGS, I18n.t("Synchronization"), Vector2(0.25, 0.365), Vector2(0.47, 0.065)
	)
	var hint: Label3D = menu._label(
		I18n.t("Matching subtitles load automatically; choose other files manually."),
		Vector3(0, 0.317, 0.004),
		13
	)
	hint.modulate = menu.MUTED
	var example: Label3D = menu._label(
		I18n.t("movie.mp4 → movie.srt"), Vector3(0, 0.298, 0.004), 12
	)
	example.modulate = menu.MUTED
	menu.choices.bounds = Vector2(0.285, top - 0.08)
	menu.choices.finish()


func immersive_subtitles() -> bool:
	return menu._state.get("has_video", false) and int(menu._state.get("geometry", 0)) != 0


func subtitle_row(target: int, id: int, text: String, y: float) -> void:
	menu._subtitle_ids[target] = id
	var enabled: bool = (
		not menu._subtitle_secondary
		or (
			menu._state.get("dual_subtitles", false)
			and (id == 0 or id != int(menu._state.get("primary_subtitle_id", 0)))
		)
	)
	menu._button(target, text, Vector2(0, y), Vector2(0.92, 0.065), enabled)
	var button: Dictionary = menu._buttons.back()
	var label: Label3D = button.node.get_child(0)
	label.font_size = 20
	label.position.x = -0.42
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	if (
		id
		== int(
			menu._state.get(
				"secondary_subtitle_track" if menu._subtitle_secondary else "subtitle_track", 0
			)
		)
	):
		button.base_color = menu.SELECTED
		button.foreground = menu.ACCENT_HOVER
		label.modulate = menu.ACCENT_HOVER
		label.font = menu.ui_font_bold()
		menu._icon("check", Vector3(0.414, 0, 0.004), 0.029, menu.ACCENT, button.node)


func supports_half_layouts() -> bool:
	return true


## Video mode: every projection and stereo layout at once, the current ones lit (no cycling).
## Pressing a lit tile again locks that projection and layout for unnamed new files (a lock on
## the corner of both); pressing a locked one again unlocks.
func draw_modes() -> void:
	menu._lit_modes = {}
	var half_choices := supports_half_layouts()
	var lock: Dictionary = menu._state.get("mode_lock", {})
	var locked := {}
	if not lock.is_empty():
		locked[menu.MODE_PROJECTION + int(lock.geometry)] = true
		locked[menu.MODE_STEREO + [0, 1, 4, 5, 6][int(lock.layout)]] = true
	var fisheye := int(menu._state.get("geometry", 0)) == 2
	# The lens row sits under the layouts: the panel rises to clear the floating round buttons.
	var top := 0.61 if fisheye else 0.47
	if half_choices:
		top = 0.465 if fisheye else 0.365
	# Fisheye adds a row of lens angles under the layouts.
	var height := (0.33 if fisheye else 0.24) if half_choices else (0.5 if fisheye else 0.36)
	var centre_y := (
		(0.44 if fisheye else 0.385) if half_choices else top - (0.07 if fisheye else 0.0)
	)
	if half_choices:
		height += .1
		centre_y += .05
		top += .1
	var panel: MeshInstance3D = menu._quad(
		Vector2(1.12, height + .1), Vector3(0, centre_y + .05, 0.001), Color(menu.PANEL, 0.96), 10
	)
	panel.material_override.set_shader_parameter("corner_radius", 0.036)
	menu.add_child(panel)
	menu._decorations.append(panel)
	_tabs("mode", centre_y + height * .5 + .1)
	var projection := int(menu._state.get("geometry", 0))
	var names := ["Flat", "180°", "Fisheye", "360°"]
	var icons := ["screen", "dome", "fisheye", "panorama"]
	var projection_order := [0, 1, 3, 2]
	for column in projection_order.size():
		var g: int = projection_order[column]
		mode_tile(
			menu.MODE_PROJECTION + g,
			I18n.t(names[g]),
			icons[g],
			Vector2(-0.3 + column * 0.2, top + 0.075),
			projection == g,
			true
		)
	var stereo: bool = menu._state.get("stereo", false)
	var tb: bool = stereo and menu._state.get("top_bottom", false)
	var half_layout: bool = stereo and menu._state.get("stereo_half", false)
	var layouts_y := top - (0.04 if half_choices else 0.09)
	mode_tile(menu.MODE_STEREO, "2D", "screen", Vector2(-0.4, layouts_y), not stereo, true)
	mode_tile(
		menu.MODE_STEREO + 1,
		I18n.t("3D SBS"),
		"stereo",
		Vector2(-0.2, layouts_y),
		stereo and not tb and not half_layout,
		true
	)
	mode_tile(
		menu.MODE_STEREO + 4,
		I18n.t("3D TB"),
		"stacked",
		Vector2(0.2 if half_choices else 0, layouts_y),
		tb and not half_layout,
		true
	)
	if half_choices:
		mode_tile(
			menu.MODE_STEREO + 5,
			I18n.t("Half SBS"),
			"stereo",
			Vector2(0, layouts_y),
			stereo and not tb and half_layout,
			true
		)
		mode_tile(
			menu.MODE_STEREO + 6,
			I18n.t("Half TB"),
			"stacked",
			Vector2(0.4, layouts_y),
			tb and half_layout,
			true
		)
	var controls_y := top - (0.15 if half_choices else 0.09)
	if not half_choices:
		mode_tile(
			menu.MODE_STEREO + 2,
			menu._caption("eyes"),
			"eyes",
			Vector2(0.4, controls_y),
			false,
			stereo
		)
	if fisheye:
		for i in menu.LENS_FOVS.size():
			menu._button(
				menu.MODE_LENS + i,
				"%d°" % menu.LENS_FOVS[i],
				Vector2(-0.3 + i * 0.2, layouts_y - 0.11 if half_choices else controls_y - 0.145),
				Vector2(0.18, 0.06 if half_choices else 0.08)
			)
			if int(menu._state.get("fisheye_fov", 180)) == menu.LENS_FOVS[i]:
				menu._buttons.back().base_color = menu.SELECTED
	if half_choices:
		menu._control_button(
			menu.MODE_STEREO + 7,
			I18n.t("Auto detect"),
			Vector2(0, controls_y - (.09 if fisheye else 0.0)),
			.96,
			true,
			"refresh"
		)
	for button in menu._buttons:
		if locked.has(button.target):
			var half: Vector2 = button.rect.size / 2
			menu._icon(
				"lock",
				Vector3(half.x - 0.022, half.y - 0.022, 0.005),
				0.026,
				menu.ACCENT,
				button.node
			)


func mode_tile(
	target: int, text: String, icon: String, centre: Vector2, current: bool, enabled: bool = true
) -> void:
	var height := (
		(0.08 if target in [menu.MODE_STEREO + 2, menu.MODE_STEREO + 3] else 0.1)
		if supports_half_layouts()
		else 0.13
	)
	menu._button(target, text, centre, Vector2(0.18, height), enabled, icon)
	if current:
		var button: Dictionary = menu._buttons.back()
		button.base_color = menu.SELECTED
		button.foreground = menu.ACCENT_HOVER
		var tile_label: Label3D = button.node.get_child(0)
		tile_label.modulate = menu.ACCENT_HOVER
		tile_label.font = menu.ui_font_bold()
		button.node.get_child(1).material_override.albedo_color = menu.ACCENT
		if enabled:
			menu._lit_modes[target] = true
		else:
			button["fixed_current"] = true


func draw_adjustments() -> void:
	menu._quick_open = {"sync": "sync", "stereo_view": "ipd", "color_grade": "color"}.get(
		menu._adjustment, ""
	)
	menu._adjustment = ""
	menu.section = 0
	menu._draw_bar()
