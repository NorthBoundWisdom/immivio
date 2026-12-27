extends SceneTree
const Main := preload("res://scripts/main.gd")
const Grade := preload("res://scripts/color_grade.gd")
const Menu := preload("res://scripts/player_menu.gd")
const Memory := preload("res://scripts/file_mode_memory.gd")
var checks := 0
var failures: Array[String] = []
var commits := 0


class Host:
	extends "res://tests/test_player_menu.gd".Host

	func set_mpv_sync(_id: int, _subtitle: int, _audio: int) -> bool:
		return true


func check(ok: bool, message: String) -> void:
	checks += 1
	if not ok:
		failures.append(message)


func _initialize() -> void:
	if not preload("res://tests/support/test_result.gd").prepare(self):
		return
	_run.call_deferred()


func button(menu: Node3D, target: int) -> Dictionary:
	for item in menu.controls_snapshot():
		if item.target == target:
			return item
	return {}


func reset_target(menu: Node3D, key: String) -> int:
	for target in menu.choices.targets:
		var item: Dictionary = menu.choices.targets[target]
		if item.kind == "reset" and item.key == key:
			return target
	return -1


func tap(menu: Node3D, target: int) -> void:
	var item := button(menu, target)
	check(
		not item.is_empty() and item.get("enabled", false), "Reset target is available: %d" % target
	)
	if item.is_empty() or not item.enabled:
		return
	var origin: Vector3 = item.node.global_transform * Vector3(0, 0, 1)
	check(
		menu.ray_hit(origin, -menu.global_basis.z).get("target", -1) == target,
		"Reset has a separate ray target"
	)
	menu.press_pointer("right", origin, -menu.global_basis.z, true)
	menu.release_pointer("right", origin, -menu.global_basis.z, true)


func _run() -> void:
	check(
		Grade.PRESETS == ["Original", "Warm", "Cool", "Custom"],
		"Only four distinct color presets remain"
	)
	var legacy := Grade.new()
	legacy.restore({"preset": "Daylight", "custom": {"exposure": 0.75, "red_gain": 1.2}})
	check(
		legacy.preset == "Original" and legacy.values() == Grade.DEFAULTS,
		"Legacy Daylight becomes the Original bypass"
	)
	var saved := legacy.snapshot()
	var config := ConfigFile.new()
	config.set_value("video", "color_grade", saved)
	var restored := ConfigFile.new()
	restored.parse(config.encode_to_text())
	legacy.restore(restored.get_value("video", "color_grade"))
	legacy.select("Custom")
	check(
		legacy.custom.exposure == 0.75 and is_equal_approx(legacy.custom.red_gain, 1.2),
		"Daylight migration retains custom parameters through save and reload"
	)
	var before := legacy.snapshot()
	check(
		not legacy.reset_fields(["exposure", "unknown"]) and legacy.snapshot() == before,
		"Invalid reset requests cannot partially modify grading"
	)

	var directory := ProjectSettings.globalize_path(
		"res://../../build/tests/godot/slider-resets/%d" % Time.get_ticks_usec()
	)
	DirAccess.make_dir_recursive_absolute(directory)
	var main := Main.new()
	main.settings_path = directory.path_join("settings.cfg")
	root.add_child(main)
	main.set_process(false)
	main.report_timer.stop()
	main.video.set_process(false)
	main.library_menu.dismiss()
	var video: Node3D = main.video
	video.platform = Host.new()
	video.mode_memory = Memory.new(directory.path_join("modes"))
	video.recent_files = preload("res://scripts/recent_files.gd").new(directory.path_join("recent"))
	video.open_local("file:///slider-reset_SBS.mp4", "slider-reset_SBS.mp4")
	video.stereo_sbs = true
	video.test_apply_geometry()
	# This UI test operates on a presented file, not the initial loading state.
	video.media.frame_counter = 1
	video.test_set_waiting_for_frame(false)
	video.panel.visible = true
	main.test_show_player_menu()
	var menu: Node3D = main.player_menu
	menu.set_process(false)
	menu.adjustment_committed.connect(func(): commits += 1)
	menu.test_activate(Menu.QUICK_COLOR)
	var save_default := button(menu, menu.PlaybackPopups.GRADE_SAVE_DEFAULT)
	var reset_custom := button(menu, 440)
	check(
		(
			is_equal_approx(save_default.rect.get_center().y, reset_custom.rect.get_center().y)
			and is_equal_approx(save_default.rect.size.y, reset_custom.rect.size.y)
			and not save_default.rect.intersects(reset_custom.rect)
		),
		"Save as default and Reset custom align on one row with equal height"
	)
	for page in menu.PlaybackPopups.GRADE_PAGES.size():
		for key in Grade.DEFAULTS:
			var span := Grade.limits(key)
			video.color_grade.adjust(key, span.y)
		menu._grade_page = page
		menu.refresh()
		var expected: Dictionary = video.color_grade.values()
		for key in menu.PlaybackPopups.GRADE_PAGES[page]:
			expected[key] = Grade.DEFAULTS[key]
		var saves := commits
		tap(menu, menu.PlaybackPopups.GRADE_PAGE_RESET)
		check(
			video.color_grade.values() == expected and commits == saves + 1,
			"Reset page affects only the three visible fields and commits once: %d" % page
		)
		check(
			(
				video.mode_memory.lookup(video.local_uri).get("color_grade", {}).get("custom")
				== expected
			),
			"Page reset persists the displayed result for this video"
		)
		check(
			not button(menu, menu.PlaybackPopups.GRADE_PAGE_RESET).enabled,
			"An already-default page cannot reset again"
		)
	video.color_grade.adjust("red_offset", 0.1)
	menu._grade_page = 0
	menu.refresh()
	var exposure_reset := reset_target(menu, "exposure")
	tap(menu, exposure_reset)
	check(
		(
			video.color_grade.values().exposure == 0.0
			and is_equal_approx(video.color_grade.values().red_offset, 0.1)
		),
		"A color slider reset preserves the other pages"
	)
	tap(menu, 440)
	check(
		video.color_grade.values() == Grade.DEFAULTS,
		"Reset custom still resets the complete custom look"
	)
	video.color_grade.adjust("exposure", 1.0)
	menu.refresh_values()
	check(
		(
			button(menu, reset_target(menu, "exposure")).enabled
			and button(menu, menu.PlaybackPopups.GRADE_PAGE_RESET).node.visible
		),
		"Live changes enable resets without reopening the popup"
	)
	# Choice resets obey the same release ownership as presets, without previewing on press.
	var item := button(menu, reset_target(menu, "exposure"))
	var origin: Vector3 = item.node.global_transform * Vector3(0, 0, 1)
	menu.press_pointer("right", origin, -menu.global_basis.z, true)
	menu.release_pointer("left", origin, -menu.global_basis.z, true)
	check(video.color_grade.values().exposure == 1.0, "Another hand cannot release a pending reset")
	menu.cancel_pointer("right")
	menu.release_pointer("right", origin, -menu.global_basis.z, true)
	check(video.color_grade.values().exposure == 1.0, "Cancelled reset leaves the value intact")
	tap(menu, menu.PlaybackPopups.GRADE_SAVE_DEFAULT)
	var stored := ConfigFile.new()
	stored.load(main.settings_path)
	check(
		stored.get_value("video", "color_grade", {}).get("custom", {}).get("exposure") == 1.0,
		"Save as default writes the visible grade as a global preference"
	)
	tap(menu, menu.PlaybackPopups.GRADE_CLEAR_FILE)
	check(
		not video.has_file_color_grade() and video.color_grade.values().exposure == 1.0,
		"Clear this video's grade uses the saved default and removes the override"
	)

	video.set_stereo_alignment("stereo_horizontal", 1.25)
	video.set_stereo_alignment("stereo_vertical", -0.5)
	video.swap_eyes = true
	menu.test_activate(Menu.IPD_SETTINGS)
	tap(menu, reset_target(menu, "stereo_horizontal"))
	check(
		(
			video.stereo_horizontal == 0
			and video.stereo_vertical == -0.5
			and video.swap_eyes
			and video.viewing_eye == 0
		),
		"Horizontal reset preserves vertical correction and viewing choices"
	)
	check(
		video.mode_memory.lookup(video.local_uri).stereo_horizontal == 0,
		"Individual alignment reset is saved for this video"
	)
	video.set_sync_delay("audio_delay_ms", 500)
	video.set_sync_delay("subtitle_delay_ms", -250)
	menu.test_activate(Menu.SYNC_SETTINGS)
	tap(menu, reset_target(menu, "audio_delay_ms"))
	check(
		video.audio_delay_ms == 0 and video.subtitle_delay_ms == -250,
		"Timing reset changes only the selected delay"
	)
	video.subtitle_size = 1.5
	video.subtitle_flat_position = 0.25
	menu.test_activate(110)
	menu.test_activate(Menu.PlaybackPopups.tab_target("appearance"))
	tap(menu, reset_target(menu, "subtitle_size"))
	check(
		video.subtitle_size == 1.0 and video.subtitle_flat_position == 0.25,
		"Flat caption size resets independently of its position"
	)
	video.geometry = 1
	video.subtitle_distance = 8
	video.subtitle_position = 20
	menu.refresh()
	menu.test_activate(Menu.PlaybackPopups.tab_target("caption_depth"))
	tap(menu, reset_target(menu, "subtitle_distance"))
	check(
		video.subtitle_distance == 5 and video.subtitle_position == 20,
		"Projected caption distance resets without moving its angle"
	)
	menu.dismiss()
	main.library_menu.section = main.library_menu.Section.SETTINGS
	main.library_menu.tab = main.library_menu.PLAYBACK_TAB
	main.library_menu.toggle()
	tap(main.library_menu, reset_target(main.library_menu, "subtitle_position"))
	check(video.subtitle_position == 0, "Library subtitle settings use the same independent reset")
	main.library_menu.dismiss()

	main.queue_free()
	await process_frame
	for failure in failures:
		push_error(failure)
	print("Slider reset regression: %d checks, %d failures" % [checks, failures.size()])
	preload("res://tests/support/test_result.gd").finish(self, 0 if failures.is_empty() else 1)
