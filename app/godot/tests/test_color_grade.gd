extends SceneTree
const Grade := preload("res://scripts/color_grade.gd")
const Menu := preload("res://scripts/player_menu.gd")
const Video := preload("res://scripts/mpv_video_display.gd")
var failures: Array[String] = []
var grade := Grade.new()
var distance := 5.0
var commits := 0


class GradeBackend:
	extends RefCounted
	var id := 0

	func mpv_supported() -> bool:
		return true

	func open_mpv_video(
		_uri: String, _position: int, _stereo: bool, _hw: bool, _tb: bool, _exact: bool
	) -> int:
		id += 1
		return id

	func set_mpv_playing(_id: int, _playing: bool) -> void:
		pass

	func close_mpv_video(_id: int) -> void:
		pass


func check(ok: bool, message: String) -> void:
	if not ok:
		failures.append(message)


func distance_origin(menu: Node3D, fraction: float) -> Vector3:
	for target in menu.choices.targets:
		var item: Dictionary = menu.choices.targets[target]
		if item.get("kind") != "slider" or item.get("key") != "subtitle_distance":
			continue
		var slider: Dictionary = menu.choices.sliders[target]
		return slider.node.to_global(
			Vector3(float(slider.left) + float(slider.width) * fraction, 0, 1)
		)
	return Vector3.ZERO


func _initialize() -> void:
	if not preload("res://tests/support/test_result.gd").prepare(self):
		return
	call_deferred("_run")


func subtitle_slider_point(menu: Node3D, fraction: float) -> Vector3:
	for target in menu.choices.sliders:
		if menu.choices.targets[target].key == "subtitle_distance":
			var slider: Dictionary = menu.choices.sliders[target]
			var centre: Vector3 = menu.to_local(slider.node.global_position)
			return menu.to_global(
				Vector3(centre.x + slider.left + slider.width * fraction, centre.y, 1)
			)
	return Vector3.ZERO


func _check_file_grading() -> void:
	var video := Video.new(false)
	root.add_child(video)
	video.set_process(false)
	video.platform = GradeBackend.new()
	video.default_color_grade = {"preset": "Cool"}
	var uri := "file:///grade-first.mp4"
	var second := "file:///grade-second.mp4"
	video.open_local(uri, "First")
	check(video.color_grade.preset == "Cool", "New videos use the previous global default")
	video.color_grade.select("Warm")
	video.preview_color_grade()
	video.commit_color_grade()
	check(video.has_file_color_grade(), "The edited grade is saved for this video")
	video.open_local(second, "Second")
	check(video.color_grade.preset == "Cool", "A different video keeps the global default")
	video.mode_memory.load_saved()
	video.open_local(uri, "First")
	check(video.color_grade.preset == "Warm", "Reopen restores persisted per-file grade")
	video.history_enabled = false
	video.open_local(uri, "First")
	check(video.color_grade.preset == "Cool", "Private playback applies the global grade")
	video.color_grade.select("Original")
	video.preview_color_grade()
	video.commit_color_grade()
	video._remember_mode()
	video.history_enabled = true
	video.open_local(uri, "First")
	check(video.color_grade.preset == "Warm", "Private edits leave the saved grade intact")
	video.commit_color_grade(true)
	check(
		video.color_grade.preset == "Cool" and not video.has_file_color_grade(),
		"Clearing the per-file grade immediately restores the global default"
	)
	video.free()


func _run() -> void:
	grade.adjust("exposure", 0.75)
	var saved := grade.snapshot()
	grade.select("Warm")
	check(grade.values().temperature == 4000, "Warm preset")
	grade.select("Custom")
	check(grade.values().exposure == 0.75, "Preset selection must retain custom")
	var config := ConfigFile.new()
	config.set_value("video", "color_grade", saved)
	var reloaded := ConfigFile.new()
	check(reloaded.parse(config.encode_to_text()) == OK, "Config round trip")
	grade.restore(reloaded.get_value("video", "color_grade"))
	check(grade.snapshot() == saved, "Restart restores preset and custom values")
	grade.restore(
		{
			"preset": "broken",
			"custom": {"exposure": INF, "gamma": -3, "red_gain": "bad", "blue_offset": 8}
		}
	)
	check(
		(
			grade.preset == "Original"
			and grade.custom.exposure == 0
			and grade.custom.gamma == 0.7
			and grade.custom.red_gain == 1
			and is_equal_approx(grade.custom.blue_offset, 0.2)
		),
		"Invalid saved settings clamp safely"
	)
	grade.select("Cool")
	grade.adjust("contrast", 1.2)
	check(
		grade.preset == "Custom" and grade.custom.temperature == 8000,
		"Editing starts with displayed preset"
	)
	grade.reset_custom()
	check(grade.values() == Grade.DEFAULTS, "Explicit custom reset")
	var material := ShaderMaterial.new()
	material.shader = load("res://shaders/video_pair.gdshader")
	grade.adjust("exposure", 1)
	grade.apply(material)
	var binding := preload("res://scripts/pair_texture_binding.gd")
	binding._use_shader(material, binding.OPAQUE_SHADER)
	check(
		(
			material.get_shader_parameter("grade_enabled")
			and material.get_shader_parameter("grade_gain").is_equal_approx(Vector3.ONE * 2)
		),
		"Shader switch preserves grading"
	)
	var video := Video.new()
	video.subtitle_distance = 1
	check(video.subtitle_distance == 1, "Near subtitle distance is retained for close stereo video")
	video.subtitle_distance = 0.01
	check(is_equal_approx(video.subtitle_distance, 0.1), "Subtitle minimum")
	video.subtitle_distance = INF
	check(video.subtitle_distance == 5, "Invalid subtitle depth defaults to 5m")
	video.subtitle_distance = 100
	check(video.subtitle_distance == 10, "Subtitle maximum")
	video.free()
	_check_file_grading()
	var menu := Menu.new()
	menu.state_provider = func():
		return {
			"has_video": true,
			"geometry": 1,
			"subtitle_distance": distance,
			"color_grade": grade.snapshot(),
			"grade_values": grade.values()
		}
	menu.adjustment_requested.connect(
		func(key: String, value: Variant):
			if key == "subtitle_distance":
				distance = value
			elif key == "grade_preset":
				grade.select(value)
			elif key == "grade_reset":
				grade.reset_custom()
			else:
				grade.adjust(key, value)
	)
	menu.adjustment_committed.connect(func(): commits += 1)
	menu.setting_requested.connect(
		func(key, value):
			if key == "subtitle_distance":
				distance = float(value)
				commits += 1
	)
	root.add_child(menu)
	menu.toggle()
	menu.section = 0
	menu.test_activate(Menu.PlaybackPopups.tab_target("caption_depth"))
	check(
		menu.choices.targets.values().any(
			func(item): return item.get("key") == "subtitle_distance"
		),
		"Subtitle popup contains the distance slider"
	)
	menu.press_pointer("right", distance_origin(menu, 1.0), -menu.global_basis.z, true)
	check(distance == 10 and commits == 0, "Ray press previews subtitle depth")
	menu.update_pointer("left", distance_origin(menu, 0.0), -menu.global_basis.z, true)
	check(distance == 10, "Other hand cannot move active slider")
	menu.release_pointer("right", Vector3.ZERO, Vector3.ZERO, true)
	check(commits == 1 and menu.choices.capture.is_empty(), "Release saves and ends drag")
	menu.press_pointer("right", distance_origin(menu, 0.0), -menu.global_basis.z, true)
	check(is_equal_approx(distance, 0.1), "Distance slider reaches near endpoint")
	menu.release_pointer("right", Vector3.ZERO, Vector3.ZERO, true)
	menu.press_pointer("right", distance_origin(menu, 0.5), -menu.global_basis.z, true)
	check(absf(distance - 5.05) < 0.06, "Slider midpoint maps linearly to metres")
	menu.release_pointer("right", Vector3.ZERO, Vector3.ZERO, true)
	menu.test_activate(Menu.QUICK_COLOR)
	for target in menu.choices.targets:
		var item: Dictionary = menu.choices.targets[target]
		if item.get("key") == "grade_preset" and item.get("value") == "Warm":
			menu.choices.action(target)
			break
	check(grade.preset == "Warm", "Popup preset selection")
	var exposure_target := -1
	for target in menu.choices.sliders:
		if menu.choices.targets[target].key == "exposure":
			exposure_target = target
			break
	var slider: Dictionary = menu.choices.sliders[exposure_target]
	var at: Vector3 = slider.node.global_transform * Vector3(slider.left + slider.width * .75, 0, 1)
	menu.press_pointer("right", at, -menu.global_basis.z, true)
	check(
		grade.preset == "Custom" and is_equal_approx(grade.values().exposure, 1.0),
		"Popup drag previews the actual grade"
	)
	var before := commits
	menu.dismiss()
	check(
		commits == before + 1 and menu.choices.capture.is_empty(),
		"Dismiss commits the active color slider once"
	)
	menu.free()
	for failure in failures:
		push_error(failure)
	print("Color grading and distance controls: ", "passed" if failures.is_empty() else failures)
	preload("res://tests/support/test_result.gd").finish(self, 0 if failures.is_empty() else 1)
