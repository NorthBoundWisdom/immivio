extends RefCounted
## Layout and trigger ownership for timestamps. All requests carry the captured media scope.
const LIST := 2001
const UNDO := 2002
const CLOSE := 2003
const UP := 2004
const DOWN := 2005
const ROW := 2100
const DELETE := 2200
const GROUP := 2300
const ROWS := 5
const LANE_Y := -0.038
const Timeline := preload("res://scripts/timeline_markers.gd")
var menu: Node3D
var opened := false
var offset := 0
var subset: Array = []
var targets: Dictionary = {}
var capture: Dictionary = {}
var scope := ""
var scroll := 0.0
var notice := ""
var notice_until := 0
var flash_id := ""


func _init(owner: Node3D) -> void:
	menu = owner


func reset() -> void:
	opened = false
	offset = 0
	subset.clear()
	capture.clear()
	scroll = 0.0


func notify(text: String, marker_id: String = "") -> void:
	notice = text
	flash_id = marker_id
	notice_until = Time.get_ticks_msec() + 3000
	menu.refresh()


func _markers() -> Array:
	var all: Array = menu._state.get("bookmarks", [])
	return all if subset.is_empty() else all.filter(func(item): return item.id in subset)


func _scope() -> String:
	return str(menu._state.get("bookmark_scope", ""))


func draw(toolbar_buttons: bool = true, with_popup: bool = true) -> void:
	if scope != _scope():
		reset()
		notice = ""
		scope = _scope()
	targets.clear()
	var has_video: bool = menu._state.get("has_video", false)
	var all: Array = menu._state.get("bookmarks", [])
	if not all.is_empty():
		if toolbar_buttons:
			menu._round(
				LIST,
				"bookmark",
				Vector2(-0.42, 0.215),
				menu.FOOTER_DIAMETER,
				has_video,
				false,
				menu.I18n.t("Bookmarks")
			)
			menu._label(str(all.size()), Vector3(-0.375, 0.245, 0.004), 13)
	elif opened:
		# The final delete closes the now-empty list. Undo remains available separately.
		opened = false
		subset.clear()
		capture.clear()
	if toolbar_buttons and menu._state.get("bookmark_undo", false):
		menu._round(
			UNDO,
			"undo",
			Vector2(0.42, 0.215),
			menu.FOOTER_DIAMETER,
			true,
			false,
			menu.I18n.t("Undo delete")
		)
	if Time.get_ticks_msec() < notice_until:
		menu._label(notice, Vector3(0, 0.265, 0.005), 14)
	var groups := Timeline.groups(
		all, int(menu._state.get("duration_ms", 0)), menu.BAR_SEEK, 0.05, menu.BAR_SEEK_X
	)
	for index in groups.size():
		var group: Dictionary = groups[index]
		var target := GROUP + index
		menu._button(
			target,
			str(group.markers.size()) if group.markers.size() > 1 else "",
			Vector2(group.x, LANE_Y),
			Vector2(0.044, 0.030),
			menu._state.get("bookmark_seekable", false),
			"" if group.markers.size() > 1 else "bookmark"
		)
		menu._buttons.back().base_color = (
			menu.SELECTED
			if (
				Time.get_ticks_msec() < notice_until
				and group.markers.any(func(item): return item.id == flash_id)
			)
			else Color(menu.TILE, 0)
		)
		menu._decoration(Vector2(0.002, 0.018), Vector2(group.x, -0.061), menu.ACCENT)
		menu._tips[target] = (
			menu._time(int(group.markers[0].position_ms))
			if group.markers.size() == 1
			else menu.I18n.t("Bookmarks") + " · " + str(group.markers.size())
		)
		targets[target] = {"kind": "group", "ids": group.markers.map(func(item): return item.id)}
	if with_popup:
		draw_popup()


func draw_popup() -> void:
	for target in targets.keys():
		if targets[target].kind != "group":
			targets.erase(target)
	if not opened:
		return
	var entries := _markers()
	offset = clampi(offset, 0, maxi(0, entries.size() - ROWS))
	var panel = menu._quad(Vector2(0.84, 0.45), Vector3(0, 0.505, 0.001), menu.PANEL, 10)
	panel.material_override.set_shader_parameter("corner_radius", 0.036)
	menu.add_child(panel)
	menu._decorations.append(panel)
	var heading: Label3D = menu._label(
		menu.I18n.t("Bookmarks") + " · " + str(entries.size()), Vector3(-0.36, 0.685, 0.01), 21
	)
	heading.font = menu.ui_font_bold()
	heading.modulate = menu.TEXT
	heading.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	menu._glyph(CLOSE, "close", Vector2(0.355, 0.685), 0.065, true, menu.I18n.t("Close"))
	menu._decoration(Vector2(0.72, 0.0018), Vector2(0, 0.648), menu.DIVIDER)
	if entries.is_empty():
		menu._label(menu.I18n.t("No bookmarks"), Vector3(0, 0.49, 0.01), 20)
	for row in mini(ROWS, entries.size() - offset):
		var item: Dictionary = entries[offset + row]
		var y := 0.61 - row * 0.066
		var enabled: bool = (
			menu._state.get("bookmark_seekable", false)
			and int(item.position_ms) < int(menu._state.get("duration_ms", 0))
		)
		menu._button(
			ROW + row,
			menu._time(int(item.position_ms)),
			Vector2(-0.065, y),
			Vector2(0.51, 0.058),
			enabled
		)
		menu._glyph(
			DELETE + row, "trash", Vector2(0.275, y), 0.058, true, menu.I18n.t("Delete bookmark")
		)
		targets[ROW + row] = {"kind": "seek", "id": item.id}
		targets[DELETE + row] = {"kind": "delete", "id": item.id}
	menu._button(UP, "↑", Vector2(0.365, 0.57), Vector2.ONE * 0.055, offset > 0)
	menu._button(
		DOWN, "↓", Vector2(0.365, 0.37), Vector2.ONE * 0.055, offset + ROWS < entries.size()
	)


func _belongs(target: int) -> bool:
	return target in [LIST, UNDO, CLOSE, UP, DOWN] or targets.has(target)


func press(hand: String, hit: Dictionary) -> bool:
	if not capture.is_empty():
		return true
	var target := int(hit.get("target", -1))
	if not _belongs(target):
		return false
	capture = {
		"hand": hand,
		"target": target,
		"scope": scope,
		"item": targets.get(target, {}).duplicate(true),
		"start": hit.point,
		"offset": offset,
		"moved": false
	}
	return true


func update(hand: String, origin: Vector3, direction: Vector3, tracked: bool) -> void:
	if capture.is_empty() or capture.hand != hand:
		return
	if not tracked or not menu.visible or capture.scope != _scope():
		capture.clear()
		return
	var point: Variant = menu._plane_point(origin, direction)
	if point == null:
		capture.clear()
		return
	var delta: Vector2 = Vector2(point.x - capture.start.x, point.y - capture.start.y)
	if delta.length() > 0.018:
		capture.moved = true
	if capture.moved and int(capture.target) >= ROW and int(capture.target) < DELETE + ROWS:
		var next := clampi(
			int(capture.offset) + roundi(delta.y / 0.066), 0, maxi(0, _markers().size() - ROWS)
		)
		if next != offset:
			offset = next
			menu.refresh()


func cancel() -> void:
	capture.clear()


func release(hand: String, origin: Vector3, direction: Vector3, tracked: bool) -> void:
	if capture.is_empty() or capture.hand != hand:
		return
	var pressed := capture.duplicate(true)
	capture.clear()
	if not tracked or not menu.visible or pressed.scope != _scope() or pressed.moved:
		return
	var hit: Dictionary = menu.ray_hit(origin, direction)
	if (
		int(hit.get("target", -1)) != int(pressed.target)
		or targets.get(pressed.target, {}) != pressed.item
	):
		return
	if Vector2(hit.point.x - pressed.start.x, hit.point.y - pressed.start.y).length() > 0.018:
		return
	_activate(int(pressed.target), pressed.item, str(pressed.scope))


func _activate(target: int, item: Dictionary, media_scope: String) -> void:
	if target == UNDO:
		menu.bookmark_requested.emit("undo", "", media_scope)
	elif target == LIST:
		opened = not opened
		subset.clear()
		offset = 0
		_close_other_popups()
		menu.refresh()
		if opened:
			menu.popup_opened.emit()
	elif target == CLOSE:
		opened = false
		menu.refresh()
	elif target in [UP, DOWN]:
		offset += -ROWS if target == UP else ROWS
		menu.refresh()
	elif item.get("kind") == "delete":
		menu.bookmark_requested.emit("delete", str(item.id), media_scope)
	elif item.get("kind") == "seek":
		menu.bookmark_requested.emit("seek", str(item.id), media_scope)
	elif item.get("kind") == "group":
		if item.ids.size() == 1:
			menu.bookmark_requested.emit("seek", str(item.ids[0]), media_scope)
		else:
			opened = true
			subset = item.ids.duplicate()
			offset = 0
			_close_other_popups()
			menu.refresh()
			menu.popup_opened.emit()


func _close_other_popups() -> void:
	menu.choices.reset()
	menu._quick_open = ""
	menu._subtitle_open = false
	menu._mode_open = false


func stick_scroll(y: float, delta: float) -> void:
	if not opened or not capture.is_empty() or not is_finite(y) or absf(y) < 0.3:
		return
	scroll -= y * delta * 8
	if absf(scroll) >= 1:
		offset += int(scroll)
		scroll -= int(scroll)
		menu.refresh()


func key() -> Array:
	return [
		menu._state.get("bookmark_scope", ""),
		menu._state.get("bookmark_revision", 0),
		menu._state.get("bookmark_undo", false),
		menu._state.get("bookmark_seekable", false),
		menu._state.get("duration_ms", 0),
		Time.get_ticks_msec() < notice_until
	]


func test_activate(target: int, item: Dictionary, media_scope: String) -> void:
	_activate(target, item, media_scope)


## Selector payloads use permanent marker IDs. Refresh the rows from the new
## snapshot after any change and send operations with the captured media scope.
static func loop_rows(snapshot: Dictionary, start_id: String = "") -> Array:
	var result := []
	var markers: Array = snapshot.get("bookmarks", [])
	var times := {}
	for marker in markers:
		times[marker.id] = int(marker.position_ms)
	var a := int(times.get(start_id, -1))
	for marker in markers:
		if (
			a >= 0
			and int(marker.position_ms) - a < preload("res://scripts/bookmark_store.gd").MIN_LOOP_MS
		):
			continue
		result.append(
			{
				"label": "Set A" if a < 0 else "Set B",
				"operation": "select_a" if a < 0 else "save",
				"position_ms": marker.position_ms,
				"payload": {"a": marker.id} if a < 0 else {"a": start_id, "b": marker.id},
				"scope": snapshot.get("bookmark_scope", "")
			}
		)
	for segment in snapshot.get("bookmark_loops", []):
		var active: bool = (
			snapshot.get("bookmark_loop_active", false)
			and snapshot.get("bookmark_loop", {}).get("id") == segment.id
		)
		result.append(
			{
				"label": "Disable loop" if active else "Enable loop",
				"operation": "toggle",
				"payload": {"id": segment.id},
				"a_ms": segment.a_ms,
				"b_ms": segment.b_ms,
				"scope": snapshot.get("bookmark_scope", "")
			}
		)
		result.append(
			{
				"label": "Delete loop",
				"operation": "delete",
				"payload": {"id": segment.id},
				"scope": snapshot.get("bookmark_scope", "")
			}
		)
	return result
