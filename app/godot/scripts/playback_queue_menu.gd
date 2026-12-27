extends RefCounted
const BASE := 20000
const ROWS := 4
var menu: Node3D
var offset := 0
var _scroll := 0.0
var actions := {}
var editing := false


func _init(owner: Node3D) -> void:
	menu = owner


## Playing is the default; ordering and removal stay behind Edit so rows read as a plain list.
const ICON := .058
const STEP := ICON + .015


func draw() -> void:
	var grid = menu.playback_popups
	actions.clear()
	var entries: Array = menu._state.get("queue_items", [])
	if entries.is_empty():
		editing = false
	var pages := maxi(1, ceili(float(entries.size()) / ROWS))
	offset = clampi(offset, 0, (pages - 1) * ROWS)
	var header: float = grid.list_panel("Queue", entries.size(), menu.QUICK_CLOSE)
	var right: float = grid.X_RIGHT - ICON / 2
	icon(
		"toggle_shuffle",
		"shuffle",
		"Shuffle",
		right - 4 * STEP,
		header,
		true,
		menu._state.get("queue_shuffle", false)
	)
	icon(
		"toggle_loop",
		"loop",
		"Repeat queue",
		right - 3 * STEP,
		header,
		true,
		menu._state.get("queue_loop", false)
	)
	icon("queue_add", "plus", "Add videos", right - 2 * STEP, header)
	icon(
		"toggle_edit",
		"check" if editing else "edit",
		"Done" if editing else "Edit",
		right - STEP,
		header,
		not entries.is_empty(),
		editing
	)
	var current: String = menu._state.get("queue_entry_uri", "")
	for i in range(offset, mini(entries.size(), offset + ROWS)):
		var y: float = grid.take_row(grid.LIST_PITCH)
		var width: float = grid.CONTENT_W - (3 * STEP if editing else 0)
		grid.list_button(
			_target("queue_play_" + str(i)),
			str(i + 1) + "   " + str(entries[i].title),
			y,
			width,
			true,
			entries[i].uri == current
		)
		if editing:
			icon("queue_up_" + str(i), "arrow_up", "", right - 2 * STEP, y, i > 0)
			icon("queue_down_" + str(i), "arrow_down", "", right - STEP, y, i + 1 < entries.size())
			icon("queue_remove_" + str(i), "close", "", right, y)
	if entries.is_empty():
		grid.empty_message("Queue is empty")
	grid._footer_pager(_target("page_previous"), _target("page_next"), offset / ROWS + 1, pages)
	if editing:
		const CLEAR_W := .30
		grid._button(
			_target("queue_clear"),
			menu.I18n.t("Clear queue"),
			Vector2(grid.X_RIGHT - CLEAR_W / 2, grid.FOOTER_Y),
			CLEAR_W,
			true,
			.052,
			"trash"
		)
	menu.choices.finish()


func _target(operation: String) -> int:
	var id := BASE + actions.size()
	actions[id] = operation
	return id


func icon(
	operation: String,
	glyph: String,
	tip: String,
	x: float,
	y: float,
	enabled: bool = true,
	active: bool = false
) -> void:
	menu._round(
		_target(operation),
		glyph,
		Vector2(x, y),
		ICON,
		enabled,
		active,
		menu.I18n.t(tip) if not tip.is_empty() else ""
	)
	menu._buttons.back().keep_visible = true


func action(target: int) -> bool:
	if not actions.has(target):
		return false
	var operation: String = actions[target]
	if operation == "page_previous":
		offset = maxi(0, offset - ROWS)
	elif operation == "page_next":
		offset += ROWS
	elif operation == "toggle_edit":
		editing = not editing
	elif operation == "toggle_shuffle" or operation == "toggle_loop":
		var key := "queue_shuffle" if operation == "toggle_shuffle" else "queue_loop"
		menu.setting_requested.emit(key, not bool(menu._state.get(key, false)))
	else:
		menu.action_requested.emit(operation)
	menu.refresh()
	return true


func stick_scroll(y: float, delta: float) -> void:
	if not is_finite(y) or absf(y) < .4:
		_scroll = 0
		return
	_scroll -= y * delta * 7
	if absf(_scroll) >= 1:
		offset += int(_scroll) * ROWS
		_scroll -= int(_scroll)
		menu.refresh()
