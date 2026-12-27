extends "res://scripts/ray_menu.gd"

signal loop_requested(operation: String, payload: Dictionary, scope: String)
var zero_parallax := false
var toolbar := preload("res://scripts/toolbar_editor.gd").new()
var seek_card := preload("res://scripts/seek_card.gd").new()
var preview_provider: Callable
var _preview_hand := ""
const SHORTCUT := 900
signal action_requested(operation: String)
signal recent_requested
signal popup_opened
signal seek_requested(position_ms: int)
signal bookmark_requested(operation: String, marker_id: String, scope: String)
signal subtitle_requested(track_id: int)
signal secondary_subtitle_requested(track_id: int)
signal adjustment_requested(key: String, value: Variant)
signal adjustment_committed

const STEP_BACK := 226
const STEP_FORWARD := 227
const SEEK := 200
const VOLUME_MUTE := 230
const VOLUME_SLIDER := 231
const VOLUME_RESET := 232
const PlaybackPreferences := preload("res://scripts/playback_preferences.gd")
const VOLUME_BOOST := AMBER
const QUICK_SCREEN := 223
const BROWSE := 225
var controls_opacity := 0.86
const QUICK_SPEED := 211
const QUICK_CLOSE := 213
const QUICK_COLOR := 214
const INFO_REFRESH := 217
const BookmarkMenu := preload("res://scripts/bookmark_menu.gd")
var bookmarks := BookmarkMenu.new(self)
const ChoiceFields := preload("res://scripts/choice_fields.gd")
const SubtitleDepth := preload("res://scripts/subtitle_depth.gd")
var choices := ChoiceFields.new(self)
signal setting_requested(key: String, value: Variant)
const MODE := 120
const MODE_PROJECTION := 130
const MODE_STEREO := 140
const MODE_LENS := 150
const LENS_FOVS := [180, 190, 200, 220]
## Timeline and inline volume layout on the bottom transport row.
const BAR_SEEK := 0.56
const BAR_SEEK_X := -0.14
const BAR_SEEK_Y := -0.08
const BAR_VOLUME_X := 0.408
const BAR_VOLUME_WIDTH := 0.136
const HEADER_Y := 0.13
const BAR_WIDTH := 1.16  # transport backdrop; the playback library aligns with it
const HEADER_CLOSE_SIZE := 0.072
const HEADER_GAP := 0.018
const PANEL_SCALE := Vector3(0.75, 2.0 / 3.0, 1.0)
const DISTANCE_SCALE := 0.8
const EXTRA_DROP := 0.08
const IMMERSIVE_DISTANCE := 1.4 * DISTANCE_SCALE
const IMMERSIVE_DROP := 0.28 + EXTRA_DROP
const SUBTITLE_ROW := 300
const SUBTITLE_UP := 290
const SUBTITLE_DOWN := 291
const SUBTITLE_ROWS := 3
const SUBTITLE_POSITION := 292
const PLAYBACK_SETTINGS := 470
const SYNC_SETTINGS := 490
const QUEUE_SETTINGS := 491
const SUBTITLE_LOAD := 492
const SUBTITLE_FORGET := 493
const SUBTITLE_DELAY_RESET := 494
const AUDIO_DELAY_RESET := 495
const QueueMenu := preload("res://scripts/playback_queue_menu.gd")
var queue_menu := QueueMenu.new(self)
const PlaybackPopups := preload("res://scripts/playback_popups.gd")
var playback_popups := PlaybackPopups.new(self)
const ROTATION_RESET := 471
const SPEED_RESET := 472
const StereoView := preload("res://scripts/stereo_view.gd")
const VIEWING_EYE := 480
const EYE_SWAP := 483
const ALIGNMENT_RESET := 484
const ALIGNMENT_HORIZONTAL := 485
const ALIGNMENT_VERTICAL := 486
const IPD_SETTINGS := 498
const POPUP_TARGETS := {
	808: "tools",
	QUICK_SCREEN: "screen",
	QUICK_SPEED: "speed",
	QUICK_COLOR: "color",
	IPD_SETTINGS: "ipd",
	SYNC_SETTINGS: "sync",
	QUEUE_SETTINGS: "queue",
	12: "info",
	MODE: "mode",
	110: "subtitles"
}
const SETTINGS_CACHE_LIMIT := 24
var _settings_layouts := {}
var _drawn_settings_key := ""
var settings_cache_hits := 0
const CACHE_SHAPE_DEFAULTS := {
	"has_video": false,
	"stereo": false,
	"viewing_eye": 0,
	"swap_eyes": false,
	"top_bottom": false,
	"screen_curve": 0.0,
	"show_fps": false,
	"external_subtitle": false,
	"subtitle_loading": false,
}

## The bar already carries video mode, recenter, volume and subtitles, and Alpha resolution
## lives in the library's Settings: this panel keeps only what neither has.
const TABS := ["Playback", "Settings", "Info"]
const OPERATIONS := [
	[
		"recent",
		"previous_video",
		"play",
		"next_video",
		"",  # Preserve the action IDs after the old mask switch.
		"projection",
		"stereo",
		"stop",
		"recenter",
		"",
		"subtitles",
		"audio"
	],
	["color_grade"],
	["capabilities"]
]
const HEADINGS := ["Color grading"]
const SETTING_ICONS := ["settings"]
const Surface := preload("res://scripts/media_surface.gd")
## Flat screen curve steps (the video's CURVES) and their names.
const CURVE_NAMES := ["Off", "Slight", "Medium", "Full"]

const Grade := preload("res://scripts/color_grade.gd")
var _adjustment := ""
var _seek_hand := ""
var _seek_start := -1
var _seek_preview := -1
var _volume_hand := ""
var _grade_page := 0
var _adjust_hand := ""
var _adjust_target := -1
var _adjust_rows := {}
var _preset_buttons := {}
var state_provider: Callable
var lift_panels := false
var panel_lift := 0.45
var section := 0:
	set(value):
		var previous := section
		section = value
		if lift_panels and is_inside_tree() and (previous == 0) != (value == 0):
			global_position += global_basis.y * (panel_lift if value != 0 else -panel_lift)
			placement_changed.emit()
var _state: Dictionary = {}
var _status: Label3D
var _info: Label3D
var _refresh_ms := 0
var _title: Label3D
var _title_pill: MeshInstance3D
var _title_layout_key := ""
var _elapsed: Label3D
var _duration: Label3D
var _progress: MeshInstance3D
var _thumb: MeshInstance3D
var _volume_fill: MeshInstance3D
var _volume_boost_fill: MeshInstance3D
var _volume_knob: MeshInstance3D
var _volume_mute_button: Dictionary = {}
var _volume_reset_button: Dictionary = {}
var _modes: Dictionary = {}  # bar button target -> its mode caption
var _mode_open := false
var _quick_open := ""
var _transport: Dictionary = {}
var _bar_drawn := ""  # what decides the bar's buttons (clone voice, projection) when it was drawn
var _settings_drawn := ""
var _lit_modes: Dictionary = {}  # video mode tiles lit as current; pressing one again locks the mode
var _subtitle_open := false
var _subtitle_secondary := false
var _subtitle_offset := 0
var _subtitle_scroll := 0.0
var _subtitle_source := ""
var _subtitle_ids: Dictionary = {}


func capture_envelope() -> Rect2:
	# Reserve every popup before its first frame, including either subtitle target.
	# The unused space below the timeline is kept small to preserve texture detail.
	var tracks := playback_popups.subtitle_tracks().size()
	var rows := 9 if playback_popups.immersive_subtitles() else 6
	var top := maxf(
		1.20,
		(
			0.285
			+ 0.26
			+ (1 + mini(tracks, SUBTITLE_ROWS)) * 0.075
			+ rows * 0.10
			+ 0.18
			+ (0.06 if tracks > SUBTITLE_ROWS else 0.0)
		)
	)
	return Rect2(-.82, -.24, 1.64, top + .24).merge(_switcher_envelope())


const LibraryMenu := preload("res://scripts/library_menu.gd")
const SWITCHER_GAP := 0.03


## The video switcher (the library opened over playback) sits above this bar: uniformly
## scaled so its content panel is exactly as wide as the bar, centred, above the title row.
static func switcher_pose(bar: Node3D) -> Transform3D:
	var width: float = BAR_WIDTH * bar.global_basis.x.length()
	var basis := (
		bar.global_basis.orthonormalized()
		* Basis.from_scale(Vector3.ONE * width / LibraryMenu.PANEL_SIZE.x)
	)
	var bar_top := bar.to_global(Vector3(0, HEADER_Y + DeviceStatus.HEIGHT * .5, 0))
	var anchor := bar_top + bar.global_basis.y.normalized() * SWITCHER_GAP
	var bottom_centre := Vector3(LibraryMenu.PANEL_CENTRE.x, -LibraryMenu.PANEL_SIZE.y * .5, 0)
	return Transform3D(basis, anchor - basis * bottom_centre)


## Reserving the switcher's area from the first frame keeps the composited layer the same
## size when the switcher opens; a resize would blank the layer for a frame.
func _switcher_envelope() -> Rect2:
	if not is_inside_tree() or global_basis.determinant() == 0.0:
		return Rect2()
	# Reserve the library's full capture policy, including hover text, before
	# its first open. Its visible panel alone is smaller than its projection.
	var extent := LibraryMenu.CAPTURE_ENVELOPE.grow_individual(
		0, LibraryMenu.TOOLTIP_MARGIN, 0, LibraryMenu.TOOLTIP_MARGIN
	)
	var local := global_transform.affine_inverse() * switcher_pose(self)
	var low := local * Vector3(extent.position.x, extent.position.y, 0)
	var high := local * Vector3(extent.end.x, extent.end.y, 0)
	return Rect2(Vector2(low.x, low.y), Vector2.ZERO).expand(Vector2(high.x, high.y))


func has_persistent_toolbar() -> bool:
	return true


func presentation_page() -> Variant:
	return [
		section,
		_quick_open,
		_mode_open,
		_subtitle_open,
		_adjustment,
		_grade_page,
		bookmarks.opened,
		choices.opened,
		I18n.language
	]


## Playback has its own top action row; session toggles belong to the library.
func refresh_session_controls(_force: bool = false) -> void:
	if not device_status:
		return
	if is_instance_valid(_title_pill):
		_refresh_playback_header()
		return
	var transport := section == 0 and _adjustment.is_empty()
	var y: float = 0.215 if transport else _backdrop.position.y + _backdrop.mesh.size.y * 0.5 + 0.10
	device_status.position = Vector3(0.16 if transport else 0.0, y, 0.002)


func _refresh_playback_header() -> void:
	if not is_instance_valid(_title_pill) or not is_instance_valid(device_status):
		return
	device_status.refresh()
	var status_width: float = device_status.pill_width()
	var status_right := 0.58 - HEADER_CLOSE_SIZE - HEADER_GAP
	device_status.position = Vector3(status_right - status_width / 2, HEADER_Y, 0.002)
	var title_right := status_right - status_width - HEADER_GAP
	var title_width := maxf(0.20, title_right + 0.58)
	_title_pill.position.x = -0.58 + title_width / 2
	if not is_equal_approx(_title_pill.mesh.size.x, title_width):
		_title_pill.mesh.size.x = title_width
		_title_pill.material_override.set_shader_parameter("surface_size", _title_pill.mesh.size)
	_title.position.x = _title_pill.position.x
	var title := (
		str(_state.get("title", "")) if _state.get("has_video", false) else I18n.t("Your player")
	)
	var key := str([title, title_width, I18n.language])
	if key != _title_layout_key:
		_title_layout_key = key
		_title.text = _middle_title(title, title_width - 0.06)


func _middle_title(title: String, width: float) -> String:
	var clean := title.replace("\n", " ").replace("\r", " ")
	var fits := func(value: String) -> bool:
		return (
			ui_font_bold().get_string_size(value, HORIZONTAL_ALIGNMENT_LEFT, -1, 18).x * 0.0012
			<= width
		)
	if fits.call(clean):
		return clean
	var low := 0
	var high := clean.length() - 1
	while low < high:
		var count := (low + high + 1) / 2
		var candidate := clean.left((count + 1) / 2) + "…" + clean.right(count / 2)
		if fits.call(candidate):
			low = count
		else:
			high = count - 1
	return clean.left((low + 1) / 2) + "…" + clean.right(low / 2)


func has_pointer_capture() -> bool:
	return (
		not choices.capture.is_empty()
		or not bookmarks.capture.is_empty()
		or not _seek_hand.is_empty()
		or not _volume_hand.is_empty()
		or not _adjust_hand.is_empty()
	)


## The transport bar has no list navigation; popups and settings keep their own input.
func allows_playback_sticks() -> bool:
	return (
		visible
		and section == 0
		and _state.get("has_video", false)
		and _adjustment.is_empty()
		and choices.opened.is_empty()
		and _quick_open.is_empty()
		and not _mode_open
		and not _subtitle_open
		and not bookmarks.opened
		and not has_pointer_capture()
	)


func dismiss() -> void:
	seek_card.hide()
	_quick_open = ""
	choices.reset()
	bookmarks.reset()
	_seek_hand = ""
	_seek_preview = -1
	_finish_volume()
	_finish_adjustment()
	_adjustment = ""
	_subtitle_open = false
	super.dismiss()


func back() -> void:
	if not choices.opened.is_empty():
		choices.reset()
		refresh()
	elif (
		_mode_open
		or _subtitle_open
		or bookmarks.opened
		or not _quick_open.is_empty()
		or section != 0
	):
		_toggle_popup("")
	else:
		dismiss()


func _reset_navigation() -> void:
	_quick_open = ""
	choices.reset()
	bookmarks.reset()
	_seek_hand = ""
	_seek_preview = -1
	_finish_volume()
	_finish_adjustment()
	_adjustment = ""
	_subtitle_open = false
	_subtitle_offset = 0
	_subtitle_scroll = 0.0
	section = 0
	_mode_open = false
	_show_slider_only()


func refresh() -> void:
	_state = state_provider.call() if state_provider.is_valid() else {}
	_draw()


func refresh_values() -> void:
	if not visible:
		return
	_state = state_provider.call() if state_provider.is_valid() else {}
	if _slider_capture_visible:
		if not _quick_open.is_empty():
			playback_popups.refresh_values()
		else:
			_refresh_adjustments()
		_show_slider_only()
		return
	if not _adjustment.is_empty():
		if _adjustment in ["stereo_view", "sync"] and _settings_drawn != _settings_key():
			_finish_adjustment()
			refresh()
			return
		_refresh_adjustments()
		_update_highlights()
		return
	if section == 0 and _bar_drawn != _bar_key():
		refresh()
		return
	if section == 1 and _settings_drawn != _settings_key():
		refresh()
		return
	_refresh_live_values()


func _refresh_live_values() -> void:
	for button in _buttons:
		if button.target >= BookmarkMenu.GROUP and button.target < BookmarkMenu.GROUP + 1000:
			button.enabled = _state.get("bookmark_seekable", false)
			continue
		if button.target in [SEEK, STEP_BACK, STEP_FORWARD]:
			button.enabled = _can_seek()
			continue
		if button.target < 100 or button.target >= 100 + OPERATIONS[section].size():
			continue
		var operation: String = OPERATIONS[section][button.target - 100]
		button.enabled = _enabled(operation)
		var label: Label3D = button.node.get_child(0)
		label.text = "" if section == 0 else _caption(operation)
		if _modes.has(button.target):
			_modes[button.target].text = _caption(operation)
		label.modulate = button.foreground if button.enabled else MUTED * Color(0.7, 0.7, 0.7)
		if section == 0 and button.target in [110, 112]:
			button.node.get_child(1).material_override.albedo_color = (
				button.foreground if button.enabled else MUTED
			)
		if section == 0 and button.target == 102:
			button.node.get_child(1).material_override.albedo_texture = Icons.texture(
				"pause" if _pausable() else "play"
			)
			_tips[102] = I18n.t("Pause" if _pausable() else "Play")
	_refresh_status_label()
	if is_instance_valid(_info):
		_info.text = playback_popups.info_text() if _quick_open == "info" else _info_text()
	if is_instance_valid(_title):
		if is_instance_valid(_title_pill):
			_refresh_playback_header()
		else:
			_title.text = _fit_title(
				(
					str(_state.get("title", ""))
					if _state.get("has_video", false)
					else I18n.t("Your player")
				),
				"",
				0.9,
				18
			)
	_refresh_progress()
	_refresh_volume()
	_refresh_adjustments()
	if not _quick_open.is_empty():
		playback_popups.refresh_values()
	_update_highlights()
	if not _slider_hidden.is_empty():
		_show_slider_only()


func _process(_delta: float) -> void:
	if visible and Time.get_ticks_msec() >= _refresh_ms:
		_refresh_ms = Time.get_ticks_msec() + 250
		refresh_values()


func _layout_cache_key() -> String:
	if not choices.opened.is_empty():
		return ""
	if section == 2:
		return str([2, I18n.language, _state.get("capabilities_available", false)])
	if section != 1:
		return ""
	if _adjustment not in ["", "stereo_view", "sync", "color_grade"]:
		return ""
	var shape := [I18n.language, _adjustment, _grade_page if _adjustment == "color_grade" else 0]
	for key in CACHE_SHAPE_DEFAULTS:
		shape.append(_state.get(key, CACHE_SHAPE_DEFAULTS[key]))
	shape.append(int(_state.get("geometry", 0)) == 0 if _adjustment.is_empty() else false)
	return str(shape)


func _park_settings_layout() -> void:
	if _drawn_settings_key.is_empty() or _buttons.is_empty():
		return
	_transport.clear()
	var container := Node3D.new()
	container.visible = false
	add_child(container)
	var nodes: Array[Node3D] = []
	for button in _buttons:
		nodes.append(button.node)
	nodes.append_array(_labels)
	nodes.append_array(_decorations)
	for node in nodes:
		if is_instance_valid(node) and node.get_parent() == self:
			node.reparent(container, false)
	var entry := {
		"container": container,
		"buttons": _buttons.duplicate(),
		"labels": _labels.duplicate(),
		"decorations": _decorations.duplicate(),
		"tips": _tips.duplicate(),
		"adjust_rows": _adjust_rows.duplicate(),
		"presets": _preset_buttons.duplicate(),
		"status": _status,
		"info": _info,
		"choice_targets": choices.targets.duplicate(),
		"choice_sliders": choices.sliders.duplicate(),
		"choice_bounds": choices.bounds,
		"backdrop_size": _backdrop.mesh.size,
		"backdrop_position": _backdrop.position,
		"backdrop_color": _backdrop.material_override.get_shader_parameter("surface_color"),
		"backdrop_corner": _backdrop.material_override.get_shader_parameter("corner_radius")
	}
	if _settings_layouts.has(_drawn_settings_key):
		_settings_layouts[_drawn_settings_key].container.free()
	_settings_layouts[_drawn_settings_key] = entry
	_buttons.clear()
	_labels.clear()
	_decorations.clear()
	_drawn_settings_key = ""
	_trim_settings_cache()


func adopt_prepared_layouts(donor: Node3D) -> void:
	donor._park_settings_layout()
	for key in donor._settings_layouts.keys():
		if _settings_layouts.has(key):
			continue
		var entry: Dictionary = donor._settings_layouts[key]
		entry.container.reparent(self, false)
		_settings_layouts[key] = entry
		donor._settings_layouts.erase(key)
	_trim_settings_cache()


func _trim_settings_cache() -> void:
	while _settings_layouts.size() > SETTINGS_CACHE_LIMIT:
		var oldest: String = _settings_layouts.keys()[0]
		_settings_layouts[oldest].container.free()
		_settings_layouts.erase(oldest)


func _draw() -> void:
	if (
		section == 0
		and _adjustment.is_empty()
		and _drawn_settings_key.is_empty()
		and not _transport.is_empty()
		and _transport.key == _transport_key()
	):
		_clear_popups()
		_begin_choices()
		playback_popups.draw_active()
		_refresh_live_values()
		return
	_park_settings_layout()
	var cached_key := _layout_cache_key()
	if not cached_key.is_empty() and _settings_layouts.has(cached_key):
		_clear_layout()
		var entry: Dictionary = _settings_layouts[cached_key]
		_settings_layouts.erase(cached_key)
		for node in entry.container.get_children():
			node.reparent(self, false)
		entry.container.free()
		_reset_draw_fields()
		_buttons = entry.buttons
		_labels = entry.labels
		_decorations = entry.decorations
		_tips = entry.tips
		_adjust_rows = entry.adjust_rows
		_preset_buttons = entry.presets
		_status = entry.status
		_info = entry.info
		choices.reset()
		choices.scope = str(
			[section, _state.get("source_uri", ""), _state.get("bookmark_scope", "")]
		)
		choices.targets = entry.choice_targets
		choices.sliders = entry.choice_sliders
		choices.bounds = entry.choice_bounds
		_set_backdrop(
			entry.backdrop_size, Vector2(entry.backdrop_position.x, entry.backdrop_position.y)
		)
		_backdrop.material_override.set_shader_parameter("surface_color", entry.backdrop_color)
		_backdrop.material_override.set_shader_parameter("corner_radius", entry.backdrop_corner)
		_settings_drawn = _settings_key()
		_drawn_settings_key = cached_key
		_refresh_status_label()
		if is_instance_valid(_info):
			_info.text = playback_popups.info_text() if _quick_open == "info" else _info_text()
		if section == 1 and _adjustment.is_empty():
			for button in _buttons:
				if button.target == 100:
					button.node.get_child(0).text = _caption("color_grade")
		_refresh_adjustments()
		_update_highlights()
		settings_cache_hits += 1
		return
	_draw_uncached()
	_drawn_settings_key = cached_key


func _reset_draw_fields() -> void:
	_info = null
	_title = null
	_title_pill = null
	_title_layout_key = ""
	_progress = null
	_thumb = null
	_elapsed = null
	_duration = null
	_volume_fill = null
	_volume_boost_fill = null
	_volume_knob = null
	_volume_mute_button = {}
	_volume_reset_button = {}
	_status = null
	_modes = {}
	_reset_popup_fields()


func _reset_popup_fields() -> void:
	_info = null
	_lit_modes = {}
	_subtitle_ids = {}
	_adjust_rows = {}
	_preset_buttons = {}


func _begin_choices() -> void:
	choices.begin(
		str([section, _state.get("source_uri", ""), _state.get("bookmark_scope", "")]),
		Vector2(-0.43, 0.32)
	)


func _draw_uncached() -> void:
	_clear_layout()
	_begin_choices()
	_reset_draw_fields()
	if not playback_popups.immersive_subtitles():
		if choices.opened == "subtitle_distance":
			choices.reset()
		if _adjustment == "subtitle_distance":
			_finish_adjustment()
			_adjustment = ""
	if not _adjustment.is_empty():
		playback_popups.draw_adjustments()
		_update_highlights()
		return
	if not _state.get("has_video", false) or _subtitle_source != str(_state.get("source_uri", "")):
		_subtitle_secondary = false
		_subtitle_open = false
		_subtitle_offset = 0
	_subtitle_source = str(_state.get("source_uri", ""))
	if section == 0:
		_draw_bar()
	else:
		_draw_panel()
	_update_highlights()


## One compact row of available playback actions above the timeline and inline volume.
## Settings open separate popups; software volume and mute live on the progress row.
func _draw_bar() -> void:
	_set_backdrop(Vector2(BAR_WIDTH, 0.20), Vector2(0, -0.02))
	_backdrop.material_override.set_shader_parameter(
		"surface_color", Color(PANEL, controls_opacity)
	)
	_backdrop.material_override.set_shader_parameter("corner_radius", 0.05)
	_title_pill = _quad(Vector2(0.60, DeviceStatus.HEIGHT), Vector3(0, HEADER_Y, 0.002), TILE, 11)
	_title_pill.set_meta("xr_ui_panel", true)
	_title_pill.material_override.set_shader_parameter("corner_radius", DeviceStatus.HEIGHT / 2)
	_title_pill.material_override.set_shader_parameter("border_width", 0.0018)
	_title_pill.material_override.set_shader_parameter("border_color", PANEL_EDGE)
	_title_pill.material_override.set_shader_parameter("sheen", 0.04)
	_title_pill.material_override.set_shader_parameter("rim_light", 0.12)
	add_child(_title_pill)
	_decorations.append(_title_pill)
	_title = _label("", Vector3(0, HEADER_Y, 0.006), 18)
	_title.font = ui_font_bold()
	_title.modulate = TEXT
	var has_video: bool = _state.get("has_video", false)
	# Queue, library and playback timing on the left; picture and captions on the right.
	var playback := [
		{"target": 12, "icon": "info", "tip": "Info", "enabled": true},
		{
			"target": BookmarkMenu.UNDO,
			"icon": "undo",
			"tip": "Undo delete",
			"enabled": _state.get("bookmark_undo", false)
		},
		{
			"target": BookmarkMenu.LIST,
			"icon": "bookmark",
			"tip": "Bookmarks",
			"enabled": has_video and not _state.get("bookmarks", []).is_empty()
		},
		{
			"target": SYNC_SETTINGS,
			"icon": "refresh",
			"tip": "Synchronization",
			"enabled": has_video
		},
		{"target": QUEUE_SETTINGS, "icon": "list", "tip": "Queue", "enabled": has_video},
		{"target": BROWSE, "icon": "folder", "tip": "Library", "enabled": has_video},
		{"target": QUICK_SPEED, "icon": "time", "tip": "Playback speed", "enabled": has_video},
	]
	var picture := [
		{"target": 110, "icon": "subtitle", "tip": "Subtitles", "enabled": _enabled("subtitles")},
		{"target": MODE, "icon": "view_mode", "tip": "Video mode", "enabled": has_video},
		{
			"target": QUICK_SCREEN,
			"icon": "screen",
			"tip": "Screen layout",
			"enabled": has_video and int(_state.get("geometry", 0)) == 0
		},
		{"target": QUICK_COLOR, "icon": "adjust", "tip": "Color grading", "enabled": has_video},
		{"target": IPD_SETTINGS, "icon": "eyes", "tip": "IPD", "enabled": _enabled("stereo_view")},
	]
	if has_video:
		picture.append({"target": 808, "icon": "settings", "tip": "Playback", "enabled": true})
	for side in [-1, 1]:
		var group: Array = (playback if side < 0 else picture).filter(
			func(item): return item.enabled
		)
		if group.is_empty():
			continue
		var width := minf(0.058, 0.408 / group.size())
		var gap := minf(0.02, (0.408 - group.size() * width) / maxi(1, group.size() - 1))
		var span := group.size() * width + (group.size() - 1) * gap
		var x := -0.132 - span + width / 2 if side < 0 else 0.132 + width / 2
		for item in group:
			_glyph(item.target, item.icon, Vector2(x, 0.025), width, item.enabled, I18n.t(item.tip))
			_buttons.back()["tip_below"] = true
			x += width + gap
	if has_video:
		_round(
			102,
			"pause" if _pausable() else "play",
			Vector2(0, 0.025),
			0.078,
			true,
			true,
			I18n.t("Pause" if _pausable() else "Play")
		)
		_buttons.back()["tip_below"] = true
	if _enabled("previous_video"):
		_glyph(101, "previous_video", Vector2(-0.083, 0.025), 0.058, true, I18n.t("Previous video"))
		_buttons.back()["tip_below"] = true
	if _enabled("next_video"):
		_glyph(103, "next_video", Vector2(0.083, 0.025), 0.058, true, I18n.t("Next video"))
		_buttons.back()["tip_below"] = true
	_round(
		107 if has_video else 100,
		"close" if has_video else "folder",
		Vector2(0.58 - HEADER_CLOSE_SIZE / 2, HEADER_Y),
		HEADER_CLOSE_SIZE,
		true,
		false,
		I18n.t("Close video" if has_video else "Library")
	)
	if _quick_open == "ipd" and not _enabled("stereo_view"):
		_quick_open = ""
	_status = _label("", Vector3(0, -0.155, 0.005), 15)
	_refresh_status_label()
	_bar_drawn = _bar_key()
	if has_video:
		var step := int(_state.get("seek_step", 10))
		for spec in [[STEP_BACK, "−%d s" % step, -0.085], [STEP_FORWARD, "+%d s" % step, 0.085]]:
			if toolbar.buttons != toolbar.DEFAULT:
				break
			_button(
				int(spec[0]),
				str(spec[1]),
				Vector2(float(spec[2]), -0.032),
				Vector2(0.12, 0.04),
				_can_seek()
			)
			var chip: Dictionary = _buttons.back()
			chip.base_color = CARD
			chip.foreground = Color(0.84, 0.90, 0.95)
			chip.node.material_override.set_shader_parameter("surface_color", CARD)
			chip.node.material_override.set_shader_parameter("corner_radius", 0.02)
			var chip_label: Label3D = chip.node.get_child(0)
			chip_label.font_size = 15
			chip_label.modulate = chip.foreground if _can_seek() else MUTED * Color(0.7, 0.7, 0.7)
	if has_video and toolbar.buttons != toolbar.DEFAULT:
		var width := minf(0.16, 1.08 / maxi(toolbar.buttons.size(), 1))
		var icons := [
			"−",
			"+",
			"|◀",
			"▶|",
			"◀",
			"▶",
			"M",
			"A",
			"CC",
			"↔",
			"K",
			"L/R",
			"×",
			"★",
			"↻",
			"A",
			"B",
			"≡"
		]
		for i in toolbar.buttons.size():
			var id: String = toolbar.buttons[i]
			var label := I18n.t(toolbar.BUTTONS[id])
			var x := (i - (toolbar.buttons.size() - 1) / 2.0) * width
			_button(
				SHORTCUT + i,
				icons[toolbar.BUTTONS.keys().find(id)],
				Vector2(x, -0.032),
				Vector2(width - 0.008, 0.04),
				true
			)
			_tips[SHORTCUT + i] = label
	_seek_bar(BAR_SEEK_Y)
	_place_device_status(Vector2(0, HEADER_Y))
	bookmarks.draw(false, false)
	_transport = {
		"key": _transport_key(),
		"buttons": _buttons.size(),
		"labels": _labels.size(),
		"decorations": _decorations.size(),
		"tips": _tips.duplicate()
	}
	playback_popups.draw_active()


func _popup_is_open(key: String) -> bool:
	match key:
		"mode":
			return _mode_open
		"subtitles":
			return _subtitle_open
	return not key.is_empty() and _quick_open == key


func _toggle_popup(key: String) -> void:
	var close := _popup_is_open(key)
	_finish_adjustment()
	choices.reset()
	bookmarks.reset()
	_adjustment = ""
	_quick_open = ""
	section = 0
	_subtitle_open = false
	_mode_open = false
	if not close:
		match key:
			"mode":
				_mode_open = true
			"subtitles":
				_subtitle_open = true
				_subtitle_offset = 0
				_subtitle_scroll = 0
			_:
				_quick_open = key
	refresh()
	if not close and _popup_is_open(key):
		popup_opened.emit()


func stick_scroll(y: float, delta: float) -> void:
	if choices.stick_scroll(y, delta):
		return
	if _quick_open == "queue":
		queue_menu.stick_scroll(y, delta)
		return
	if visible and bookmarks.opened:
		bookmarks.stick_scroll(y, delta)
		return
	if not visible or not _subtitle_open or not is_finite(y) or absf(y) < 0.4:
		_subtitle_scroll = 0.0
		return
	_subtitle_scroll -= y * delta * 7.0
	if absf(_subtitle_scroll) >= 1.0:
		_scroll_subtitles(int(_subtitle_scroll))
		_subtitle_scroll -= int(_subtitle_scroll)


func _scroll_subtitles(rows: int) -> void:
	var offset := clampi(
		_subtitle_offset + rows,
		0,
		maxi(0, playback_popups.subtitle_tracks().size() - SUBTITLE_ROWS)
	)
	if offset != _subtitle_offset:
		_subtitle_offset = offset
		refresh()


## Point on the menu plane (local), even off the track, so a drag past either end clamps.
func _plane_point(origin: Vector3, direction: Vector3) -> Variant:
	return pointer_plane_point(origin, direction, 0.0)


var _slider_hidden: Array[Node3D] = []
var _slider_capture_visible := false


func _show_slider_only() -> void:
	var keep: Node3D
	var choice: Dictionary = choices.capture
	if choice.get("item", {}).get("kind", "") == "slider":
		keep = choices.sliders.get(int(choice.target), {}).get("node")
	elif _adjust_rows.has(_adjust_target) and not _adjust_hand.is_empty():
		keep = _adjust_rows[_adjust_target].get("knob")
	if is_instance_valid(keep):
		while keep.get_parent() != self and keep.get_parent() is Node3D:
			keep = keep.get_parent()
		if keep.get_parent() != self:
			keep = null
	if _slider_capture_visible != (keep != null):
		_slider_capture_visible = keep != null
		if xr_surface:
			xr_surface.invalidate()
	if keep == null:
		for node in _slider_hidden:
			if is_instance_valid(node):
				node.visible = true
		_slider_hidden.clear()
		return
	for node in get_children():
		if (
			node is Node3D
			and node.visible
			and node != keep
			and (
				node is GeometryInstance3D
				or node == device_status
				or node.get_meta("xr_ui_panel", false)
			)
		):
			if not _slider_hidden.has(node):
				_slider_hidden.append(node)
			node.visible = false


func press_pointer(hand: String, origin: Vector3, direction: Vector3, tracked: bool) -> bool:
	if choices.press(hand, origin, direction, tracked):
		_show_slider_only()
		return true
	if not bookmarks.capture.is_empty():
		return true
	for owner in [_adjust_hand, _seek_hand, _volume_hand]:
		if not owner.is_empty() and owner != hand:
			return false
	update_pointer(hand, origin, direction, tracked)
	var hit := ray_hit(origin, direction) if tracked else {}
	if not hit.is_empty() and bookmarks.press(hand, hit):
		return true
	if not hit.is_empty() and int(hit.target) == SEEK and _can_seek():
		_seek_hand = hand
		_seek_start = _seek_at(float(hit.point.x))
		_seek_preview = _seek_start
		return true
	if not hit.is_empty() and int(hit.target) == VOLUME_SLIDER:
		_volume_hand = hand
		adjustment_requested.emit("volume", _volume_at(float(hit.point.x)))
		refresh_values()
		return true
	if not hit.is_empty() and _adjust_rows.has(int(hit.target)):
		if not _adjust_hand.is_empty() and _adjust_hand != hand:
			return false
		_adjust_hand = hand
		_adjust_target = int(hit.target)
		_set_adjustment_at(float(hit.point.x))
		_show_slider_only()
		return true
	return super(hand, origin, direction, tracked)


func cancel_pointer(hand: String) -> void:
	choices.cancel(hand)
	if bookmarks.capture.get("hand", "") == hand:
		bookmarks.cancel()
	if hand == _seek_hand:
		_seek_hand = ""
		_seek_preview = -1
	if hand == _volume_hand:
		_finish_volume()
	release_pointer(hand, Vector3.ZERO, Vector3.ZERO, false)
	_show_slider_only()
	super(hand)


func update_pointer(hand: String, origin: Vector3, direction: Vector3, tracked: bool) -> void:
	super(hand, origin, direction, tracked)
	if (
		visible
		and tracked
		and preview_provider.is_valid()
		and _can_seek()
		and (hand == _seek_hand or _hover.get(hand, -1) == SEEK)
	):
		var point: Variant = _plane_point(origin, direction)
		if point != null:
			var position_ms := _seek_at(point.x)
			_preview_hand = hand
			seek_card.show(
				self,
				preview_provider.call(position_ms),
				position_ms,
				int(_state.duration_ms),
				_state.get("mirror_axes", Vector2i.ZERO)
			)
	elif hand == _preview_hand:
		seek_card.hide()
	choices.update(hand, origin, direction, tracked)
	if not _slider_hidden.is_empty() and choices.capture.is_empty() and _adjust_hand.is_empty():
		_show_slider_only()
	bookmarks.update(hand, origin, direction, tracked)
	if hand == _seek_hand:
		if not tracked or not visible or not _can_seek():
			_seek_hand = ""
			_seek_preview = -1
		else:
			var seek_point: Variant = _plane_point(origin, direction)
			if seek_point != null:
				_seek_preview = _seek_at(float(seek_point.x))
	if hand == _volume_hand:
		if not tracked or not visible:
			_finish_volume()
		else:
			var volume_point: Variant = _plane_point(origin, direction)
			if volume_point != null:
				adjustment_requested.emit("volume", _volume_at(float(volume_point.x)))
				refresh_values()
	if hand == _adjust_hand:
		if not visible or not tracked:
			_finish_adjustment()
			_show_slider_only()
		else:
			var adjust_point: Variant = _plane_point(origin, direction)
			if adjust_point != null:
				_set_adjustment_at(float(adjust_point.x))


func release_pointer(hand: String, _origin: Vector3, _direction: Vector3, _tracked: bool) -> void:
	if choices.capture.get("hand", "") == hand:
		choices.release(hand, _origin, _direction, _tracked)
		_show_slider_only()
		return
	bookmarks.release(hand, _origin, _direction, _tracked)
	if hand == _seek_hand:
		var target := _seek_preview
		_seek_hand = ""
		_seek_preview = -1
		if _tracked and visible and _can_seek() and target >= 0:
			seek_requested.emit(target)
	if hand == _volume_hand:
		_finish_volume()
	if hand == _adjust_hand:
		_finish_adjustment()
		_show_slider_only()


## Only changes that alter the transport structure require replacing its nodes.
func _transport_key() -> String:
	return str(
		[
			toolbar.buttons,
			_state.get("chapters", []),
			_state.get("skip_marks", []),
			_state.get("duration_ms", 0),
			I18n.language,
			_state.get("source_uri", ""),
			_state.get("has_video", false),
			int(_state.get("geometry", 0)) == 0,
			_enabled("subtitles"),
			_enabled("stereo_view"),
			_state.get("seek_step", 10),
			_enabled("previous_video"),
			_enabled("next_video"),
			controls_opacity,
			bookmarks.key(),
			_state.get("bookmarks", [])
		]
	)


func _clear_layout() -> void:
	_transport.clear()
	super._clear_layout()


## Keep the transport, timeline and pointer nodes alive when replacing an overlay.
func _clear_popups() -> void:
	layout_revision += 1
	if xr_surface:
		xr_surface.invalidate()
	for index in range(_buttons.size() - 1, int(_transport.buttons) - 1, -1):
		_buttons[index].node.free()
		_buttons.remove_at(index)
	for index in range(_labels.size() - 1, int(_transport.labels) - 1, -1):
		_labels[index].free()
		_labels.remove_at(index)
	for index in range(_decorations.size() - 1, int(_transport.decorations) - 1, -1):
		_decorations[index].free()
		_decorations.remove_at(index)
	_tips = _transport.tips.duplicate()
	var retained := _buttons.map(func(button): return button.target)
	for hand in _hover.keys():
		if _hover[hand] not in retained:
			_hover.erase(hand)
	if _tooltip:
		_tooltip.visible = false


func _bar_key() -> String:
	return str(
		[
			toolbar.buttons,
			_state.get("chapters", []),
			_state.get("skip_marks", []),
			_state.get("crop_mode", ""),
			_state.get("sound_warning", false),
			_state.get("playing", false) if _quick_open == "playback" else false,
			_state.get("audio_available", false),
			_state.get("seek_step", 10),
			_state.get("has_previous_video", false),
			_state.get("has_next_video", false),
			_settings_key() if not _quick_open.is_empty() else "",
			(
				_state.get("color_grade", {}).get("preset", "Original")
				if _quick_open == "color"
				else ""
			),
			_state.get("queue_revision", 0) if _quick_open == "queue" else -1,
			_quick_open == "color" and _state.get("has_file_color_grade", false),
			_state.get("queue_loop", false) if _quick_open == "queue" else false,
			_state.get("queue_shuffle", false) if _quick_open == "queue" else false,
			_state.get("clone_voice", false),
			_state.get("geometry", 0),
			_state.get("has_video", false),
			_state.get("stereo", false),
			false,
			_state.get("source_uri", ""),
			playback_popups.subtitle_tracks(),
			_state.get("subtitle_track", 0),
			_subtitle_secondary,
			_state.get("dual_subtitles", false),
			_state.get("secondary_subtitle_track", 0),
			_state.get("primary_subtitle_id", 0),
			_state.get("primary_bitmap", false),
			bookmarks.key(),
			_state.get("audio_options", []),
			_state.get("audio_track_id", -1),
			_state.get("subtitle_distance", SubtitleDepth.DEFAULT),
			_state.get("subtitle_position", SubtitleDepth.DEFAULT_POSITION),
			_state.get("subtitle_direction", 0),
			_state.get("subtitle_size", 100),
			_state.get("subtitle_flat_position", 0),
			_state.get("subtitle_below_screen", false),
			_state.get("subtitle_loading", false),
			_state.get("stereo_focus_mode", 0),
			_state.get("stereo_focus", 1.5),
			_state.get("subtitle_transparency", 0),
			_state.get("subtitle_follow_view", false),
			_state.get("subtitle_depth_mode", 0),
			_state.get("hdr_to_sdr", false),
			_state.get("subtitle_palette", 0)
		]
	)


func _seek_at(x: float) -> int:
	return roundi(
		(
			clampf((x - (BAR_SEEK_X - BAR_SEEK / 2)) / BAR_SEEK, 0.0, 1.0)
			* int(_state.get("duration_ms", 0))
		)
	)


func _volume_at(x: float) -> float:
	var left := BAR_VOLUME_X - BAR_VOLUME_WIDTH / 2.0
	var fraction := clampf((x - left) / BAR_VOLUME_WIDTH, 0.0, 1.0)
	var raw := fraction * PlaybackPreferences.VOLUME_MAX
	return clampf(
		snappedf(raw, PlaybackPreferences.VOLUME_STEP),
		PlaybackPreferences.VOLUME_MIN,
		PlaybackPreferences.VOLUME_MAX
	)


## "More": picture, sound and info settings; the arrow returns to the bar.
func _draw_panel() -> void:
	# Legacy section requests resolve to a popup on the persistent toolbar.
	_quick_open = "info" if section == 2 else ""
	section = 0
	_draw_bar()


func _settings_key() -> String:
	return str(
		[
			_state.get("source_uri", ""),
			_state.get("has_video", false),
			_state.get("screen_curve", 0.0),
			_state.get("screen_preset", ""),
			_state.get("screen_fixed", false),
			_state.get("stereo", false),
			_state.get("geometry", 0),
			_state.get("show_fps", false),
			_state.get("viewing_eye", 0),
			_state.get("swap_eyes", false),
			_state.get("queue_revision", 0),
			_state.get("external_subtitle", false),
			_state.get("subtitle_loading", false),
			_state.get("stereo_focus_mode", 0),
			_state.get("stereo_focus", 1.5),
			_state.get("subtitle_transparency", 0),
			_state.get("subtitle_follow_view", false),
			_state.get("subtitle_depth_mode", 0),
			_state.get("hdr_to_sdr", false),
			_state.get("subtitle_palette", 0)
		]
	)


func _ready() -> void:
	super()
	scale = PANEL_SCALE
	choices.changed.connect(_on_choice_changed)
	choices.previewed.connect(func(key, value): adjustment_requested.emit(key, value))


func _on_choice_changed(key: String, value: Variant) -> void:
	if key == "subtitle_target":
		_subtitle_secondary = bool(value)
		refresh()
		return
	if (
		(
			key
			in [
				"screen_preset",
				"screen_fixed",
				"screen_eye_level",
				"screen_curve",
				"screen_distance",
				"screen_scale",
				"screen_rotation",
				"playback_speed",
				"subtitle_delay_ms",
				"audio_delay_ms",
				"secondary_delay_ms",
				"stereo_size",
				"stereo_horizontal",
				"stereo_vertical",
				"grade_preset"
			]
		)
		or Grade.DEFAULTS.has(key)
	):
		adjustment_requested.emit(key, value)
		adjustment_committed.emit()
	else:
		setting_requested.emit(key, value)


func _seek_bar(y: float) -> void:
	_button(SEEK, "", Vector2(BAR_SEEK_X, y), Vector2(BAR_SEEK + 0.06, 0.05), _can_seek())
	_buttons.back().base_color = Color(TILE, 0.0)  # the track itself is the visible part
	var seek_track := _decoration(Vector2(BAR_SEEK, 0.008), Vector2(BAR_SEEK_X, y), TRACK)
	seek_track.material_override.set_shader_parameter("corner_radius", 0.004)
	_progress = _decoration(Vector2(BAR_SEEK, 0.008), Vector2(BAR_SEEK_X, y), ACCENT)
	_progress.material_override.set_shader_parameter("corner_radius", 0.004)
	_thumb = _decoration(Vector2(0.022, 0.022), Vector2(BAR_SEEK_X, y), Color(0.97, 0.99, 0.98))
	_thumb.material_override.set_shader_parameter("corner_radius", 0.011)
	_thumb.material_override.set_shader_parameter("border_width", 0.0022)
	_thumb.material_override.set_shader_parameter("border_color", ACCENT)
	_thumb.material_override.set_shader_parameter("rim_light", 0.12)
	_progress.material_override.render_priority = 13
	_thumb.material_override.render_priority = 14
	_elapsed = _label("", Vector3(BAR_SEEK_X - BAR_SEEK / 2 - 0.032, y, 0.004), 18)
	_elapsed.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_elapsed.modulate = TEXT
	_duration = _label("", Vector3(BAR_SEEK_X + BAR_SEEK / 2 + 0.032, y, 0.004), 18)
	_duration.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_duration.modulate = MUTED
	var duration := int(_state.get("duration_ms", 0))
	if duration > 0:
		var prior := -INF
		for item in _state.get("chapters", []) + _state.get("skip_marks", []):
			var x := BAR_SEEK_X + BAR_SEEK * (float(item.position_ms) / duration - 0.5)
			if (
				int(item.position_ms) <= 0
				or int(item.position_ms) >= duration
				or absf(prior - x) < 0.004
			):
				continue
			prior = x
			var mark := _decoration(
				Vector2(0.003, 0.015), Vector2(x, y), AMBER if item.has("skip") else TEXT
			)
			mark.material_override.render_priority = 14
	_refresh_progress()
	_volume_bar(y)


func _volume_bar(y: float) -> void:
	var divider := _decoration(Vector2(0.002, 0.026), Vector2(0.270, y), DIVIDER)
	divider.material_override.set_shader_parameter("corner_radius", 0.001)
	_glyph(VOLUME_MUTE, "sound", Vector2(0.300, y), 0.040, true, I18n.t("Mute"))
	_volume_mute_button = _buttons.back()
	_volume_mute_button["tip_below"] = true
	_button(
		VOLUME_SLIDER, "", Vector2(BAR_VOLUME_X, y), Vector2(BAR_VOLUME_WIDTH + 0.020, 0.05), true
	)
	_buttons.back().base_color = Color(TILE, 0.0)
	var vol_track := _decoration(Vector2(BAR_VOLUME_WIDTH, 0.008), Vector2(BAR_VOLUME_X, y), TRACK)
	vol_track.material_override.set_shader_parameter("corner_radius", 0.004)
	_volume_fill = _decoration(Vector2(BAR_VOLUME_WIDTH, 0.008), Vector2(BAR_VOLUME_X, y), ACCENT)
	_volume_fill.material_override.set_shader_parameter("corner_radius", 0.004)
	_volume_fill.material_override.render_priority = 13
	_volume_boost_fill = _decoration(
		Vector2(BAR_VOLUME_WIDTH, 0.008), Vector2(BAR_VOLUME_X, y), VOLUME_BOOST
	)
	_volume_boost_fill.material_override.set_shader_parameter("corner_radius", 0.004)
	_volume_boost_fill.material_override.render_priority = 13
	var unity_x := (
		BAR_VOLUME_X
		- BAR_VOLUME_WIDTH / 2.0
		+ BAR_VOLUME_WIDTH * (PlaybackPreferences.VOLUME_DEFAULT / PlaybackPreferences.VOLUME_MAX)
	)
	var notch := _decoration(Vector2(0.003, 0.016), Vector2(unity_x, y), Color(TEXT, 0.60))
	notch.material_override.set_shader_parameter("corner_radius", 0.0015)
	notch.material_override.render_priority = 13
	_volume_knob = _decoration(
		Vector2(0.020, 0.020), Vector2(BAR_VOLUME_X, y), Color(0.97, 0.99, 0.98)
	)
	_volume_knob.material_override.set_shader_parameter("corner_radius", 0.010)
	_volume_knob.material_override.set_shader_parameter("border_width", 0.0020)
	_volume_knob.material_override.set_shader_parameter("border_color", ACCENT)
	_volume_knob.material_override.set_shader_parameter("rim_light", 0.12)
	_volume_knob.material_override.render_priority = 14
	_button(VOLUME_RESET, "100%", Vector2(0.525, y), Vector2(0.064, 0.038), true)
	_volume_reset_button = _buttons.back()
	_volume_reset_button.base_color = Color(TILE, 0.0)
	_volume_reset_button.node.material_override.set_shader_parameter("corner_radius", 0.019)
	_volume_reset_button["tip_below"] = true
	_volume_reset_button.node.get_child(0).font_size = 15
	_tips[VOLUME_RESET] = I18n.t("Reset volume to 100%")
	_refresh_volume()


func _refresh_volume() -> void:
	if not is_instance_valid(_volume_fill) or not is_instance_valid(_volume_knob):
		return
	var vol: float = PlaybackPreferences.volume(
		_state.get("volume", PlaybackPreferences.VOLUME_DEFAULT)
	)
	var is_muted: bool = bool(_state.get("muted", false))
	var effective := 0.0 if is_muted else vol
	var fraction := clampf(effective / PlaybackPreferences.VOLUME_MAX, 0.0, 1.0)
	var unity_fraction := PlaybackPreferences.VOLUME_DEFAULT / PlaybackPreferences.VOLUME_MAX
	var left := BAR_VOLUME_X - BAR_VOLUME_WIDTH / 2.0
	var base_fraction := minf(fraction, unity_fraction)
	var boost_fraction := maxf(0.0, fraction - unity_fraction)
	var boosted := not is_muted and vol > PlaybackPreferences.VOLUME_DEFAULT
	var volume_ink := MUTED if is_muted else (VOLUME_BOOST if boosted else TEXT)
	_volume_fill.visible = base_fraction > 0.0
	_volume_fill.mesh.size.x = maxf(0.001, BAR_VOLUME_WIDTH * base_fraction)
	_volume_fill.position.x = left + BAR_VOLUME_WIDTH * base_fraction / 2.0
	_volume_fill.material_override.set_shader_parameter("surface_size", _volume_fill.mesh.size)
	_volume_fill.material_override.set_shader_parameter("surface_color", ACCENT)
	_volume_boost_fill.visible = boost_fraction > 0.0
	_volume_boost_fill.mesh.size.x = maxf(0.001, BAR_VOLUME_WIDTH * boost_fraction)
	_volume_boost_fill.position.x = (
		left + BAR_VOLUME_WIDTH * (unity_fraction + boost_fraction / 2.0)
	)
	_volume_boost_fill.material_override.set_shader_parameter(
		"surface_size", _volume_boost_fill.mesh.size
	)
	_volume_knob.position.x = left + BAR_VOLUME_WIDTH * fraction
	_volume_knob.material_override.set_shader_parameter(
		"surface_color",
		Color(1.0, 0.96, 0.88) if boosted else (MUTED if is_muted else Color(0.97, 0.99, 0.98))
	)
	_volume_knob.material_override.set_shader_parameter(
		"border_color", VOLUME_BOOST if boosted else (MUTED if is_muted else ACCENT)
	)
	if not _volume_mute_button.is_empty() and is_instance_valid(_volume_mute_button.node):
		var icon_name := (
			"mute"
			if is_muted or is_zero_approx(vol)
			else ("volume_low" if vol <= 50.0 else "sound")
		)
		_volume_mute_button.foreground = volume_ink
		var icon_mat: StandardMaterial3D = _volume_mute_button.node.get_child(1).material_override
		icon_mat.albedo_texture = Icons.texture(icon_name)
		icon_mat.albedo_color = volume_ink
		_tips[VOLUME_MUTE] = I18n.t("Unmute" if is_muted else "Mute")
	if not _volume_reset_button.is_empty() and is_instance_valid(_volume_reset_button.node):
		_volume_reset_button.foreground = volume_ink
		var label: Label3D = _volume_reset_button.node.get_child(0)
		label.text = "%d%%" % roundi(effective)
		label.modulate = volume_ink
		_tips[VOLUME_RESET] = (
			I18n.t("Volume %d%%") % roundi(effective)
			if not is_muted and is_equal_approx(vol, PlaybackPreferences.VOLUME_DEFAULT)
			else I18n.t("Reset volume to 100%")
		)


func _can_seek() -> bool:
	return _state.get("has_video", false) and int(_state.get("duration_ms", 0)) > 0


func _refresh_progress() -> void:
	if not is_instance_valid(_progress):
		return
	var duration := maxi(0, int(_state.get("duration_ms", 0)))
	var position := clampi(
		_seek_preview if _seek_preview >= 0 else int(_state.get("position_ms", 0)), 0, duration
	)
	var fraction := float(position) / duration if duration > 0 else 0.0
	var left := BAR_SEEK_X - BAR_SEEK / 2.0
	_progress.visible = fraction > 0
	_progress.mesh.size.x = maxf(0.001, BAR_SEEK * fraction)
	_progress.position.x = left + BAR_SEEK / 2.0 * fraction
	_progress.material_override.set_shader_parameter("surface_size", _progress.mesh.size)
	_thumb.position.x = left + BAR_SEEK * fraction
	_thumb.visible = _can_seek()
	_elapsed.text = _time(position)
	_duration.text = _time(duration) if duration > 0 else "--:--"


func _time(milliseconds: int) -> String:
	var seconds := maxi(0, milliseconds / 1000)
	return (
		"%d:%02d:%02d" % [seconds / 3600, (seconds / 60) % 60, seconds % 60]
		if seconds >= 3600
		else "%02d:%02d" % [seconds / 60, seconds % 60]
	)


func _activate_hit(hit: Dictionary) -> void:
	var target := int(hit.target)
	if target == SEEK:
		if _can_seek():
			seek_requested.emit(_seek_at(float(hit.point.x)))
	elif target == VOLUME_SLIDER:
		adjustment_requested.emit("volume", _volume_at(float(hit.point.x)))
		adjustment_committed.emit()
		refresh_values()
	else:
		super._activate_hit(hit)


func _activate(target: int) -> void:
	if target >= SHORTCUT and target < SHORTCUT + toolbar.buttons.size():
		var id: String = toolbar.buttons[target - SHORTCUT]
		if id in ["chapters", "speed"]:
			_toggle_popup(id)
		else:
			action_requested.emit(id)
		return
	if target == BROWSE:
		recent_requested.emit()
		return
	if target == VOLUME_MUTE:
		action_requested.emit("toggle_mute")
		refresh_values()
		return
	if target == VOLUME_RESET:
		adjustment_requested.emit("volume", PlaybackPreferences.VOLUME_DEFAULT)
		adjustment_committed.emit()
		refresh_values()
		return
	if _activate_slider_reset(target):
		return
	if target in [STEP_BACK, STEP_FORWARD]:
		if _can_seek():
			action_requested.emit("seek_back" if target == STEP_BACK else "seek_forward")
		return
	if target == QUICK_CLOSE:
		_toggle_popup("")
		return
	if POPUP_TARGETS.has(target):
		if target == 110 and not _enabled("subtitles"):
			return
		_toggle_popup(POPUP_TARGETS[target])
		return
	if _quick_open == "queue" and queue_menu.action(target):
		return
	if not _quick_open.is_empty() and playback_popups.action(target):
		return
	if _activate_footer(target):
		return
	if choices.action(target):
		return
	if target in [SUBTITLE_LOAD, SUBTITLE_FORGET]:
		action_requested.emit("load_subtitle" if target == SUBTITLE_LOAD else "forget_subtitle")
		return
	if target in [10, 11, PLAYBACK_SETTINGS]:
		_toggle_popup("")
		return
	if not _quick_open.is_empty():
		_quick_open = ""
		choices.reset()
		refresh()
	bookmarks.opened = false
	if _subtitle_open:
		if target in [SUBTITLE_UP, SUBTITLE_DOWN]:
			_scroll_subtitles(-SUBTITLE_ROWS if target == SUBTITLE_UP else SUBTITLE_ROWS)
			return
		if _subtitle_ids.has(target):
			if not _buttons.any(func(button): return button.target == target and button.enabled):
				return
			if _subtitle_secondary:
				secondary_subtitle_requested.emit(int(_subtitle_ids[target]))
			else:
				subtitle_requested.emit(int(_subtitle_ids[target]))
			_subtitle_open = false
			refresh()
			return
	_subtitle_open = false
	if target < MODE_PROJECTION or target >= MODE_LENS + LENS_FOVS.size():
		_mode_open = false
	if target == CLOSE:
		dismiss()
	elif _lit_modes.has(target):
		action_requested.emit("lock_mode")
		refresh()
	elif target >= MODE_PROJECTION and target < MODE_PROJECTION + 4:
		action_requested.emit("projection_%d" % (target - MODE_PROJECTION))
		refresh()
	elif target == MODE_STEREO or target == MODE_STEREO + 1:
		action_requested.emit("stereo_sbs" if target == MODE_STEREO + 1 else "stereo_2d")
		refresh()
	elif target == MODE_STEREO + 2:
		action_requested.emit("eyes")
		refresh()
	elif target == MODE_STEREO + 4:
		action_requested.emit("stereo_tb")
		refresh()
	elif target == MODE_STEREO + 5 or target == MODE_STEREO + 6:
		action_requested.emit("stereo_half_sbs" if target == MODE_STEREO + 5 else "stereo_half_tb")
		refresh()
	elif target == MODE_STEREO + 7:
		action_requested.emit("stereo_auto")
		refresh()
	elif target >= MODE_LENS and target < MODE_LENS + LENS_FOVS.size():
		action_requested.emit("fov_%d" % LENS_FOVS[target - MODE_LENS])
		refresh()
	elif target >= 100 and target < 100 + OPERATIONS[0].size():
		var operation: String = OPERATIONS[0][target - 100]
		if not _enabled(operation):
			return
		if operation == "recent":
			dismiss()
			recent_requested.emit()
		else:
			action_requested.emit(operation)
			if operation == "stop":
				refresh()
			else:
				refresh_values()


func _update_highlights() -> void:
	super._update_highlights()
	for button in _buttons:
		var hovered: bool = button.enabled and _hover.values().has(button.target)
		var popup_active: bool = (
			section == 0
			and (
				(POPUP_TARGETS.has(button.target) and _popup_is_open(POPUP_TARGETS[button.target]))
				or (button.target == BookmarkMenu.LIST and bookmarks.opened)
			)
		)
		if popup_active:
			button.node.material_override.set_shader_parameter(
				"surface_color", SELECTED_HOVER if hovered else SELECTED
			)
			button.node.material_override.set_shader_parameter(
				"border_color", ACCENT if hovered else SELECTED_RING
			)
			button.node.material_override.set_shader_parameter("glow_color", SELECTED_GLOW)
		if (
			section == 0
			and (POPUP_TARGETS.has(button.target) or button.target == BookmarkMenu.LIST)
			and button.target != 110
			and button.node.get_child_count() > 1
		):
			button.node.get_child(1).material_override.albedo_color = (
				ACCENT_HOVER if popup_active else (button.foreground if button.enabled else MUTED)
			)
		if button.get("fixed_current", false):
			button.node.material_override.set_shader_parameter("surface_color", SELECTED)
			button.node.material_override.set_shader_parameter("border_color", SELECTED_RING)
			button.node.material_override.set_shader_parameter("glow_color", SELECTED_GLOW)
		if section == 0 and button.target == 110:
			var active: bool = button.enabled and int(_state.get("subtitle_track", 0)) != 0
			button.node.get_child(1).material_override.albedo_color = (
				ACCENT
				if active or popup_active
				else (button.foreground if button.enabled else MUTED)
			)
			if active and not hovered:
				button.node.material_override.set_shader_parameter("surface_color", SELECTED)
				button.node.material_override.set_shader_parameter("border_color", SELECTED_RING)
				button.node.material_override.set_shader_parameter("glow_color", SELECTED_GLOW)
		if section == 0 and button.target == 111:
			button.node.get_child(1).material_override.albedo_color = (
				ACCENT
				if choices.opened == "audio_track"
				else (button.foreground if button.enabled else MUTED)
			)
			if button.enabled and not hovered and choices.opened == "audio_track":
				button.node.material_override.set_shader_parameter("surface_color", SELECTED)
				button.node.material_override.set_shader_parameter("border_color", SELECTED_RING)
				button.node.material_override.set_shader_parameter("glow_color", SELECTED_GLOW)
		if section == 0 and button.target == VOLUME_MUTE and button.node.get_child_count() > 1:
			button.node.get_child(1).material_override.albedo_color = button.foreground
			if hovered and button.foreground == VOLUME_BOOST:
				button.node.material_override.set_shader_parameter("border_color", VOLUME_BOOST)
		if section == 0 and button.target == VOLUME_RESET:
			button.node.get_child(0).modulate = button.foreground
			if hovered and button.foreground == VOLUME_BOOST:
				button.node.material_override.set_shader_parameter("border_color", VOLUME_BOOST)

	if _slider_capture_visible:
		_show_slider_only()


func _enabled(operation: String) -> bool:
	if operation.is_empty():
		return false
	var has_video: bool = _state.get("has_video", false)
	match operation:
		"play", "stop":
			return has_video
		"previous_video", "next_video":
			return has_video and _state.get("has_" + operation, false)
		"eyes", "stereo_view":
			return has_video and _state.get("stereo", false)
		"audio":
			return has_video
		"clone_voice":
			return has_video and _state.get("clone_voice", false)
		"subtitles":
			return has_video
		"capabilities":
			return _state.get("capabilities_available", false)
		"screen_curve", "screen_distance":
			return has_video and int(_state.get("geometry", 0)) == 0
		"subtitle_distance":
			return playback_popups.immersive_subtitles()
	return true


func _pausable() -> bool:
	return _state.get("playing", false) and _state.get("playback_state", "") != "ended"


func _caption(operation: String) -> String:
	return I18n.t(_caption_text(operation))


## English caption; [_caption] shows it in the current language.
func _caption_text(operation: String) -> String:
	match operation:
		"open_file":
			return "Open"
		"recent":
			return "Library"
		"play":
			return "Pause" if _pausable() else "Play"
		"previous_video":
			return "Previous video"
		"next_video":
			return "Next video"
		"stop":
			return "Close video"
		"stereo":
			return (
				("TB" if _state.get("top_bottom", false) else "SBS")
				if _state.get("stereo", false)
				else "2D"
			)
		"stereo_view":
			return StereoView.MODES[clampi(int(_state.get("viewing_eye", 0)), 0, 2)]
		"eyes":
			if _state.get("top_bottom", false):
				return "B / T" if _state.get("swap_eyes", false) else "T / B"
			return "R / L" if _state.get("swap_eyes", false) else "L / R"
		"projection":
			return str(_state.get("projection", "Flat"))
		"recenter":
			return "Recenter"
		"audio":
			return str(_state.get("audio_track", "Auto"))
		"clone_voice":
			return "Dubbing"
		"subtitles":
			return "Subtitles"
		"capabilities":
			return "Refresh device info"
		"subtitle_distance":
			return (
				"%.1f m · %+.0f°"
				% [
					float(_state.get("subtitle_distance", 5.0)),
					float(_state.get("subtitle_position", SubtitleDepth.DEFAULT_POSITION))
				]
			)
		"screen_distance":
			return "%.1f m" % float(_state.get("screen_distance", Surface.SCREEN_DISTANCE))
		"color_grade":
			return str(_state.get("color_grade", {}).get("preset", "Original"))
		"screen_curve":
			return CURVE_NAMES[clampi(roundi(float(_state.get("screen_curve", 0.0)) / 0.35), 0, 3)]
	return operation


func _refresh_status_label() -> void:
	if not is_instance_valid(_status):
		return
	var waiting := not str(_state.get("loading_message", "")).is_empty()
	_status.font = ui_font_bold() if waiting else ui_font()
	_status.font_size = 36 if waiting else 15
	_status.pixel_size = 0.0007 if waiting else 0.0012
	_status.text = _status_text()


func _status_text() -> String:
	if _quick_open == "sync" and _state.get("sync_rejected", false):
		return I18n.t("Delay unsupported by player")
	if _state.get("sound_warning", false):
		return I18n.t("No sound output")
	if not str(_state.get("skip_notice", "")).is_empty():
		return I18n.t(_state.skip_notice)
	if not str(_state.get("loading_message", "")).is_empty():
		return str(_state.loading_message)
	if _state.get("subtitle_loading", false):
		return I18n.t("Loading subtitle…")
	if not str(_state.get("error", "")).is_empty():
		return I18n.t("Error: open Info")
	if not _state.get("has_video", false):
		return I18n.t("No video selected")
	if not str(_state.get("packed_alpha_feedback", "")).is_empty():
		return I18n.t(str(_state.packed_alpha_feedback))
	if _state.get("packed_alpha", false) and _state.get("alpha_enabled", false):
		return I18n.t("Alpha on")
	return I18n.t(str(_state.get("playback_state", "Ready")).capitalize())


func _subtitle_name() -> String:
	return I18n.t("Off") if int(_state.get("subtitle_track", 0)) == 0 else I18n.t("On")


func _info_text() -> String:
	var lines := PackedStringArray()
	lines.append(_fit_title(str(_state.get("title", I18n.t("No video selected"))), ""))
	lines.append(
		(
			I18n.t("Source: %s | %s")
			% [
				str(_state.get("source_size", I18n.t("Unknown"))),
				I18n.t(str(_state.get("codec", "Unknown codec")))
			]
		)
	)
	var output := str(_state.get("output_size", ""))
	if not output.is_empty():
		lines.append(I18n.t("Output: %s") % output)
	lines.append(
		(
			I18n.t("Time: %.1f / %.1f seconds")
			% [
				float(_state.get("position_ms", 0)) / 1000,
				float(_state.get("duration_ms", 0)) / 1000
			]
		)
	)
	lines.append(I18n.t("Subtitles: %s") % _subtitle_name())
	lines.append(I18n.t("XR: %s") % I18n.t(str(_state.get("xr_state", "Unavailable"))))
	var error := str(_state.get("error", ""))
	if not error.is_empty():
		lines.append(_fit_title(error.replace("\n", " "), ""))
	for index in lines.size():
		lines[index] = _fit_title(lines[index], "")
	return "\n".join(lines)


func _finish_volume() -> void:
	if _volume_hand.is_empty():
		return
	_volume_hand = ""
	adjustment_committed.emit()


func _finish_adjustment() -> void:
	if _adjust_hand.is_empty():
		return
	_adjust_hand = ""
	_adjust_target = -1
	adjustment_committed.emit()


func _activate_slider_reset(target: int) -> bool:
	for button in _buttons:
		if button.target != target or not button.has("reset_slider"):
			continue
		if button.enabled and _adjust_rows.has(button.reset_slider):
			_finish_adjustment()
			adjustment_requested.emit(
				str(_adjust_rows[button.reset_slider].key), button.reset_value
			)
			adjustment_committed.emit()
			refresh_values()
		return true
	return false


func _refresh_slider_resets() -> void:
	for row in _adjust_rows.values():
		if not row.has("reset"):
			continue
		row.reset.enabled = (
			row.button.enabled
			and not is_equal_approx(
				float(row.get("value", row.reset.reset_value)), row.reset.reset_value
			)
		)
		row.reset.node.get_child(1).material_override.albedo_color = (
			ACCENT if row.reset.enabled else MUTED
		)


func _refresh_adjustments() -> void:
	var values: Dictionary = _state.get("grade_values", Grade.DEFAULTS)
	for row in _adjust_rows.values():
		var distance: bool = row.key in ["subtitle_distance", "screen_distance"]
		var position: bool = row.key == "subtitle_position"
		var defaults := {
			"screen_scale": 100.0,
			"screen_rotation": 0.0,
			"playback_speed": 1.0,
			"stereo_horizontal": 0.0,
			"stereo_vertical": 0.0,
			"subtitle_delay_ms": 0.0,
			"audio_delay_ms": 0.0
		}
		var value := (
			float(_state.get(row.key, defaults[row.key]))
			if defaults.has(row.key)
			else (
				float(
					_state.get(
						row.key, 5.0 if row.key == "subtitle_distance" else Surface.SCREEN_DISTANCE
					)
				)
				if distance
				else (
					float(_state.get(row.key, SubtitleDepth.DEFAULT_POSITION))
					if position
					else float(values.get(row.key, Grade.DEFAULTS[row.key]))
				)
			)
		)
		row["value"] = value
		var fraction := clampf((value - row.span.x) / (row.span.y - row.span.x), 0, 1)
		if row.key == "subtitle_distance":
			fraction = SubtitleDepth.slider_fraction(value)
		if Grade.DEFAULTS.has(row.key):
			fraction = Grade.slider_fraction(row.key, value)
			value = Grade.shown(row.key, value)
		row.label.text = (
			"%.1f m" % value
			if distance
			else (
				"%+.0f°" % value
				if position
				else (
					"%d K" % value
					if row.key == "temperature"
					else ("%+.2f EV" % value if row.key == "exposure" else "%.3f" % value)
				)
			)
		)
		if row.key == "screen_scale":
			row.label.text = "%d%%" % roundi(value)
		elif row.key == "screen_rotation":
			row.label.text = "%+.0f°" % value if value != 0 else "0°"
		elif row.key == "playback_speed":
			row.label.text = "%.2f×" % value
		elif row.key in ["subtitle_delay_ms", "audio_delay_ms"]:
			row.label.text = "%+d ms" % roundi(value)
		elif row.key in ["stereo_horizontal", "stereo_vertical"]:
			row.label.text = "%+.2f%%" % value if value != 0 else "0.00%"
		row.fill.visible = fraction > 0
		row.fill.mesh.size.x = maxf(0.001, fraction * 0.6)
		row.fill.position.x = 0.03 + fraction * 0.3
		row.fill.material_override.set_shader_parameter("surface_size", row.fill.mesh.size)
		row.knob.position.x = 0.03 + fraction * 0.6
	_refresh_slider_resets()
	var selected := str(_state.get("color_grade", {}).get("preset", "Original"))
	for name in _preset_buttons:
		_preset_buttons[name].base_color = SELECTED if name == selected else TILE
	for button in _buttons:
		if not button.has("reset_key"):
			continue
		var shown: bool = (
			_state.get("has_video", false)
			and not is_equal_approx(
				float(_state.get(button.reset_key, button.reset_value)), button.reset_value
			)
		)
		button.enabled = shown
		button.node.visible = shown
		button.node.get_child(0).text = button.reset_caption if shown else ""


func _set_adjustment_at(x: float) -> void:
	if not _adjust_rows.has(_adjust_target):
		return
	var row: Dictionary = _adjust_rows[_adjust_target]
	var value := clampf(
		snappedf(lerpf(row.span.x, row.span.y, clampf((x - 0.03) / 0.6, 0, 1)), row.span.z),
		row.span.x,
		row.span.y
	)
	if Grade.DEFAULTS.has(row.key):
		value = Grade.slider_value(row.key, (x - 0.03) / 0.6)
	if row.key == "subtitle_distance":
		value = SubtitleDepth.slider_distance((x - 0.03) / 0.6)
	if row.key == "screen_rotation" and absf(value) <= 1:
		value = 0.0
	if row.key == "playback_speed" and absf(value - 1.0) < 0.03:
		value = 1.0
	adjustment_requested.emit(row.key, value)
	refresh_values()


## Detached playback progress data for diagnostics; UI node ownership stays here.
func progress_snapshot() -> Dictionary:
	if not visible or not is_instance_valid(_thumb):
		return {}
	return {
		"visible": true,
		"position_ms": int(_state.get("position_ms", -1)),
		"preview_ms": _seek_preview,
		"elapsed": _elapsed.text,
		"thumb_x": _thumb.position.x,
		"bar_x": BAR_SEEK_X,
		"bar_width": BAR_SEEK,
		"duration_ms": int(_state.get("duration_ms", -1))
	}


func volume_snapshot() -> Dictionary:
	if not visible or not is_instance_valid(_volume_knob):
		return {}
	var mute_icon := 0
	if not _volume_mute_button.is_empty() and is_instance_valid(_volume_mute_button.node):
		var tex: Texture2D = _volume_mute_button.node.get_child(1).material_override.albedo_texture
		mute_icon = tex.get_instance_id() if tex else 0
	var percent := ""
	if not _volume_reset_button.is_empty() and is_instance_valid(_volume_reset_button.node):
		percent = _volume_reset_button.node.get_child(0).text
	var result := {
		"visible": true,
		"volume": float(_state.get("volume", PlaybackPreferences.VOLUME_DEFAULT)),
		"muted": bool(_state.get("muted", false)),
		"percent": percent,
		"knob_x": _volume_knob.position.x,
		"bar_x": BAR_VOLUME_X,
		"bar_width": BAR_VOLUME_WIDTH,
		"boost_visible": is_instance_valid(_volume_boost_fill) and _volume_boost_fill.visible,
		"mute_icon_id": mute_icon,
		"mute_tip": str(_tips.get(VOLUME_MUTE, "")),
		"reset_tip": str(_tips.get(VOLUME_RESET, ""))
	}
	result.make_read_only()
	return result


func paint_state_key() -> int:
	return hash(_state)


func popup_snapshot() -> Dictionary:
	var result := {"quick_open": _quick_open}
	result.make_read_only()
	return result


func test_set_popup(key: String) -> void:
	_quick_open = key
