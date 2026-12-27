extends SceneTree
const Main := preload("res://scripts/main.gd")
const Video := preload("res://scripts/mpv_video_display.gd")
const Menu := preload("res://scripts/player_menu.gd")
const Preferences := preload("res://scripts/playback_preferences.gd")
const Migration := preload("res://scripts/player_settings_migration.gd")
const Icons := preload("res://scripts/menu_icons.gd")
const I18n := preload("res://scripts/i18n.gd")
var checks := 0
var failures: Array[String] = []


class Host:
	extends RefCounted
	var accepted := true
	var serial := 10
	var calls: Array = []

	func mpv_supported() -> bool:
		return true

	func open_mpv_video(
		uri: String, start: int, stereo: bool, vulkan: bool, tb: bool = false, exact: bool = false
	) -> int:
		serial += 1
		calls.append(["open", serial, uri, start, stereo, vulkan, tb, exact])
		return serial

	func set_mpv_playing(_id: int, _playing: bool) -> void:
		pass

	func set_mpv_speed(_id: int, _speed: float) -> bool:
		return true

	func set_mpv_hdr_to_sdr(_id: int, _enabled: bool) -> bool:
		return true

	func set_mpv_audio(id: int, track: int, volume: float, muted: bool) -> bool:
		calls.append(["audio", id, track, volume, muted])
		return accepted

	func close_mpv_video(_id: int) -> void:
		pass


func check(ok: bool, message: String) -> void:
	checks += 1
	if not ok:
		failures.append(message)


func control_for(menu: Node3D, target: int) -> Dictionary:
	for item in menu.controls_snapshot():
		if item.target == target:
			return item
	return {}


func click_target(menu: Node3D, target: int, hand: String = "right_hand") -> bool:
	var item := control_for(menu, target)
	if item.is_empty() or not item.enabled:
		return false
	var center: Vector2 = item.rect.get_center()
	var origin: Vector3 = menu.to_global(Vector3(center.x, center.y, 1.0))
	var direction: Vector3 = -menu.global_basis.z
	if not menu.press_pointer(hand, origin, direction, true):
		return false
	menu.release_pointer(hand, origin, direction, true)
	return true


func slider_x_for(percent: float) -> float:
	var left: float = Menu.BAR_VOLUME_X - Menu.BAR_VOLUME_WIDTH / 2.0
	return left + Menu.BAR_VOLUME_WIDTH * clampf(percent / Preferences.VOLUME_MAX, 0.0, 1.0)


func drag_volume(menu: Node3D, percent: float, hand: String = "right_hand") -> void:
	var x := slider_x_for(percent)
	var origin: Vector3 = menu.to_global(Vector3(x, Menu.BAR_SEEK_Y, 1.0))
	var direction: Vector3 = -menu.global_basis.z
	menu.press_pointer(hand, origin, direction, true)
	menu.update_pointer(hand, origin, direction, true)
	menu.release_pointer(hand, origin, direction, true)


func _initialize() -> void:
	if not preload("res://tests/support/test_result.gd").prepare(self):
		return
	call_deferred("_run")


func _run() -> void:
	I18n.use("en")
	var dir := ProjectSettings.globalize_path(
		"res://../../build/tests/godot/volume-control-host/" + str(Time.get_ticks_usec())
	)
	DirAccess.make_dir_recursive_absolute(dir)

	# 1. Preference validation & migration sanitization (0..130, NaN/Inf/bad types).
	check(is_equal_approx(Preferences.volume(100), 100.0), "Default volume validates to 100")
	check(is_equal_approx(Preferences.volume(130.0), 130.0), "Boost volume 130% is preserved")
	check(is_equal_approx(Preferences.volume(180.0), 130.0), "Volume clamps above 130%")
	check(is_equal_approx(Preferences.volume(-25.0), 0.0), "Volume clamps below 0%")
	check(is_equal_approx(Preferences.volume(NAN), 100.0), "NaN falls back to default 100%")
	check(is_equal_approx(Preferences.volume(INF), 100.0), "Infinity falls back to default 100%")
	check(is_equal_approx(Preferences.volume("loud"), 100.0), "String falls back to default 100%")

	var bad_cfg := ConfigFile.new()
	bad_cfg.set_value("audio", "volume", 200.0)
	bad_cfg.set_value("audio", "muted", "yes")
	check(
		(
			Migration.apply(bad_cfg)
			and is_equal_approx(float(bad_cfg.get_value("audio", "volume")), 130.0)
			and bad_cfg.get_value("audio", "muted") == false
		),
		"Settings migration clamps out-of-range volume and sanitizes non-bool muted"
	)

	# 2. Video controller: default 100%, clamping, NaN rejection, track & video switch retention.
	var host := Host.new()
	var main := Main.new()
	main.settings_path = dir.path_join("player_settings.cfg")
	var video := Video.new()
	root.add_child(video)
	video.set_process(false)
	video.platform = host
	main.video = video
	check(is_equal_approx(video.volume, 100.0) and not video.muted, "Video starts at 100% unmuted")
	check(video.open_local("file:///first.mp4", "First", 0, false), "First video opens")
	var first_id := video.media.session_id
	var audio_calls := host.calls.filter(func(c): return c[0] == "audio")
	check(
		not audio_calls.is_empty() and audio_calls.back() == ["audio", first_id, -1, 100.0, false],
		"Opening video immediately sends current volume and mute"
	)
	check(
		(
			video.set_volume(150.0)
			and is_equal_approx(video.volume, 130.0)
			and host.calls.back() == ["audio", first_id, -1, 130.0, false]
		),
		"set_volume clamps finite values above 130%"
	)
	check(
		(
			video.set_volume(-10.0)
			and is_equal_approx(video.volume, 0.0)
			and host.calls.back() == ["audio", first_id, -1, 0.0, false]
		),
		"set_volume clamps finite values below 0%"
	)
	check(
		(
			not video.set_volume(NAN)
			and not video.set_volume(INF)
			and is_equal_approx(video.volume, 0.0)
		),
		"Invalid/NaN volumes are rejected without changing state"
	)
	check(video.set_volume(120.0) and video.set_muted(true), "Boost volume and mute accepted")
	check(
		video.layout_snapshot().volume == 120.0 and video.layout_snapshot().muted == true,
		"layout_snapshot exposes volume and muted"
	)
	video.media.playback = {
		"details": {"audio_track_id": "1", "audio_tracks": [{"id": 1}, {"id": 2}]}
	}
	check(
		video.select_audio_track(2) and host.calls.back() == ["audio", first_id, 2, 120.0, true],
		"Switching audio track preserves software volume and mute"
	)
	check(video.open_local("file:///second.mp4", "Second", 0, false), "Second video opens")
	var second_id := video.media.session_id
	check(
		(
			is_equal_approx(video.volume, 120.0)
			and video.muted
			and host.calls.back() == ["audio", second_id, -1, 120.0, true]
		),
		"Opening another video preserves volume and mute and applies them immediately"
	)
	host.accepted = false
	check(
		not video.set_volume(60.0) and is_equal_approx(video.volume, 120.0) and video.muted,
		"Rejected native volume call leaves state unchanged"
	)
	check(
		not video.set_muted(false) and video.muted,
		"Rejected native mute call leaves state unchanged"
	)
	host.accepted = true
	video.set_volume(100.0)

	# 3. Inline progress-panel UI: drag, boost visuals, mute toggle, auto-unmute, reset, persistence.
	video.control.duration_ms = 60000
	video.control.observe(15000, 60000)
	video.media.state = "playing"
	video.media.playback = {
		"details": {"seekable": "yes", "partially_seekable": "no", "audio_tracks": [{"id": 1}]}
	}
	var bookmark := video.bookmark_store.add(video.local_uri, "Second", -1, 30000)
	check(not bookmark.is_empty(), "Bookmark added at 50% duration")

	var menu := Menu.new()
	main.player_menu = menu
	main.video_menu = menu
	menu.state_provider = main.presentation_coordinator._menu_state
	menu.action_requested.connect(main.playback_coordinator._on_menu_action)
	menu.adjustment_requested.connect(main.settings_controller._on_playback_adjustment)
	menu.adjustment_committed.connect(main.settings_controller._save_playback_adjustments)
	video.changed.connect(menu.refresh_values)
	root.add_child(menu)
	menu.set_process(false)
	menu.toggle()

	var rev_before := menu.layout_revision
	var snap := menu.volume_snapshot()
	check(
		(
			snap.get("visible", false)
			and snap.get("percent", "") == "100%"
			and not snap.get("boost_visible", true)
			and snap.get("mute_icon_id", 0) == Icons.texture("sound").get_instance_id()
		),
		"Initial inline volume shows 100%, sound icon, and no boost fill"
	)

	# Verify no overlap on progress row, all inside BAR_WIDTH, and bookmark aligns with seek track.
	var row_targets := [Menu.SEEK, Menu.VOLUME_MUTE, Menu.VOLUME_SLIDER, Menu.VOLUME_RESET]
	var row_controls: Array = menu.controls_snapshot().filter(
		func(item): return item.target in row_targets
	)
	check(row_controls.size() == 4, "Seek and all 3 inline volume controls are present")
	var backdrop_rect := Rect2(
		Vector2(
			menu.backdrop_snapshot().position.x - menu.backdrop_snapshot().mesh.size.x / 2.0,
			menu.backdrop_snapshot().position.y - menu.backdrop_snapshot().mesh.size.y / 2.0
		),
		menu.backdrop_snapshot().mesh.size
	)
	for i in row_controls.size():
		var r: Rect2 = row_controls[i].rect
		if row_controls[i].target == Menu.VOLUME_MUTE:
			check(minf(r.size.x, r.size.y) >= 0.050, "Mute diameter is at least 0.050")
			check(r.position.x > Menu.BAR_DIVIDER_X + 0.001, "Mute clears the divider")
		check(
			backdrop_rect.encloses(r),
			"Progress-row control %d fits completely inside backdrop" % row_controls[i].target
		)
		for j in range(i + 1, row_controls.size()):
			check(
				not r.intersects(row_controls[j].rect),
				(
					"Progress-row controls %d and %d do not overlap"
					% [row_controls[i].target, row_controls[j].target]
				)
			)

	var marker_control := control_for(menu, Menu.BookmarkMenu.GROUP)
	var expected_marker_x := Menu.BAR_SEEK_X  # 30000 / 60000 = 50% of seek track
	check(
		(
			not marker_control.is_empty()
			and is_equal_approx(marker_control.rect.get_center().x, expected_marker_x)
		),
		"Bookmark marker aligns with adjusted seek track center and width"
	)

	# Live drag capture suppresses playback sticks and updates live without rebuilding transport bar.
	var drag_start: Vector3 = menu.to_global(Vector3(slider_x_for(50.0), Menu.BAR_SEEK_Y, 1.0))
	var drag_mid: Vector3 = menu.to_global(Vector3(slider_x_for(130.0), Menu.BAR_SEEK_Y, 1.0))
	var dir_ray: Vector3 = -menu.global_basis.z
	check(
		menu.press_pointer("right_hand", drag_start, dir_ray, true), "Volume slider press captured"
	)
	check(
		menu.has_pointer_capture() and not menu.allows_playback_sticks(),
		"Volume drag capture suppresses playback thumbstick shortcuts"
	)
	check(
		(
			is_equal_approx(video.volume, 50.0)
			and menu.volume_snapshot().percent == "50%"
			and menu.volume_snapshot().mute_icon_id == Icons.texture("volume_low").get_instance_id()
			and not menu.volume_snapshot().boost_visible
		),
		"Dragging to 50% updates volume live with volume_low icon"
	)
	menu.update_pointer("right_hand", drag_mid, dir_ray, true)
	check(
		(
			is_equal_approx(video.volume, 130.0)
			and menu.volume_snapshot().percent == "130%"
			and menu.volume_snapshot().boost_visible
			and menu.volume_snapshot().mute_icon_id == Icons.texture("sound").get_instance_id()
			and menu.layout_revision == rev_before
		),
		"Dragging to 130% enables boost fill without rebuilding transport bar"
	)
	menu.release_pointer("right_hand", drag_mid, dir_ray, true)
	check(
		not menu.has_pointer_capture() and menu.allows_playback_sticks(),
		"Releasing volume drag restores playback thumbstick shortcuts"
	)

	# Persistence after drag commit.
	var saved := ConfigFile.new()
	check(
		(
			saved.load(main.settings_path) == OK
			and is_equal_approx(float(saved.get_value("audio", "volume", -1.0)), 130.0)
			and saved.get_value("audio", "muted", true) == false
		),
		"Volume release commits audio/volume and audio/muted to player_settings.cfg"
	)

	# Mute toggle preserves underlying 130%, unmute restores 130%.
	check(click_target(menu, Menu.VOLUME_MUTE), "Mute button clicks")
	check(
		(
			video.muted
			and is_equal_approx(video.volume, 130.0)
			and menu.volume_snapshot().percent == "0%"
			and menu.volume_snapshot().mute_icon_id == Icons.texture("mute").get_instance_id()
			and not menu.volume_snapshot().boost_visible
			and menu.layout_revision == rev_before
		),
		"Mute shows 0% and mute icon while preserving 130% level without rebuild"
	)
	check(click_target(menu, Menu.VOLUME_MUTE), "Unmute button clicks")
	check(
		(
			not video.muted
			and is_equal_approx(video.volume, 130.0)
			and menu.volume_snapshot().percent == "130%"
			and menu.volume_snapshot().boost_visible
		),
		"Unmuting restores 130% level and boost visual"
	)

	# Dragging while muted auto-unmutes; dragging to 0% keeps volume 0%.
	check(click_target(menu, Menu.VOLUME_MUTE) and video.muted, "Re-mute before drag test")
	drag_volume(menu, 65.0)
	check(
		(
			not video.muted
			and is_equal_approx(video.volume, 65.0)
			and menu.volume_snapshot().percent == "65%"
		),
		"Dragging volume slider above 0% while muted automatically unmutes"
	)
	drag_volume(menu, 0.0)
	check(
		(
			is_equal_approx(video.volume, 0.0)
			and menu.volume_snapshot().percent == "0%"
			and menu.volume_snapshot().mute_icon_id == Icons.texture("mute").get_instance_id()
		),
		"Dragging to 0% shows 0% and mute icon"
	)

	# Clicking % readout resets to 100% and unmutes.
	check(click_target(menu, Menu.VOLUME_MUTE) and video.muted, "Mute at 0% before reset")
	check(click_target(menu, Menu.VOLUME_RESET), "Clicking volume % readout activates reset")
	check(
		(
			not video.muted
			and is_equal_approx(video.volume, 100.0)
			and menu.volume_snapshot().percent == "100%"
			and menu.volume_snapshot().mute_icon_id == Icons.texture("sound").get_instance_id()
		),
		"Clicking volume % readout resets to 100% and unmutes"
	)
	var reset_cfg := ConfigFile.new()
	check(
		(
			reset_cfg.load(main.settings_path) == OK
			and is_equal_approx(float(reset_cfg.get_value("audio", "volume", -1.0)), 100.0)
			and reset_cfg.get_value("audio", "muted", true) == false
		),
		"Resetting volume persists 100% unmuted to player_settings.cfg"
	)

	menu.free()
	video.free()
	main.free()
	print("Volume control checks=%d failures=%d" % [checks, failures.size()])
	for failure in failures:
		push_error(failure)
	preload("res://tests/support/test_result.gd").finish(self, 0 if failures.is_empty() else 1)
