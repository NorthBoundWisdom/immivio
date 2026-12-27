extends SceneTree

const Display := preload("res://scripts/xr_display.gd")
const Rates := preload("res://scripts/playback_performance.gd")
const Quality := preload("res://scripts/display_quality.gd")
const Projected := preload("res://scripts/projected_subtitles.gd")
const Watch := preload("res://scripts/playback_stall_watch.gd")
const Hand := preload("res://scripts/hand_pointer.gd")
const Cache := preload("res://scripts/thumbnail_cache.gd")
const Memory := preload("res://scripts/file_mode_memory.gd")
const Recent := preload("res://scripts/recent_files.gd")
var failures: Array[String] = []
var time_us := 1


func _initialize() -> void:
	if not preload("res://tests/support/test_result.gd").prepare(self):
		return
	run.call_deferred()


func check(ok: bool, reason: String) -> void:
	if not ok:
		failures.append(reason)


func frames(display: RefCounted, seconds: int, fps: int) -> void:
	for i in seconds * fps:
		time_us += 1000000 / fps
		display.note_frame(time_us, 80, true)


func display_policy() -> void:
	check(Rates.video_rate(60, [60, 72, 90], 90) == 90, "90 Hz at panel ceiling")
	check(
		(
			Rates.video_rate(60, [60, 72, 90, 120], 90) == 0
			and Display.closest_refresh_rate([60, 72], 60) == 72
		),
		"Quest 2 avoids 60 Hz"
	)
	check(
		(
			Display.playback_cap(120, [72, 90, 120], true, true, true) == 120
			and Display.playback_cap(120, [72, 90], true, true, true) == 90
		),
		"PICO requires advertised 120 Hz"
	)
	var display := Display.new()
	display.climb_enabled = true
	display.note_frame(time_us, 80, true)
	for level in ["sustained_low", "sustained_high", "boost"]:
		check(display.wanted_level() == level, "Clock step " + level)
		frames(display, 2, 50)
	for width in [900, 800, 700]:
		check(
			(
				display.render_region(Vector2(1000, 1000)).size.x == width
				and display.wanted_foveation() == 3
			),
			"FFR and render region %d" % width
		)
		if width > 700:
			frames(display, 2, 50)
	for hold in [10, 20, 40, 80, 160, 320, 640, 640]:
		frames(display, hold - 1, 80)
		check(display.render_fraction() == 0.7, "Hold at floor for %ds" % hold)
		frames(display, 1, 80)
		check(display.render_fraction() == 0.8, "Retry after %ds" % hold)
		frames(display, 2, 50)
	display.set_scale_allowed(false)
	check(
		display.render_region(Vector2(1000, 1000)) == Rect2i() and display.wanted_foveation() == 0,
		"Restore full viewport"
	)
	check(
		(
			Quality.scale_label(3, Vector2i(1440, 1440), true).contains("1920 × 1920")
			and Quality.render_scale(4, true) == 1.5
		),
		"Eye sizes"
	)
	var cfg := ConfigFile.new()
	check(
		Quality.load_supersampling(cfg, true) == 0 and Quality.load_supersampling(cfg, false) == 1,
		"Compositor defaults"
	)
	cfg.set_value("video", "supersampling", 2)
	check(Quality.load_supersampling(cfg, true) == 2, "Explicit quality overrides tier")
	for step in [1, 2, 5, 10, 15, 20, 30, 60]:
		check(
			preload("res://scripts/playback_preferences.gd").seek_step(step) == step,
			"Seek step %d" % step
		)


func captions() -> void:
	var canvas := preload("res://scripts/flat_subtitle_canvas.gd").new()
	root.add_child(canvas)
	var caption := Label3D.new()
	root.add_child(caption)
	caption.text = "过期"
	caption.width = 350
	caption.font_size = 32
	caption.outline_size = 4
	caption.line_spacing = 3
	caption.offset = Vector2(1, 2)
	canvas.request(caption)
	caption.text = "字幕測試 こんにちは ".repeat(12)
	canvas.request(caption, Vector2i(256, 128))
	check(canvas.label.text.is_empty(), "Raster worker runs before label mutation")
	for i in 300:
		await process_frame
		if canvas.rect.has_area():
			break
	check(
		(
			canvas.label.text == caption.text
			and canvas.label.pixel_size == 0.5
			and canvas.label.width == 700
			and canvas.label.font_size == 64
			and canvas.label.outline_size == 8
			and canvas.label.line_spacing == 6
			and canvas.label.offset == Vector2(2, 4)
		),
		"Latest cue wins at 2x"
	)
	check(
		canvas.rect.has_area() and canvas.viewport.size.x <= 256 and canvas.viewport.size.y <= 128,
		"Long cue keeps logical rectangle"
	)
	check(
		canvas.fits_surface(caption, Transform3D.IDENTITY, Vector2(100, 100)), "Caption fits video"
	)
	caption.position.y = -100
	check(
		not canvas.fits_surface(caption, Transform3D.IDENTITY, Vector2(100, 100)),
		"Below-screen guard"
	)
	var projected := Projected.new()
	root.add_child(projected)
	var material := ShaderMaterial.new()
	material.shader = preload("res://shaders/subtitle_surface.gdshader")
	caption.text = "line\n".repeat(250)
	caption.modulate.a = 0.45
	projected.update_patch(caption, material, Basis.IDENTITY, 3, 0.063)
	check(
		(
			projected.label.get_theme_font_size("font_size") < 40
			and projected.label.size.y * projected.label.scale.y <= 700
			and projected.fade.visible
			and is_equal_approx(projected.fade.color.a, 0.45)
		),
		"Overflow and composed opacity"
	)
	caption.text = "Short"
	projected.update_patch(caption, material, Basis.IDENTITY, 3, 0.063)
	check(
		(
			projected.label.get_theme_font_size("font_size") == 40
			and not projected.label.has_theme_constant_override("line_spacing")
		),
		"No wrapping state leaks"
	)
	var viewer := Vector3(0.12, 1.5, 0.1)
	var plane := Projected.projection_plane(
		Transform3D(Basis(Vector3.UP, 0.4), Vector3(1, 1, 2)),
		Basis(Vector3.FORWARD, 0.3),
		4,
		viewer
	)
	check(
		is_equal_approx(plane.origin.distance_to(viewer), 4.0) and absf(plane.basis.x.y) > 0.1,
		"Physical plane follows the video pose"
	)
	projected.free()
	canvas.free()
	caption.free()


func bitmap_fences() -> void:
	var state := preload("res://scripts/mpv_subtitle_state.gd").new()
	state.select(1)
	state.set_delay(0.5)
	var pair := {"session_id": 1, "mpv_source_handle": 1, "source_epoch": 1, "generation": 1}
	var bitmap := {
		"version": 1,
		"visible": true,
		"x": 0,
		"y": 0,
		"width": 2048,
		"height": 2048,
		"canvas_width": 4096,
		"canvas_height": 4096
	}
	var report := pair.merged(
		{
			"command_id": 1,
			"sequence": 1,
			"track_id": 1,
			"age_ms": 0,
			"timeline_valid": true,
			"bitmap": bitmap,
			"delay_seconds": 0.0
		}
	)
	state.observe(report, 1, pair)
	check(state.bitmap.is_empty(), "Pre-sync observation rejected")
	report.delay_seconds = 0.5
	for change in [{}, {"canvas_width": 4097}, {"width": 2049}, {"x": 2049}, {"height": -1}]:
		report.sequence += 1
		report.bitmap = bitmap.merged(change, true)
		state.observe(report, 1, pair)
		check(state.bitmap.is_empty() != change.is_empty(), "Bitmap bounds " + str(change))


class AudioHost:
	extends RefCounted
	var tracks: Array = []

	func set_mpv_audio(_id: int, track: int, _volume: float, _muted: bool) -> bool:
		tracks.append(track)
		return true

	func close_mpv_video(_id: int) -> void:
		pass


class RescueHost:
	extends AudioHost
	var opens: Array = []

	func mpv_supported() -> bool:
		return true

	func set_mpv_playing(_id: int, _playing: bool) -> void:
		pass

	func open_mpv_video(
		_uri: String, at: int, _stereo: bool, _hw: bool, _tb: bool, exact: bool
	) -> int:
		opens.append([at, exact, false])
		return opens.size()

	func open_mpv_video_software(
		_uri: String, at: int, _stereo: bool, _hw: bool, _tb: bool, exact: bool
	) -> int:
		opens.append([at, exact, true])
		return opens.size()


func reopen_stall() -> void:
	var video := preload("res://scripts/mpv_video_display.gd").new(false)
	root.add_child(video)
	video.set_process(false)
	var host := RescueHost.new()
	video.platform = host
	video.open_local("content://movie/test.mp4", "test", 0, false)
	video.requested_play = true
	for attempt in 3:
		video.test_set_waiting_for_frame(false)
		video.media.state = "playing"
		var details := {"position_seconds": "8.5", "paused": "no", "paused_for_cache": "yes"}
		video.media.playback = {"details": details}
		for i in 6:
			video.check_playback_stall(attempt * 11000 + i * 1000)
		check(host.opens.size() == attempt + 1, "Buffering does not trigger a retry")
		details.paused_for_cache = "no"
		for i in range(6, 11):
			video.check_playback_stall(attempt * 11000 + i * 1000)
	check(
		(
			host.opens.size() == 3
			and host.opens[1] == [8500, true, false]
			and host.opens[2] == [8500, true, true]
		),
		"Reopen in place then software fallback"
	)
	check(
		video.media.state == "failed" and video.media.error == "MPV_PLAYBACK_STUCK",
		"Terminal repeat stops instead of looping"
	)
	video.free()


func recovery() -> void:
	var watch := Watch.new()
	watch.allow(2000)
	for i in 6:
		check(watch.sample(true, false, 1, i * 1000) == "", "Delay allowance")
	check(watch.sample(true, false, 1, 6000) == Watch.RECOVER, "Four-second stall")
	watch.observe(true, 1, 7000)
	check(watch.observe(true, 1, 11000) == Watch.STUCK, "Repeated stall")
	watch.forget()
	watch.observe(true, 1, 0)
	watch.observe(true, 1, 4000)
	watch.observe(true, 5, 5000)
	check(
		(
			watch.observe(true, 5, 9000) == Watch.NONE
			and watch.observe(true, 5, 64000) == Watch.RECOVER
		),
		"Reopen rate limit"
	)
	watch.forget()
	watch.sample(true, false, 1, 1000)
	check(watch.sample(true, false, 1, 12000) == Watch.NONE, "Sleep time excluded")
	for i in 12:
		check(watch.sample(false, true, 0, 13000 + i * 1000) == "", "Waiting for first frame")
	check(watch.sample(false, true, 0, 25000) == "no_picture", "Output rescue")
	var video := preload("res://scripts/mpv_video_display.gd").new()
	var host := AudioHost.new()
	root.add_child(video)
	video.set_process(false)
	video.platform = host
	video.media.begin(1)
	var details := {
		"audio_tracks": [{"id": 1}, {"id": 2, "commentary": true}, {"id": 3}],
		"audio_failure": {"track_id": 1, "serial": 1, "reason": "ambisonic"}
	}
	video.recover_audio(details)
	video.recover_audio(details)
	check(host.tracks == [3], "Reject alternate commentary and ignore duplicate failure")
	details.audio_failure = {"track_id": 3, "serial": 2, "reason": "unsupported"}
	video.recover_audio(details)
	check(host.tracks == [3, 0], "Silent fallback")
	video.free()


func persistence() -> void:
	var uri := "file:///movie.mp4"
	var catalog := Recent.new()
	catalog.opened(uri, "movie", true)
	check(catalog.save_progress(uri, 100, 60000, false, false), "First save")
	var sequence := catalog.sequence
	check(
		(
			catalog.save_progress(uri, 10000, 60000, false, false)
			and catalog.sequence == sequence
			and FileAccess.file_exists("user://settings/recent_progress.json")
		),
		"One-entry checkpoint"
	)
	catalog = Recent.new()
	catalog.load_saved()
	check(catalog.resume_position(uri) == 10000, "Restore current checkpoint")
	check(catalog.forget_selected([uri]) and catalog.can_undo(), "Undo available")
	catalog.save_progress(uri, 11000, 60000, false, true)
	check(
		(
			catalog.lookup(uri).is_empty()
			and catalog.restore()
			and catalog.resume_position(uri) == 10000
		),
		"Suppression and undo"
	)
	var key := Memory.key_for(uri)
	var mode := {
		"geometry": 2,
		"stereo_sbs": true,
		"swap_eyes": false,
		"stereo_horizontal": 999,
		"stereo_vertical": 2.0
	}
	var payload := JSON.stringify({"entries": {key: {"mode": mode, "updated": 1}}, "sequence": 1})
	var file := FileAccess.open("user://settings/file_modes_0.json", FileAccess.WRITE)
	file.store_string(
		JSON.stringify(
			{
				"schema_version": 2,
				"sequence": 1,
				"payload_json": payload,
				"payload_sha256": payload.sha256_text()
			}
		)
	)
	file.close()
	var memory := Memory.new()
	memory.load_saved()
	var fixed := memory.lookup(uri)
	check(
		(
			fixed.get("stereo_horizontal") == 0
			and fixed.get("stereo_vertical") == 2
			and fixed.get("geometry") == 2
		),
		"Repair one legacy field"
	)
	var identity := "usb://stable/" + "a".repeat(64) + "/film.mp4"
	memory.register_usb_identity("usb://old/film.mp4", identity)
	check(
		memory.remember("usb://old/film.mp4", fixed) and memory.save(), "Persist stable USB alias"
	)
	memory = Memory.new()
	memory.load_saved()
	memory.register_usb_identity("usb://new/film.mp4", identity)
	check(memory.lookup("usb://new/film.mp4") == fixed, "Remount resolves same movie")


func arbitration() -> void:
	var presence := preload("res://scripts/controller_presence.gd").new()
	presence.pico = true
	var tracker := XRControllerTracker.new()
	tracker.name = "right_hand"
	tracker.profile = "/interaction_profiles/bytedance/pico4_controller"
	XRServer.add_tracker(tracker)
	var pose := Transform3D.IDENTITY
	for i in 2:
		pose.origin.x += 0.02
		tracker.set_pose(
			"aim", pose, Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH
		)
		presence.update("right_hand", 0.01)
	check(
		presence.controllers_only() and presence.suppresses_gestures("left_hand"),
		"PICO suppresses opposite hand"
	)
	presence.update("right_hand", 3)
	check(not presence.controllers_only(), "Idle controller released")
	pose.basis = Basis(Vector3.UP, 0.2)
	tracker.set_pose("aim", pose, Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)
	presence.update("right_hand", 0.01)
	check(presence.controllers_only(), "Rotation reclaims a stationary controller")
	presence.update("right_hand", 3)
	tracker.set_input("trigger", 0.3)
	presence.update("right_hand", 0.01)
	check(presence.controllers_only(), "Analog input reclaims controller")
	tracker.set_input("trigger", 0.0)
	var joints := XRHandTracker.new()
	joints.name = "/user/hand_tracker/right"
	joints.has_tracking_data = true
	joints.set_hand_joint_flags(XRHandTracker.HAND_JOINT_PALM, Hand.POSITION_FLAGS)
	joints.set_hand_joint_transform(XRHandTracker.HAND_JOINT_PALM, pose)
	XRServer.add_tracker(joints)
	presence.update("right_hand", 4)
	check(presence.controllers_only(), "Held palm prevents idle timeout")
	XRServer.remove_tracker(joints)
	XRServer.remove_tracker(tracker)
	var pointer := Hand.new()
	var joint := {
		"source": "hand", "ray": [Vector3.ZERO, Vector3.FORWARD], "ratio": 0.4, "wrist_yaw": 0.3
	}
	for i in 2:
		pointer.update(joint, 0.01)
	check(pointer.ray[1].x < -0.2, "Wrist yaw steers the knuckle ray")
	joint.ratio = 0.25
	check(
		not pointer.update(joint, 0.01).pressed and pointer.update(joint, 0.01).pressed,
		"Two close samples"
	)
	joint.ratio = 0.31
	for i in 2:
		pointer.update(joint, 0.01)
	joint.ratio = 0.24
	for i in 30:
		check(
			not pointer.update(joint, 0.01).pressed, "Rapid re-close remains suppressed until open"
		)
	var hand := Hand.new()
	var sample := {
		"source": "hand",
		"provider": "hand_profile",
		"ray": [Vector3.ZERO, Vector3.FORWARD],
		"pinch_value": 0.1
	}
	hand.update(sample, 0.01)
	sample.pinch_value = 0.9
	check(hand.update(sample, 0.01).pressed, "Ultra float press")
	sample.pinch_value = 0.4
	check(not hand.update(sample, 0.01).released, "Ultra holds")
	sample.pinch_value = 0.25
	check(hand.update(sample, 0.01).released, "Ultra releases")


func retained_rows() -> void:
	var menu := preload("res://scripts/library_menu.gd").new()
	root.add_child(menu)
	menu.set_process(false)
	menu.section = menu.Section.LOCAL
	menu.list_view = true
	for i in 1000:
		menu.sources.local_entries.append(
			{"title": "movie%04d.mp4" % i, "uri": "file:///movie%04d.mp4" % i, "icon": "video"}
		)
	menu.visible = true
	menu.refresh()
	var before: Dictionary = {}
	for button in menu.controls_snapshot():
		before[button.target] = button.node.instance_id
	menu.stick_scroll(-1, 1.05 / (menu.VISIBLE_ROWS * menu.STICK_SPEED))
	var first := menu.controls_snapshot().filter(
		func(button): return button.target == menu.ROW_BASE
	)
	check(
		(
			first.size() == 1
			and floori(menu.scroll) == 1
			and first[0].node.instance_id == before.get(menu.ROW_BASE + 1)
		),
		"Scroll adopts the next row and preserves its node"
	)
	menu.free()
	var compositor := preload("res://scripts/xr_menu_compositor.gd")
	check(
		(
			compositor.resolution(true).x < compositor.resolution(false).x
			and is_equal_approx(compositor.resolution(true).aspect(), 1.5)
		),
		"Low-end compositor preserves aspect"
	)


func thumbnails() -> void:
	Cache.clear()
	var image := Image.create(320, 180, false, Image.FORMAT_RGB8)
	for key in ["one", "two", "three"]:
		Cache.store(key, image, "preview")
	Cache.finish()
	check(FileAccess.file_exists(Cache.INDEX_FILE), "Binary metadata")
	Cache.clear_memory()
	for key in ["one", "two", "three"]:
		check(Cache.texture(key) == null, "Cold read queued")
	var before := Cache.revision
	for i in 300:
		await process_frame
		var previous := Cache.revision
		for j in 5:
			Cache.poll()
		check(Cache.revision - previous <= 1, "One upload per frame")
		if Cache.revision >= before + 3:
			break
	check(
		(
			Cache.texture("one") != null
			and Cache.texture("two") != null
			and Cache.texture("three") != null
		),
		"Cold JPEGs uploaded"
	)
	Cache.clear_memory()
	Cache.texture("one")
	Cache.poll()
	Cache.clear_in_background()
	Cache.finish()
	check(Cache.usage() == Vector2i.ZERO and not Cache.has("one"), "Clear discards in-flight reads")


func run() -> void:
	display_policy()
	arbitration()
	bitmap_fences()
	recovery()
	reopen_stall()
	persistence()
	await captions()
	retained_rows()
	await thumbnails()
	for failure in failures:
		push_error(failure)
	preload("res://tests/support/test_result.gd").finish(self, 0 if failures.is_empty() else 1)
