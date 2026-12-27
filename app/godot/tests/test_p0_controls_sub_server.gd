extends SceneTree
const Skip := preload("res://scripts/skip_range.gd")
const Speed := preload("res://scripts/speed_hold.gd")
const Step := preload("res://scripts/frame_step.gd")
const Loop := preload("res://scripts/bookmark_loop.gd")
const Store := preload("res://scripts/bookmark_store.gd")
const Bookmarks := preload("res://scripts/bookmark_menu.gd")
const Toolbar := preload("res://scripts/toolbar_editor.gd")
const Bindings := preload("res://scripts/controller_bindings.gd")
const Controls := preload("res://scripts/controls_page.gd")
const External := preload("res://scripts/external_input.gd")
const Mouse := preload("res://scripts/mouse_pointer.gd")
const Tracker := preload("res://scripts/xr_mouse.gd")
const Dot := preload("res://scripts/head_dot.gd")
const Whisper := preload("res://scripts/file_whisper_memory.gd")
const Language := preload("res://scripts/track_language.gd")
const Preference := preload("res://scripts/track_preference.gd")
const Timing := preload("res://scripts/file_subtitle_timing.gd")
const Audio := preload("res://scripts/file_audio_timing.gd")
const Dual := preload("res://scripts/dual_subtitles.gd")
const Style := preload("res://scripts/subtitle_style.gd")
const Depth := preload("res://scripts/subtitle_depth.gd")
const Palette := preload("res://scripts/caption_palette.gd")
const Points := preload("res://scripts/timeline_points.gd")
const Source := preload("res://scripts/timeline_point_source.gd")
const Pictures := preload("res://scripts/timeline_point_pictures.gd")
const Timeline := preload("res://scripts/timeline_markers.gd")
const Card := preload("res://scripts/seek_card.gd")
const Home := preload("res://scripts/media_server_home.gd")
const Gallery := preload("res://scripts/media_server_gallery.gd")
const Naming := preload("res://scripts/media_naming.gd")
const I18n := preload("res://scripts/i18n.gd")
const URI := "file:///shows/s1/ep1.mp4"
const HAND := "right_hand"
var checks := 0
var failures: Array[String] = []


class Player:
	extends Node3D
	const SeekPolicy := preload("res://scripts/seek_policy.gd")
	var control := preload("res://scripts/playback_control.gd").new()
	var media := preload("res://scripts/mpv_media_state.gd").new()
	var subtitles := preload("res://scripts/mpv_subtitle_state.gd").new()
	var local_uri := URI
	var bookmark_store := Store.new()
	var playback_speed := 1.25
	var requested_play := true
	var loop_enabled := false
	var seeks := []

	func _init() -> void:
		media.begin(5)
		media.state = "playing"
		media.playback = {"details": {"container_fps": "25", "seekable": "yes"}}
		media.last_pair = {"session_id": 5, "source_pts_verified": true, "pts_us": 2000000}
		control.observe(0, 600000)

	func set_playback_speed(rate: float) -> bool:
		playback_speed = rate
		return true

	func bookmark_seekable() -> bool:
		return media.accepts(media.session_id)

	func bookmark_scope() -> String:
		return "1|" + bookmark_store.resolve(local_uri)

	func toggle_play() -> void:
		requested_play = not requested_play

	func seek_absolute(ms: int, mode: String) -> bool:
		seeks.append([ms, mode])
		control.seek_absolute(ms)
		return true

	func land(position: int) -> void:
		control.take_pending()
		control.first_frame(position)


func check(ok: bool, message: String) -> void:
	checks += 1
	if not ok:
		failures.append(message)


func _initialize() -> void:
	if not preload("res://tests/support/test_result.gd").prepare(self):
		return
	run.call_deferred()


func run() -> void:
	I18n.use("en")
	var player := Player.new()
	transport(player)
	loops(player)
	inputs()
	sound_and_text(player)
	player.free()
	await servers()
	locales()
	print("P0 controls checks=%d failures=%d" % [checks, failures.size()])
	for message in failures:
		push_error(message)
	preload("res://tests/support/test_result.gd").finish(self, 0 if failures.is_empty() else 1)


func transport(p: Player) -> void:
	var skip := Skip.new(p)
	skip.begin(URI, {}, {}, true, true)
	skip.set_length(Skip.INTRO, 400)
	skip.set_length(Skip.OUTRO, -4)
	check(skip.intro_ms == 300000 and skip.outro_ms == 0, "Skip bounds")
	p.control.observe(12500, 600000)
	check(
		skip.take_here(Skip.INTRO) and skip.intro_ms == 13000 and not skip.take_here(Skip.OUTRO),
		"Set here rounds from the right endpoint"
	)
	p.control.observe(580000, 600000)
	check(skip.take_here(Skip.OUTRO) and skip.commit(), "Save folder lengths")
	skip = Skip.new(p)
	p.local_uri = "file:///shows/s1/ep2.mp4"
	skip.begin(p.local_uri, {}, {}, true, true)
	check(
		skip.opening(0, 600000) == 13000 and skip.end_ms() == 580000, "Next episode inherits skip"
	)
	check(
		(
			skip.opening(0, 40000) == 0
			and skip.opening(8500) == 8500
			and skip.opening(0, 600000, true) == 0
		),
		"Short, resumed and bookmarked playback"
	)
	var advances := [0]
	skip.advance_requested.connect(func(): advances[0] += 1)
	skip.tick()
	check(advances[0] == 0, "Starting inside outro never advances")
	p.control.observe(570000, 600000)
	skip.tick()
	p.control.observe(580001, 600000)
	skip.tick()
	skip.tick()
	check(advances[0] == 1 and skip.finished(), "Advance once on natural crossing")
	skip.hold()
	check(not p.requested_play, "Last queue item holds")
	p.requested_play = true
	skip.manual_seek()
	skip.tick()
	check(advances[0] == 1, "Seek into credits")
	for id in ["1", "2", "3"]:
		p.local_uri = "medialib://nas/scene/" + id
		skip.begin(p.local_uri, {}, {"season_id": "a" if id != "3" else "b"}, true, true)
		if id == "1":
			skip.set_length(Skip.INTRO, 25)
			check(skip.commit(), "Save season")
		else:
			check(skip.opening(0) == (25000 if id == "2" else 0), "Season scope " + id)
	p.local_uri = URI
	var speed := Speed.new()
	check(
		(
			not speed.pushed(HAND, Vector2.UP, true)
			and not speed.pushed(HAND, Vector2.ZERO, true)
			and speed.pushed(HAND, Vector2(0, 1), true)
		),
		"Arm chord from neutral"
	)
	var keys := ["grip_click", "trigger_click", "stick_up"]
	check(
		speed.begin(p, HAND, keys, Speed.normalize(NAN), 0) and p.playback_speed == 2.0,
		"Hold default"
	)
	speed.tick(p, {"grip_click": 1}, 20)
	check(
		p.playback_speed == 1.25 and not speed.active(), "Modifier release restores previous speed"
	)
	speed.begin(p, HAND, keys, 3.0, 10)
	speed.tick(p, {"grip_click": 1, "trigger_click": 2}, 150)
	check(not speed.active() and p.playback_speed == 1.25, "Lost stick input restores speed")
	speed.begin(p, HAND, ["ax_button"], 1.5, 200)
	p.set_playback_speed(1.0)
	speed.finish(p)
	check(p.playback_speed == 1.0, "Respect a new speed selection")
	var step := Step.new(p)
	check(not step.step(1), "No frame seek while playing")
	p.requested_play = false
	check(step.step(-1) and p.seeks.back() == [1960, "exact"], "Back by one source frame")
	check(step.step(-1) and p.control.target_ms == 1920, "Repeated steps accumulate")
	p.land(1920)
	check(step.step(1) and p.control.target_ms == 2040, "Forward from verified displayed PTS")
	p.land(2040)
	p.media.last_pair.source_pts_verified = false
	check(not step.step(-1), "Ignore synthetic frame timestamps")
	var bar := Toolbar.new()
	bar.restore(["mute", "mute", "unknown", "back"])
	check(
		bar.include_button("frame_forward", true) and bar.move("frame_forward", 0),
		"Reorder optional actions"
	)
	var config := ConfigFile.new()
	bar.save(config)
	bar = Toolbar.new()
	bar.load_settings(config)
	check(
		bar.buttons == ["frame_forward", "mute", "back"] and bar.rows()[0].value,
		"Toolbar round trip"
	)


func loops(p: Player) -> void:
	var store := p.bookmark_store
	var id := store.resolve(URI)
	var a := store.add(URI, "", -1, 2000)
	var b := store.add(URI, "", -1, 5000)
	var scope := p.bookmark_scope()
	var loop := Loop.new(p)
	check(not a.is_empty() and not b.is_empty(), "Saved loop endpoints")
	check(store.save_loop(id, b.id, a.id).is_empty(), "Reject reversed endpoints")
	var rows := Bookmarks.loop_rows(
		{"bookmarks": store.list_markers(id), "bookmark_scope": scope}, a.id
	)
	check(rows.size() == 1 and rows[0].payload.b == b.id, "Only eligible B endpoints")
	check(
		loop.action("save", rows[0].payload, "stale") == "" and store.list_loops(id).is_empty(),
		"Reject stale commands"
	)
	check(loop.action("save", rows[0].payload, scope) == "Loop saved", "Persist loop")
	var saved := Store.new().list_loops(id)
	check(saved.size() == 1 and saved[0].a_ms == 2000, "Reload exact bounds")
	var segment: Dictionary = saved[0]
	var other := store.add(URI, "", -1, 8000)
	check(
		store.save_loop(id, a.id, other.id).is_empty() and store.list_loops(id).size() == 1,
		"Reject conflicting A without changing existing loop"
	)
	check(
		loop.action("start", segment, scope) == "Loop enabled" and p.control.target_ms == 2000,
		"Jump to A"
	)
	p.land(2000)
	loop.tick()
	p.control.observe(5000, 600000)
	loop.tick()
	check(p.control.pending and p.control.target_ms == 2000, "Loop at B")
	p.land(5500)
	loop.tick()
	check(not loop.active and not p.control.pending, "Failed landing cannot cause seek storm")
	loop.start(segment.id)
	loop.manual_seek(5500)
	check(not loop.active, "Manual seek escapes loop")
	check(
		(
			store.remove(id, b.id)
			and store.list_loops(id).is_empty()
			and store.restore()
			and store.list_loops(id).size() == 1
		),
		"Endpoint deletion and undo"
	)
	check(
		(
			loop.action("delete", segment, scope) == "Loop deleted"
			and loop.snapshot().bookmark_loops.is_empty()
		),
		"Clear saved loop"
	)


func inputs() -> void:
	var page := Controls.new()
	var b := page.bindings
	var ctx := "video_flat"
	check(
		(
			b.resolve(HAND, "ax_button", ctx) == "library_video"
			and b.resolve("left_hand", "ax_button", ctx) == "library_video"
		),
		"Immivio A/X library"
	)
	check(
		(
			b.resolve(HAND, "primary_click", ctx) == "reset_video"
			and b.resolve("left_hand", "primary_click", ctx) == "projection_video"
		),
		"Default stick presses"
	)
	check(
		(
			b.resolve(HAND, "stick_up", ctx) == ""
			and b.resolve(HAND, "stick_up", "video_immersive") == "zoom_in"
		),
		"Zoom only in immersive mode"
	)
	check(
		(
			not b.assign("play", Bindings.bind(HAND, "trigger_click")).ok
			and not b.assign("play", Bindings.bind(HAND, "by_button")).ok
		),
		"Select and Back reserved"
	)
	check(
		not b.assign("mute", Bindings.bind(HAND, "ax_button")).ok,
		"Conflict requires explicit replacement"
	)
	var chord := Bindings.bind(HAND, "ax_button", Bindings.MODIFIERS)
	check(
		page.choose(ctx, chord, "mute").ok and not page.rows(ctx, HAND, true).is_empty(),
		"Bind a chord"
	)
	for key in Bindings.MODIFIERS:
		b.press(HAND, key)
	check(
		(
			b.resolve(HAND, "ax_button", ctx) == "mute"
			and b.resolve(HAND, "stick_up", ctx) == "speed_hold"
		),
		"Most specific combination wins"
	)
	var config := ConfigFile.new()
	page.save(config)
	page.reset()
	page.load_settings(config)
	check(chord in b.bindings("mute") and b.pinch_hand == HAND, "Settings round trip")
	b.restore(
		{"version": 1, "bindings": {"drag_video": [], "play": [Bindings.bind(HAND, "ax_button")]}}
	)
	check(
		(
			b.resolve(HAND, "ax_button", ctx) == "play"
			and b.resolve("left_hand", "ax_button", ctx) == "library_video"
		),
		"Legacy override only displaces the conflicting default"
	)
	var ext := External.new()
	check(
		(
			not ext.assign("right_hand/stick", "stick:bad")
			and not ext.assign("left_hand/ax_button", "key:%d" % KEY_VOLUMEUP)
		),
		"Malformed and system sources stay unbound"
	)
	ext.restore({"left_hand/menu_button": ["mouse:2"]})
	check(
		(
			ext.slot_for("mouse:2") == "left_hand/menu_button"
			and "mouse:2" not in ext.sources("right_hand/grip_click")
		),
		"Restored right-click mapping beats new default"
	)
	ext.restore_all()
	var keyboard := InputEventKey.new()
	keyboard.keycode = KEY_ENTER
	keyboard.pressed = true
	check(
		ext.feed(keyboard) == [{"slot": "right_hand/trigger_click", "pressed": true}],
		"Enter selects"
	)
	check(ext.feed_android(1001, true).is_empty(), "Two sources press one slot")
	keyboard.pressed = false
	check(
		ext.feed(keyboard).is_empty() and ext.feed_android(1001, false).size() == 1,
		"Last release wins"
	)
	var joy := InputEventJoypadMotion.new()
	joy.axis = JOY_AXIS_LEFT_Y
	joy.axis_value = -1
	ext.feed(joy)
	check(ext.stick("left_hand") == Vector2(0, 1), "Gamepad axis orientation")
	check(
		(
			ext.feed_android(85, true)[0].slot == "right_hand/ax_button"
			and ext.media_action("android:85") == "play"
		),
		"Media play/pause"
	)
	var trigger := InputEventJoypadMotion.new()
	trigger.axis = JOY_AXIS_TRIGGER_RIGHT
	trigger.axis_value = 0.8
	check(ext.feed(trigger).size() == 1, "Analog trigger press")
	trigger.axis_value = 0.5
	check(ext.feed(trigger).is_empty(), "Trigger hysteresis ignores noise")
	trigger.axis_value = 0.3
	check(ext.feed(trigger).size() == 1, "Analog trigger release")
	var pointer := Mouse.new()
	var head := Transform3D(Basis.IDENTITY, Vector3(1, 2, 3))
	check(pointer.aim_ray(head, false) == [head.origin, Vector3.FORWARD], "Automatic head ray")
	ext.probe({"kind": "mouse_motion", "dx": 5000, "dy": 80}, pointer, head, 0)
	check(
		(
			pointer.ray(head)[0] == head.origin
			and is_equal_approx(pointer.direction().angle_to(Vector3.FORWARD), deg_to_rad(48))
		),
		"Clamp mouse to view"
	)
	check(
		(
			ext.feed_mouse(4, 3).map(func(event): return event.slot)
			== ["right_hand/trigger_click", "right_hand/grip_click"]
		),
		"Android button mask"
	)
	ext.feed_mouse(4, 0)
	var depths := []
	var wheel := {"kind": "mouse_scroll", "vertical": 2}
	ext.probe(
		wheel,
		pointer,
		head,
		20,
		func(value):
			depths.append(value)
			return true
	)
	check(depths == [0.2] and ext.stick(HAND) == Vector2.ZERO, "Wheel drag consumes depth")
	ext.probe(wheel, pointer, head, 40)
	check(
		(
			ext.stick(HAND).y == 1
			and ext.expire_wheels(300).size() == 1
			and ext.stick(HAND) == Vector2.ZERO
		),
		"Wheel stick expires"
	)
	check(pointer.aim_ray(head, true) == null and not pointer.owning, "Right controller takes over")
	var xr := Tracker.new()
	var tracker := XRControllerTracker.new()
	tracker.set_tracker_profile(Tracker.PROFILE)
	tracker.set_pose(
		"mouse_ray",
		Transform3D.IDENTITY,
		Vector3.ZERO,
		Vector3.ZERO,
		XRPose.XR_TRACKING_CONFIDENCE_HIGH
	)
	var sent := []
	xr.poll(tracker, Basis.IDENTITY, head, pointer, sent.append)
	tracker.set_input("mouse_left", true)
	xr.poll(tracker, Basis.IDENTITY, head, pointer, sent.append)
	check(
		sent.size() == 1 and sent[0].buttons == 1 and not xr.accepts("mouse", false),
		"OpenXR mouse and duplicate suppression"
	)
	xr.poll(null, Basis.IDENTITY, head, pointer, sent.append)
	check(sent.back().buttons == 0 and not pointer.owning, "XR disconnect releases pointer")
	var dot := MeshInstance3D.new()
	dot.mesh = QuadMesh.new()
	var rim := Dot.add_rim(dot)
	check(
		Dot.color().a < 1 and Dot.rim_color().r == 0 and rim.scale.x > 1,
		"Translucent dot and dark rim"
	)
	dot.free()


func sound_and_text(p: Player) -> void:
	var mix := Whisper.new()
	check(
		mix.store_mix(URI, true, 100) and not mix.store_mix(URI, true, 101),
		"Persist valid audio settings only"
	)
	mix = Whisper.new()
	mix.load_saved()
	check(
		(
			mix.mix(URI, 130) == {"gain": 5.0, "drc": true, "volume_percent": 130.0}
			and is_equal_approx(Whisper.multiplier(-100), 0.2)
		),
		"Separate video gain and global volume"
	)
	check(mix.mix(URI + "x", 0).gain == 1.0 and not mix.mix(URI + "x", 0).drc, "No gain leak")
	var track1 := {"id": 1, "language": "zh-Hans"}
	var track2 := {"id": 2, "language": "zho", "title": "繁體中文"}
	var tracks := [track1, track2, {"id": 3, "language": "deu", "original": true}]
	var order := Language.resolve(
		{Language.AUDIO: Language.SYSTEM, Language.AUDIO_SECOND: "de"}, "zh_Hant", "fr_CA"
	)
	check(
		Language.LANGUAGES.size() == 27 and Preference.startup("audio", tracks, order) == 3,
		"Audio language fallback"
	)
	check(Preference.startup("subtitle", tracks, order) == 2, "Auto subtitle follows UI script")
	check(
		(
			Preference.startup("subtitle", tracks, order, {"id": 0}) == 0
			and Preference.startup("subtitle", tracks, order, {}, track1) == 1
		),
		"Explicit off and remembered tracks win"
	)
	check(
		(
			Preference.startup(
				"audio",
				[{"id": 4, "commentary": true, "original": true}] + tracks,
				{"audio": ["original"]}
			)
			== 3
		),
		"Original excludes commentary"
	)
	var config := ConfigFile.new()
	config.set_value("video", "track_language", "ko")
	Language.store(config, Language.SUBTITLE, "es")
	check(
		(
			Language.preferences(config).audio_language == "ko"
			and Language.preferences(config).subtitle_language == "es"
		),
		"Independent language migration"
	)
	var sub := Timing.new()
	var audio := Audio.new()
	for script in [Timing, Audio]:
		check(
			is_equal_approx(script.slider_value(0.75), 5.0) and script.slider_fraction(-5) == 0.25,
			"Fine center"
		)
		for value in [-script.MAX_DELAY, -3.4, 0.0, 5.1, script.MAX_DELAY]:
			check(
				is_equal_approx(script.slider_value(script.slider_fraction(value)), value),
				"Timing round trip " + str(value)
			)
	check(
		(
			Timing.track_key({"external": true, "source_uri": "content://a", "id": 2})
			== Timing.track_key({"external": true, "source_uri": "content://a", "id": 3})
		),
		"Reopened sidecar keeps delay across track renumbering"
	)
	var first := Timing.track_key(track1)
	var second := Timing.track_key(track2)
	check(
		(
			sub.remember_track(URI, first, 60.5)
			and sub.remember_track(URI, second, -2.26)
			and sub.save()
		),
		"Independent subtitle tracks"
	)
	check(
		(
			audio.remember_track(URI, first, -11)
			and audio.remember_track(URI, second, 0.14)
			and audio.save()
		),
		"Independent audio tracks"
	)
	sub = Timing.new()
	audio = Audio.new()
	sub.load_saved()
	audio.load_saved()
	check(
		audio.for_track(URI, first) == -10 and is_equal_approx(audio.for_track(URI, second), 0.1),
		"Audio delay bounds and precision"
	)
	var dual := Dual.new(p)
	var delays := dual.track_delays(sub, URI, track1, track2)
	dual.apply_delays(delays.primary, delays.secondary)
	check(
		p.subtitles.requested_delay == 60 and is_equal_approx(dual.state.requested_delay, -2.3),
		"Separate channel delays"
	)
	p.subtitles.select(1)
	p.subtitles.text = "first\nsecond"
	dual.enabled = true
	dual.state.select(2)
	dual.state.text = "uno\ndos"
	check(
		dual.compose(2) == "second\ndos" and Style.display_text("single", 2) == "single",
		"Bilingual filter per channel"
	)
	var preview := Style.preview("hello", "black_lemon_bold", true)
	check(
		(
			preview.outline_color == Color.YELLOW
			and preview.backdrop.a > 0
			and preview.backdrop.a < 1
			and Palette.style_id(1) == "yellow_black"
		),
		"Contrast and backdrop"
	)
	var bitmap := Image.create(2, 2, false, Image.FORMAT_RGBA8)
	bitmap.fill(Color.WHITE)
	check(
		(
			Style.tint_bitmap(bitmap, "yellow").get_pixel(0, 0).b < 0.5
			and bitmap.get_pixel(0, 0) == Color.WHITE
		),
		"PGS tint keeps original"
	)
	check(
		(
			Depth.visible_in_eye(0, true)
			and Depth.visible_in_eye(1, false)
			and not Depth.visible_in_eye(2, false)
		),
		"Eye masks"
	)
	var plane := Depth.flat_plane(
		Transform3D(Basis.IDENTITY, Vector3(0, 0, -5)), Vector3.ZERO, Depth.pop_out(null)
	)
	check(is_equal_approx(plane.origin.z, -3.5) and Depth.pop_out(80) == 60, "Stereo pop-out")
	Depth.save_centers(config, Vector2(-80, 15), Vector2.ZERO)
	check(Depth.restore_center(config, false) == Vector2(-60, 15), "Two-axis VR offset")


func servers() -> void:
	var bridge := preload("res://tests/test_media_servers.gd").Platform.new()
	var source := Source.new()
	source.platform = bridge
	var uri := "medialib://server/scene/abc?source=version%201"
	var markers := [
		{"position_ms": 5000, "title": "Scene", "image": {"id": "abc", "image_index": 1}},
		{"position_ms": 0},
		{"position_ms": -10}
	]
	var received := []
	source.loaded.connect(func(current, items): received.append([current, items]))
	source.start("medialib://server/scene/old", {})
	source.start(uri, {})
	bridge.answer(2, {"generation": -1, "detail": {"uri": uri, "markers": []}})
	check(received.is_empty(), "Wrong generation cannot consume the pending detail")
	bridge.answer(1, {"detail": {"id": "old", "markers": markers}})
	check(received.is_empty() and bridge.cancelled == [1], "Late chapter reply ignored")
	bridge.answer(2, {"detail": {"versions": [{"uri": uri, "markers": markers}]}})
	check(received.size() == 1 and received[0][0] == uri, "Playback version matched")
	var points := Points.from_metadata({"markers": received[0][1]})
	check(
		(
			points.size() == 2
			and Points.chapter_rows(points, 5200)[1].active
			and Points.label(points, 0) == "Chapter 1"
		),
		"Chapter ordering and label"
	)
	check(Timeline.chapter_ticks(points, 10000, 1, -0.1)[0].x == -0.1, "Tick position with offset")
	var pics := Pictures.new()
	pics.platform = bridge
	var img := Image.create(32, 16, false, Image.FORMAT_RGB8)
	img.fill(Color.RED)
	check(
		(
			pics.preview(uri, 5500) == null
			and bridge.requests[3].source_id == "version 1"
			and bridge.requests[3].action == "preview"
		),
		"Request version-specific seek still"
	)
	bridge.answer(
		3,
		{
			"available": true,
			"start_ms": 5000,
			"end_ms": 6000,
			"image": Marshalls.raw_to_base64(img.save_jpg_to_buffer())
		}
	)
	await pics.arrived
	var texture := pics.at(uri, 5700, points)
	check(
		texture != null and bridge.next == 3 and texture.get_width() == 32,
		"BIF/Trickplay JPEG interval reused"
	)
	var menu := preload("res://scripts/player_menu.gd").new()
	root.add_child(menu)
	var card := Card.new()
	card.show(menu, texture, 5700, 10000)
	check(card.shown(), "Hover card shows a real texture")
	card.show(menu, null, 5700, 10000)
	check(not card.shown(), "Hide missing preview")
	menu.free()
	var other := "medialib://server/scene/abc"
	pics.at(other, 5500, points)
	bridge.answer(4, {"available": false})
	await pics.arrived
	check(
		(
			pics.at(other, 5500, points) == null
			and bridge.requests[5].action == "cover"
			and bridge.requests[5].image_index == 1
		),
		"Chapter image fallback"
	)
	var path := OS.get_user_data_dir().path_join("chapter.jpg")
	check(img.save_jpg(path) == OK, "Chapter picture fixture")
	bridge.answer(5, {"path": path})
	await pics.arrived
	check(pics.at(other, 5500, points) != null and bridge.next == 5, "Chapter texture cached")
	check(
		Pictures.crop(img, Pictures.eye({"stereo": true})).get_size() == Vector2i(16, 16),
		"Stereo still cropped to one eye"
	)
	bridge.free()
	var home := Home.new()
	var film := {
		"id": "1",
		"title": "Film",
		"image_variants": {"Backdrop": {"id": "1"}, "Primary": {"id": "2"}},
		"library_id": "a"
	}
	var second := film.merged({"id": "2"}, true)
	var libraries := [{"id": "a", "title": "Films"}, {"id": "b", "title": "TV"}]
	home.update(
		{
			"libraries": libraries,
			"latest":
			[
				{"library": libraries[0], "items": [film, film]},
				{"library": libraries[1], "items": [second]}
			]
		}
	)
	check(home.rows().size() == 3 and home.rows()[2].label == "Latest · TV", "Latest per library")
	check(
		(
			home.featured(0).item.id == "1"
			and home.featured(8000).item.id == "2"
			and Home.backdrop(film, ["Backdrop"]).cover_image.id == "2"
		),
		"Banner rotation and fallback"
	)
	var query := Gallery.search_query("  film  ")
	var page := Gallery.search_page(query, {"entries": [film, film, second]}, libraries)
	check(
		(
			query.all_libraries
			and query.q == "film"
			and page.cards.size() == 2
			and page.cards[0].library == "Films"
		),
		"Cross-library search cards"
	)
	check(
		(
			Naming.from_name("scene_FS3D_RL.mp4").swap
			and Naming.vr_series_hint("abvr-123@5K.mp4", 5760, 2880)
			and not Naming.vr_series_hint("abvr-123@5K.mp4", 1920, 1080)
		),
		"VR filename hints require decoded shape"
	)
	check(
		(
			Naming.from_metadata("film.mkv", {"video_3d_format": "HalfTopAndBottom"}).top_bottom
			and not Naming.complete({}, 4000, 1000, {}, "", false).stereo
		),
		"Metadata and disabled inference"
	)


func locales() -> void:
	var pattern := RegEx.create_from_string("%[-+0-9.]*[sdif%]")
	var expected: Dictionary = I18n.translations.zh
	for code in ["de", "ko", "es"]:
		I18n.use(code)
		check(
			I18n.resolve_locale(code + "-XX") == code and I18n.t("Settings") != "Settings",
			"Language " + code
		)
		var catalog: Dictionary = I18n.translations[code]
		check(catalog.size() == expected.size(), "Exact catalog size")
		for key: String in expected:
			var value := I18n.t(key)
			check(
				(
					catalog.has(key)
					and not value.is_empty()
					and not value.to_lower().contains("thru3d")
					and (
						pattern.search_all(key).map(func(m): return m.get_string())
						== pattern.search_all(value).map(func(m): return m.get_string())
					)
				),
				code + " " + key
			)
	I18n.use("en")
