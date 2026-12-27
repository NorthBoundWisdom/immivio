extends SceneTree

const Result := preload("res://tests/support/test_result.gd")
const Main := preload("res://scripts/main.gd")
const Player := preload("res://tests/test_player_menu.gd")
const Library := preload("res://scripts/library_menu.gd")
const I18n := preload("res://scripts/i18n.gd")
const URI := "file:///p0/episode.mp4"
var checks := 0
var failures := []
var app: Node3D
var video: Node3D
var menu: Node3D
var bridge := Bridge.new()


class Bridge:
	extends Player.Host
	signal mpv_state(id: int, payload: String)
	signal sound_output_probed(id: int, payload: String)
	signal media_list(id: int, payload: String)
	var events := []
	var preview := {}
	var cache := 0
	var reject_long := false

	func set_mpv_speed(id: int, rate: float) -> bool:
		calls.append(["speed", id, rate])
		return true

	func set_mpv_network_cache_mib(value: int) -> bool:
		cache = value
		return true

	func mpv_network_stats(_id: int) -> String:
		return '{"read_bytes_per_second":2097152,"buffer":{"cached_bytes":1048576},"network_cache_mib":512}'

	func set_mpv_file_audio(id: int, step: int, boost: bool) -> bool:
		calls.append(["mix", id, step, boost])
		return true

	func set_mpv_sync_with_secondary(id: int, sub: int, sound: int, second: int) -> bool:
		if reject_long and (absi(sub) > 10000 or absi(second) > 10000):
			return false
		calls.append(["sync", id, sub, sound, second])
		return true

	func set_mpv_secondary_subtitle(_id: int, _track: int) -> bool:
		return true

	func pump_mpv_text_subtitles(id: int) -> bool:
		calls.append(["pump", id])
		return true

	func frame_step_mpv_video(id: int, forward: bool) -> bool:
		calls.append(["frame", id, forward])
		return true

	func external_input_poll() -> String:
		return "" if events.is_empty() else JSON.stringify(events.pop_front())

	func media_server_preview(payload: String) -> int:
		preview = JSON.parse_string(payload)
		return 65

	func revise_mpv_video(
		id: int, stereo: bool, position: int, _tb := false, _exact := false
	) -> int:
		calls.append(["revise", id, stereo, position])
		return id + 1

	func video_layer_filters_supported() -> bool:
		return true

	func video_layer_color_scale_bias() -> bool:
		return true

	func video_layer_alpha_blend() -> bool:
		return true


class Server:
	extends "res://tests/test_media_servers.gd".Platform
	var dedicated := []

	func media_server_home(payload: String) -> int:
		dedicated.append("home")
		return media_server_request(payload)

	func media_server_search_all(payload: String) -> int:
		dedicated.append("search")
		return media_server_request(payload)


func check(ok: bool, label: String) -> void:
	checks += 1
	if not ok:
		failures.append(label)


func _initialize() -> void:
	if Result.prepare(self):
		run.call_deferred()


func state() -> void:
	video.test_set_waiting_for_frame(false)
	bridge.mpv_state.emit(
		video.media.session_id,
		JSON.stringify(
			{
				"state": "playing",
				"details":
				{
					"duration_seconds": 600,
					"position_seconds": 12,
					"seekable": "yes",
					"audio_tracks": [{"id": 1, "language": "en"}, {"id": 2, "language": "de"}],
					"subtitle_tracks":
					[
						{"id": 3, "language": "ja", "codec": "subrip"},
						{"id": 4, "language": "es", "codec": "subrip"}
					]
				}
			}
		)
	)


func run() -> void:
	app = Main.new()
	root.add_child(app)
	app.set_process(false)
	app.report_timer.stop()
	video = app.video
	menu = app.player_menu
	video.set_process(false)
	video.platform = bridge
	app.test_setting_changed("language", "en")
	app.test_setting_changed("network_cache_mib", 512)
	app.test_setting_changed("audio_language", "de")
	app.test_setting_changed("subtitle_language", "ja")
	check(video.open_local(URI, "episode.mp4"), "Open video")
	state()
	app.test_show_player_menu()
	app.video_layers.update_capabilities(bridge)
	check(
		(
			app.video_layers.filters_supported
			and app.video_layers.color_scale_bias
			and app.video_layers.alpha_blend
		),
		"Compositor capabilities"
	)
	check(
		bridge.cache == 512 and video.audio_track_id == 2 and video.subtitles.requested_track == 3,
		"Cache and startup languages"
	)
	bridge.sound_output_probed.emit(6, '{"frames_400ms":0,"frames_1200ms":0}')
	check(not video.sound_warning, "Stale probe ignored")
	bridge.sound_output_probed.emit(7, '{"frames_400ms":0,"frames_1200ms":0}')
	menu.test_activate(808)
	check(
		video.sound_warning and menu.text_snapshot().contains("Continue without sound"),
		"Probe prompts for silent playback"
	)
	menu.test_activate(808)
	menu.test_activate(12)
	check(menu.text_snapshot().contains("2.00 MiB/s"), "Live network information")
	bridge.mpv_state.emit(7, '{"source_epoch_change":{"previous":1,"next":2}}')
	check(
		(
			video.media.session_id == 8
			and video.media.error.is_empty()
			and bridge.calls.has(["revise", 7, false, -1])
		),
		"New source epoch revises the decoder"
	)
	state()
	sound()
	viewing()
	await transport()
	inputs()
	await servers()
	locales()
	app.free()
	for failure in failures:
		push_error(failure)
	print("P0 integration checks=%d failures=%d" % [checks, failures.size()])
	Result.finish(self, 0 if failures.is_empty() else 1)


func option(key: String, value: Variant) -> void:
	menu.choices.changed.emit(key, value)


func sound() -> void:
	menu.test_activate(menu.QUICK_SPEED)
	menu.test_activate(menu.PlaybackPopups.tab_target("audio"))
	check(menu.text_snapshot().contains("Boost quiet sounds"), "Playback popup available")
	option("gain_step", 24)
	option("quiet_boost", true)
	check(
		bridge.calls.has(["mix", 8, 24, true]) and video.volume == 100,
		"File mix independent of global volume"
	)
	video.requested_play = false
	menu.secondary_subtitle_requested.emit(4)
	menu.subtitle_requested.emit(3)
	check(bridge.calls.has(["pump", 8]), "Paused text track switch pumps subtitles")
	menu.test_activate(menu.SYNC_SETTINGS)
	check(menu.choices.sliders.size() == 3, "Separate secondary timing")
	bridge.reject_long = true
	option("subtitle_delay_ms", 60000)
	check(
		video.subtitle_delay_ms == 0 and video.sync_rejected,
		"A bridge that refuses a long delay leaves timing unchanged"
	)
	bridge.reject_long = false
	option("subtitle_delay_ms", 60000)
	option("secondary_delay_ms", -60000)
	option("audio_delay_ms", 10000)
	check(bridge.calls.has(["sync", 8, 60000, 10000, -60000]), "Full three-channel timing")
	menu.test_activate(110)
	menu.test_activate(menu.PlaybackPopups.tab_target("appearance"))
	for pair in [
		["subtitle_backdrop", true],
		["subtitle_line", 2],
		["subtitle_style", "black_lemon_bold"],
		["subtitle_eye", 1],
		["subtitle_pop_out", 60.0],
		["subtitle_tint", "cyan"]
	]:
		if pair[0] == "subtitle_eye":
			menu.test_activate(menu.PlaybackPopups.tab_target("caption_depth"))
		option(pair[0], pair[1])
		check(video.get(pair[0]) == pair[1], pair[0])
	video.subtitles.text = "first\nsecond"
	video.dual_subtitles.state.text = "uno\ndos"
	check(
		video.dual_subtitles.compose(video.subtitle_line) == "second\ndos",
		"Both languages use line selection"
	)
	menu.action_requested.emit("frame_back")
	menu.action_requested.emit("frame_forward")
	check(
		bridge.calls.has(["frame", 8, false]) and bridge.calls.has(["frame", 8, true]),
		"Paused frame step in both directions"
	)
	video.open_local(URI, "episode.mp4")
	state()
	check(
		(
			video.gain_step == 24
			and video.quiet_boost
			and video.secondary_delay_ms == -60000
			and video.subtitle_delay_ms == 60000
			and video.audio_delay_ms == 10000
		),
		"Reopen restores per-track timing and file mix"
	)


func viewing() -> void:
	menu.test_activate(menu.MODE)
	menu.test_activate(menu.PlaybackPopups.tab_target("picture"))
	option("edit_locked", true)
	option("video_aspect_factor", 1.5)
	check(video.video_aspect_factor == 1.0, "Screen edit lock blocks aspect changes")
	option("edit_locked", false)
	option("mirror_h", true)
	option("mirror_v", true)
	option("video_aspect_preset", "4:3")
	option("video_aspect_factor", 1.1)
	option("crop_mode", "auto")
	check(video.black_bars.automatic, "Automatic crop armed")
	var still := Image.create_empty(320, 180, false, Image.FORMAT_RGBA8)
	still.fill_rect(Rect2i(0, 18, 320, 144), Color.WHITE)
	var measured: Dictionary = video.Bars.measure(still)
	for i in 3:
		video.receive_picture_analysis(
			video.media.session_id, "bars", video.black_bars.epoch, measured
		)
	check(
		is_equal_approx(video.material.get_shader_parameter("video_trim").y, 0.1),
		"Confirmed crop reaches eye material"
	)
	option("crop_mode", "manual")
	option("crop_top", 0.1)
	var size: Vector2 = video.composition_geometry().size
	check(
		(
			is_equal_approx(size.x / size.y, 4.4 / 3.0)
			and video.material.get_shader_parameter("video_trim").y > 0.09
		),
		"Per-eye ratio and manual trim"
	)
	check(video.material.get_shader_parameter("mirror_axes") == Vector2.ONE, "Both flip axes")
	menu.test_activate(menu.QUICK_COLOR)
	menu.test_activate(menu.PlaybackPopups.tab_target("passthrough"))
	option("chroma", true)
	option("chroma_preset", "blue")
	option("chroma_similarity", 0.65)
	check(
		(
			video.chroma.wanted()
			and video.chroma_memory.lookup(URI).preset == "blue"
			and app.video_layers.chroma == video.chroma
		),
		"Chroma saved and routed"
	)
	video.set_alpha(true)
	check(not video.chroma.wanted(), "Mask and key are exclusive")
	video.set_alpha(false)
	video.panel.visible = true
	menu.action_requested.emit("draw_window")
	check(
		(
			video.window.drawing()
			and video.window.press(
				"right_hand", video.panel.global_position + Vector3.BACK, Vector3.FORWARD
			)
		),
		"Window drawing begins"
	)
	app.test_pointer_release("trigger_click", "right_hand")
	check(video.window.shown(), "Release commits window")
	menu.action_requested.emit("window")
	video.open_local(URI, "episode.mp4")
	check(
		(
			video.black_bars.manual
			and video.mirror_axes == Vector2i.ONE
			and video.video_aspect_preset == "4:3"
		),
		"File viewing preferences restored"
	)
	video.set_projection(1)
	state()
	app.test_show_player_menu()
	menu.test_activate(menu.IPD_SETTINGS)
	check(
		(
			not video.alignment.enabled
			and Player.choose_setting(menu, "auto_vertical", true)
			and video.alignment.enabled
		),
		"Alignment opt-in by ray"
	)
	for i in 4:
		check(video.alignment.ready(500000 * i, 2000 * i), "Alignment read accepted")
		video.receive_picture_analysis(
			video.media.session_id, "alignment", video.alignment.epoch, 4.0
		)
	check(
		absf(video.material.get_shader_parameter("stereo_offset").y) > 0.004,
		"Matched vertical offset rendered"
	)
	option("stereo_size", 35)
	check(
		(
			video.material.get_shader_parameter("stereo_size_offset").length() > 1
			and video.mode_memory.lookup(URI).stereo_size == 35
		),
		"Stereo size and persistence"
	)
	option("stereo_vertical", 0.5)
	check(not video.alignment.enabled, "Manual adjustment disables automatic alignment")
	video.panel.visible = true
	app.test_setting_changed("playback_menu_depth", "mono")
	check(menu.zero_parallax, "Mono menu selects centre-view compositing")
	app.test_setting_changed("playback_menu_depth", "default")
	check(not menu.zero_parallax, "Default bar restores stereo")
	option("lock_distance", 2.5)
	option("space_lock", true)
	check(
		(
			video.space_lock.enabled
			and is_equal_approx(video.panel.global_basis.get_scale().x, 0.05)
			and not video.set_immersive_adjustment("view_zoom", 1)
		),
		"Space lock world scale and edit guard"
	)
	option("space_lock", false)
	option("view_zoom", 3.0)
	check(video.view_zoom == 3.0, "Far zoom")
	video.panel.visible = true
	video.requested_play = true
	menu.action_requested.emit("globe")
	video.receive_picture_analysis(
		video.media.session_id, "globe", 0, Image.create_empty(32, 16, false, Image.FORMAT_RGB8)
	)
	check(
		video.globe.active() and not video.panel.visible and not video.requested_play,
		"Globe pauses the same session"
	)
	app.globe_menu.test_activate(1)
	video.test_step(0.5)
	check(not video.globe.active() and video.requested_play, "Globe exit restores playback")
	option("viewing_lock", true)
	check(app.input_coordinator.hand_lock.locked, "Viewing hand lock enabled")
	option("viewing_lock", false)
	video.open_local("file:///360_TB.mp4", "360_TB.mp4")
	video.media.format = {"width": 4096, "height": 4096}
	menu.action_requested.emit("stereo_auto")
	check(video.geometry == 3 and video.top_bottom, "360 TB recheck")
	app.test_setting_changed("match_filename", false)
	app.test_setting_changed("match_frames", false)
	video.enable_auto_stereo()
	check(video.geometry == 0 and not video.stereo_sbs, "Filename and picture matching disabled")
	app.test_setting_changed("match_filename", true)
	app.test_setting_changed("match_frames", true)
	video.open_local(URI, "episode.mp4")
	state()
	app.test_show_player_menu()
	menu.test_activate(menu.QUICK_COLOR)
	menu.test_activate(menu.PlaybackPopups.GRADE_NEXT)
	check(
		(
			Player.choose_setting(menu, "gamma", video.ColorGrade.limits("gamma").x + 0.08)
			and video.color_grade.values().gamma > 1.0
		),
		"Left end of gamma slider is inverted"
	)


func transport() -> void:
	video.requested_play = true
	menu.test_activate(menu.QUICK_SPEED)
	menu.test_activate(menu.PlaybackPopups.tab_target("playback"))
	option("skip_intro", 30)
	option("skip_outro", 60)
	video.open_local(URI, "episode.mp4", 75000)
	check(bridge.calls.has(["open", URI, 75000, true]), "Resume bypasses intro")
	video.open_local(URI, "episode.mp4")
	check(bridge.calls.has(["open", URI, 30000, true]), "Fresh start skips intro")
	state()
	video.control.observe(35000, 600000)
	video.skip_range.tick()
	video.skip_range.tick()
	video.control.observe(550000, 600000)
	video.skip_range.tick()
	check(video.skip_range.finished(), "Outro requests automatic queue advance")
	var next_uri := "file:///p0/next.mp4"
	app.playback_queue.replace([{"uri": URI, "title": "First"}, {"uri": next_uri, "title": "Next"}])
	await process_frame
	check(
		video.local_uri == next_uri and bridge.calls.has(["open", next_uri, 30000, false]),
		"Queue advances with folder intro applied"
	)
	video.open_local(URI, "episode.mp4", 0, true, "", {"bookmark": true})
	check(bridge.calls.has(["open", URI, 0, true]), "Explicit zero bookmark bypasses intro")
	state()
	for pos in [40000, 50000]:
		video.control.observe(pos, 600000)
		menu.action_requested.emit("add_bookmark")
	app.test_show_player_menu()
	menu.test_activate(808)
	menu.test_activate(menu.PlaybackPopups.tab_target("repeat"))
	menu.test_activate(830)
	menu.test_activate(830)
	check(
		video.bookmark_loop.snapshot().bookmark_loops.size() == 1,
		"A and B saved by permanent marker id"
	)
	menu.test_activate(832)
	check(video.bookmark_loop.active and video.control.target_ms == 40000, "Loop starts at A")
	app.test_show_player_menu()
	menu.test_activate(808)
	menu.test_activate(menu.PlaybackPopups.tab_target("toolbar"))
	menu.test_activate(841)
	check(
		(
			menu.toolbar.buttons.front() == "forward"
			and app.settings.get_value("controls", "toolbar", []).front() == "forward"
		),
		"Toolbar order persists"
	)
	video.open_local("file:///other/test.mp4", "test")
	state()


func inputs() -> void:
	menu.dismiss()
	app.library_menu.dismiss()
	video.requested_play = true
	app.test_setting_changed("binding/right_hand/primary_click", "speed_hold")
	app.test_setting_changed("hold_speed", 3.0)
	var input: RefCounted = app.input_coordinator
	input.controls.external.assign("right_hand/primary_click", "android:85")
	bridge.events.append({"kind": "key", "keycode": 85, "action": "down"})
	input.poll_external()
	check(video.playback_speed == 3.0, "External key starts configured hold")
	bridge.events.append({"kind": "key", "keycode": 85, "action": "up"})
	input.poll_external()
	check(video.playback_speed == 1.0, "External key restores speed")
	bridge.events.append({"kind": "mouse_motion", "dx": 100, "dy": 0})
	input.poll_external()
	check(
		input.mouse.owning and input.mouse.direction() != Vector3.FORWARD,
		"Bluetooth mouse steers ray"
	)
	input.mouse.reset()
	check(input.mouse.aim_ray(Transform3D.IDENTITY, false)[1] == Vector3.FORWARD, "Head fallback")
	var tracker := XRControllerTracker.new()
	tracker.set_tracker_profile(input.xr_mouse.PROFILE)
	tracker.set_pose(
		"mouse_ray",
		Transform3D.IDENTITY,
		Vector3.ZERO,
		Vector3.ZERO,
		XRPose.XR_TRACKING_CONFIDENCE_HIGH
	)
	var sent := []
	input.xr_mouse.poll(tracker, Basis.IDENTITY, Transform3D.IDENTITY, input.mouse, sent.append)
	tracker.set_input("mouse_left", true)
	input.xr_mouse.poll(tracker, Basis.IDENTITY, Transform3D.IDENTITY, input.mouse, sent.append)
	check(
		sent.size() == 1 and not input.xr_mouse.accepts("mouse", false),
		"XR mouse claims clicks without Android duplicates"
	)
	app.test_setting_changed("alignment_hand", "left_hand")
	check(input.immersive.alignment_hand == "left_hand", "Swappable grip alignment")


func servers() -> void:
	var library := Library.new()
	root.add_child(library)
	var server := Server.new()
	library.attach_platform(server)
	library.toggle()
	library.test_activate(Library.NAV_BASE + Library.Section.MEDIA_SERVER)
	var browser: RefCounted = library.server_browser
	browser.server = {"id": "nas", "provider": "emby", "name": "NAS"}
	browser.open_home()
	server.answer(
		server.next,
		{
			"capabilities": {"home_layout": "libraries", "home_latest": true},
			"libraries": [{"id": "movies", "title": "Films"}]
		}
	)
	server.answer(
		server.next,
		{
			"latest":
			[
				{
					"library": {"id": "movies", "title": "Films"},
					"items": [{"id": "1", "title": "New", "has_cover": false}]
				}
			]
		}
	)
	check(
		browser.rows().any(func(row): return row.get("detail", "") == "Latest · Films"),
		"Latest library rows"
	)
	browser.action(browser.ACTION + 2)
	browser.text = "new"
	browser.action(browser.ACTION + 26)
	check(
		server.dedicated.has("search") and server.requests[server.next].all_libraries,
		"Cross-library search"
	)
	library.account_panel.start("server", "emby")
	library.account_panel.field = "client_name"
	library.account_panel.input("append", "Cinema")
	check(
		(
			"client_name" in library.account_panel.fields
			and server.account_sessions[server.account_next].fields.client == "Cinema"
		),
		"Client name reaches native field"
	)
	library.free()
	server.free()
	var uri := "medialib://nas/scene/abc"
	video.open_local(
		uri,
		"Film",
		0,
		true,
		"",
		{
			"markers":
			[{"position_ms": 0, "title": "First"}, {"position_ms": 12345, "title": "Second"}]
		}
	)
	state()
	app.test_show_player_menu()
	menu.test_activate(808)
	menu.test_activate(menu.PlaybackPopups.tab_target("chapters"))
	check(menu.text_snapshot().contains("Second"), "Server chapter list")
	var ray := menu.to_global(Vector3(menu.BAR_SEEK_X, menu.BAR_SEEK_Y, 1))
	menu.update_pointer("right_hand", ray, -menu.global_basis.z, true)
	check(bridge.preview.get("scene_id") == "abc", "Hover requests server preview")
	if not bridge.preview.is_empty():
		var jpg := Image.create(8, 8, false, Image.FORMAT_RGB8).save_jpg_to_buffer()
		bridge.media_list.emit(
			65,
			JSON.stringify(
				{
					"generation": bridge.preview.generation,
					"state": "ready",
					"available": true,
					"image": Marshalls.raw_to_base64(jpg),
					"start_ms": 0,
					"end_ms": 600000
				}
			)
		)
		for i in 50:
			await process_frame
			menu.update_pointer("right_hand", ray, -menu.global_basis.z, true)
			if menu.seek_card.shown():
				break
		check(menu.seek_card.shown(), "BIF or Trickplay image displayed")


func locales() -> void:
	app.test_show_library_menu()
	var library: Node3D = app.library_menu
	library.test_activate(Library.NAV_BASE + Library.Section.SETTINGS)
	library.test_activate(Library.TAB_BASE + Library.CONTROLS_TAB)
	check(
		library.rows.any(func(row): return row.get("key") == "binding/right_hand/primary_click"),
		"Controller binding rows on Controls tab"
	)
	library.test_activate(Library.TAB_BASE + Library.PLAYBACK_TAB)
	var audio := []
	for row in library.rows:
		if row.get("key") == "audio_language":
			audio = row.choices.map(func(choice): return choice.value)
	check(
		"original" in audio and audio.size() == 30,
		"27 languages, system, video default and original"
	)
	library.test_activate(Library.TAB_BASE + Library.GENERAL_TAB)
	for code in ["en", "zh", "zh_Hant", "ja", "es", "ko", "de"]:
		app.test_setting_changed("language", code)
		var options := []
		for row in library.rows:
			if row.get("key") == "language":
				options = row.choices.map(func(choice): return choice.value)
		check(
			(
				I18n.language == code
				and code in options
				and (code == "en" or I18n.t("Space lock") != "Space lock")
			),
			"Language " + code
		)
