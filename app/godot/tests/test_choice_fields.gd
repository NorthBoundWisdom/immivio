extends SceneTree
const Library := preload("res://scripts/library_menu.gd")
const I18n := preload("res://scripts/i18n.gd")
var checks := 0
var failures: Array[String] = []
var events: Array = []


func check(ok: bool, text: String) -> void:
	checks += 1
	if not ok:
		failures.append(text)


func target(menu: Node3D, key: String, value: Variant = null, kind: String = "choose") -> int:
	for id in menu.choices.targets:
		var item: Dictionary = menu.choices.targets[id]
		if (
			item.get("kind") == kind
			and item.get("key") == key
			and (kind == "open" or menu.choices.same(item.get("value"), value))
		):
			return id
	return -1


func origin(menu: Node3D, id: int) -> Vector3:
	for button in menu.controls_snapshot():
		if button.target == id:
			return button.node.global_transform * Vector3(0, 0, 1)
	return Vector3.ZERO


func tap(menu: Node3D, id: int) -> void:
	var point := origin(menu, id)
	menu.press_pointer("left_hand", point, -menu.global_basis.z, true)
	menu.release_pointer("left_hand", point, -menu.global_basis.z, true)


func _initialize() -> void:
	if not preload("res://tests/support/test_result.gd").prepare(self):
		return
	call_deferred("_run")


func _run() -> void:
	I18n.use("en")
	var state := {
		"seek_mode": "speed",
		"background": "belfast",
		"background_yaw": 0,
		"background_brightness": 1.0,
		"history": true
	}
	var menu := Library.new()
	menu.section = Library.Section.SETTINGS
	menu.tab = Library.GENERAL_TAB
	menu.settings_provider = func(): return state
	menu.setting_changed.connect(
		func(key, value):
			events.append([key, value])
			state[key] = value
			if key == "language":
				I18n.use(str(value))
	)
	root.add_child(menu)
	menu.toggle()
	menu.set_process(false)
	check(
		(
			menu.rows.filter(func(row): return row.get("key", "") == "language").size() == 1
			and menu.rows.any(func(row): return row.get("key", "") == "history")
		),
		"All languages share one settings row"
	)
	var open_id := target(menu, "language", null, "open")
	var point := origin(menu, open_id)
	menu.press_pointer("left_hand", point, -menu.global_basis.z, true)
	check(
		menu.choices.opened.is_empty() and not menu.choices.capture.is_empty(),
		"Dropdown opens only on owning release"
	)
	menu.release_pointer("right_hand", point, -menu.global_basis.z, true)
	check(menu.choices.opened.is_empty(), "Other hand cannot open a captured dropdown")
	menu.release_pointer("left_hand", point, -menu.global_basis.z, true)
	check(
		(
			menu.choices.opened == "language"
			and menu.choices.popup.choices.size() == I18n.CHOICES.size()
		),
		"Opening reveals all language choices"
	)
	menu.stick_scroll(-1.0, 0.5)
	check(
		events.is_empty() and target(menu, "language", "de") >= 0,
		"Scrolling reaches German without choosing a language"
	)
	menu.stick_scroll(1.0, 0.5)
	var language_id := target(menu, "language", "zh")
	point = origin(menu, language_id)
	menu.press_pointer("left_hand", point, -menu.global_basis.z, true)
	check(events.is_empty(), "Choice press does not apply immediately")
	menu.cancel_pointer("left_hand")
	menu.release_pointer("left_hand", point, -menu.global_basis.z, true)
	check(
		events.is_empty() and menu.choices.opened == "language",
		"Cancelled choice leaves setting unchanged"
	)
	tap(menu, target(menu, "language", "zh"))
	check(
		events == [["language", "zh"]] and menu.choices.opened.is_empty() and I18n.choice == "zh",
		"Language selects directly and closes the list"
	)
	tap(menu, target(menu, "language", null, "open"))
	point = origin(menu, target(menu, "language", "ja"))
	menu.press_pointer("left_hand", point, -menu.global_basis.z, true)
	menu.test_activate(Library.TAB_BASE + Library.PLAYBACK_TAB)
	menu.release_pointer("left_hand", point, -menu.global_basis.z, true)
	check(
		events.size() == 1 and menu.choices.capture.is_empty() and menu.choices.opened.is_empty(),
		"Tab switch cancels old dropdown ownership and stale release"
	)
	check(
		(
			menu.rows.filter(func(row): return row.get("key", "") == "output_width").size() == 1
			and menu.rows.filter(func(row): return row.get("key", "") == "output_width")[0].compact
			and not menu.rows.any(func(row): return row.get("key") == "seek_mode")
		),
		"Resolution retains compact choices and retired seek preference is absent"
	)
	check(
		not menu.rows.any(func(row): return row.get("key") == "alpha_fps"),
		"Removed inference controls are absent"
	)
	tap(menu, target(menu, "output_width", 4096))
	check(
		state.output_width == 4096 and events.back() == ["output_width", 4096],
		"Radio selection chooses output resolution directly"
	)
	var selected := 0
	for button in menu.controls_snapshot():
		if (
			menu.choices.targets.has(button.target)
			and menu.choices.targets[button.target].get("key") == "output_width"
			and button.base_color == menu.SELECTED
		):
			selected += 1
	check(selected == 1, "Exactly one radio is visibly selected")
	menu.test_activate(Library.TAB_BASE + Library.APPEARANCE_TAB)
	tap(menu, target(menu, "background_yaw", null, "open"))
	check(
		menu.choices.opened == "background_yaw" and menu.choices.popup.choices.size() == 8,
		"Longer direction list uses a dropdown"
	)
	var before := events.size()
	menu.stick_scroll(-1.0, 0.4)
	check(
		menu.choices.offset > 0 and events.size() == before and state.background_yaw == 0,
		"Joystick moves only dropdown rows, preserving the current value"
	)
	tap(menu, target(menu, "background_yaw", 315))
	check(
		state.background_yaw == 315 and events.back() == ["background_yaw", 315],
		"Scrolled dropdown exposes and selects its final option"
	)
	tap(menu, target(menu, "background", null, "open"))
	point = origin(menu, target(menu, "background", "dark"))
	menu.press_pointer("left_hand", point, -menu.global_basis.z, true)
	menu.update_pointer("left_hand", Vector3.ZERO, Vector3.ZERO, false)
	menu.release_pointer("left_hand", point, -menu.global_basis.z, true)
	check(state.background == "belfast", "Tracking loss cancels a pending background choice")
	menu.dismiss()
	check(
		menu.choices.opened.is_empty() and menu.choices.capture.is_empty(),
		"Closing settings clears popup and capture"
	)
	menu.free()
	print("Choice field checks=%d failures=%d" % [checks, failures.size()])
	for failure in failures:
		push_error(failure)
	preload("res://tests/support/test_result.gd").finish(self, 0 if failures.is_empty() else 1)
