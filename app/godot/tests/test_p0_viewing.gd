extends SceneTree
const Result := preload("res://tests/support/test_result.gd")
const Align := preload("res://scripts/vr180_alignment.gd")
const Stereo := preload("res://scripts/stereo_view.gd")
const Focus := preload("res://scripts/stereo_focus.gd")
const Grips := preload("res://scripts/immersive_adjustments.gd")
const Space := preload("res://scripts/space_lock.gd")
const SpaceMenu := preload("res://scripts/space_lock_menu.gd")
const Match := preload("res://scripts/video_layout_match.gd")
const Detection := preload("res://scripts/stereo_detection.gd")
const Keyer := preload("res://scripts/video_chroma_key.gd")
const Memory := preload("res://scripts/file_chroma_key_memory.gd")
const Box := preload("res://scripts/passthrough_window.gd")
const Globe := preload("res://scripts/vr_passthrough_view.gd")
const ExitMenu := preload("res://scripts/vr_passthrough_menu.gd")
const Bars := preload("res://scripts/video_black_bars.gd")
const Aspect := preload("res://scripts/video_aspect.gd")
const Screen := preload("res://scripts/screen_layout.gd")
const Geometry := preload("res://scripts/video_geometry.gd")
const Guard := preload("res://scripts/screen_edit_lock.gd")
const Hands := preload("res://scripts/viewing_hand_lock.gd")
const Depth := preload("res://scripts/playback_menu_depth.gd")
const Grade := preload("res://scripts/color_grade.gd")
const Layout := preload("res://scripts/video_layer_layout.gd")
const Layers := preload("res://scripts/video_layers.gd")
const Fixtures := preload("res://tests/test_playback_performance.gd")
const R := Match.Result
const S := Match.Shape
var checks := 0
var completed := 0
var failures: Array[String] = []


func check(value: bool, why: String) -> void:
	checks += 1
	if not value:
		failures.append(why)


func _initialize() -> void:
	if Result.prepare(self):
		run.call_deferred()


func run() -> void:
	registration()
	stereo()
	space_lock()
	detection()
	chroma()
	windows()
	crop()
	controls()
	grading()
	check(completed == 9, "all nine test groups reached their final assertion")
	for failure in failures:
		push_error(failure)
	print("P0 viewing %d checks, %d failed" % [checks, failures.size()])
	Result.finish(self, 0 if failures.is_empty() else 1)


static func shifted_frame(dx: int, dy: int, tb := false, split := false) -> Image:
	var source := Image.create_empty(80, 80, false, Image.FORMAT_L8)
	var rng := RandomNumberGenerator.new()
	rng.seed = 415
	for y in 80:
		for x in 80:
			var n := rng.randf()
			source.set_pixel(x, y, Color(n, n, n))
	source.resize(160, 160, Image.INTERPOLATE_BILINEAR)
	var size := Align.size_for(tb)
	var image := Image.create_empty(size.x, size.y, false, Image.FORMAT_L8)
	var left := Vector2i(0, 20) if tb else Vector2i(20, 0)
	var right := Vector2i(0, 820) if tb else Vector2i(820, 0)
	image.blit_rect(source, Rect2i(0, 0, 160, 160), left)
	for y in 160:
		for x in 160:
			var offset := -dy if split and x >= 80 else dy
			var shade := source.get_pixel(posmod(x - dx, 160), posmod(y - offset, 160))
			image.set_pixelv(right + Vector2i(x, y), shade)
	return image


static func frame(kind: int) -> Image:
	var data := PackedByteArray()
	for y in Match.SIZE.y:
		for x in Match.SIZE.x:
			var a := (x % 80 + (2 if x >= 80 else 0)) if kind == R.VR180_SBS else x
			var b := y % 48 if kind == R.VR360_TB else y
			var value := (
				125.0
				+ 48.0 * sin(a * 0.18 + b * 0.13)
				+ 44.0 * cos(b * 0.31 - a * 0.27)
				+ 27.0 * sin(a * 0.63 + b * 0.07)
			)
			if kind == R.VR180_MONO:
				value = 125.0 + (value - 125.0) * sin(y * PI / 95.0)
			if kind == R.UNKNOWN:
				value = 3.0
			data.append(int(value))
	return Image.create_from_data(160, 96, false, Image.FORMAT_L8, data)


static func panorama() -> Image:
	var image := Image.create(160, 96, false, Image.FORMAT_L8)
	for y in 96:
		for x in 160:
			var u := x * TAU / 160.0
			var detail := sin(u * 5 + y * 0.12) + sin(u * 11 - y * 0.31) + cos(u * 2 + y * 0.17)
			image.set_pixel(x, y, Color.from_hsv(0, 0, 0.5 + 0.16 * detail * sin(PI * y / 95.0)))
	return image


static func detail_frame(stereo: bool) -> Image:
	var rng := RandomNumberGenerator.new()
	rng.seed = 82317
	var pixels := PackedByteArray()
	pixels.resize(640 * 320)
	for y in 320:
		for x in 640:
			var offset := 48 if x < 480 else -36
			var index := 640 * y + x
			pixels[index] = (
				pixels[index - 320 + offset] if stereo and x >= 320 else rng.randi_range(20, 235)
			)
	var image := Image.create_from_data(640, 320, false, Image.FORMAT_L8, pixels)
	image.fill_rect(Rect2i(560, 8, 70, 28), Color.WHITE)
	return image


func registration() -> void:
	var align := Align.new()
	check(not align.ready(0, 0), "auto registration defaults off")
	for tb in [true, false]:
		var image := shifted_frame(-14, 4, tb)
		check(absf(Align.measure(image, tb) - 4.0) < 0.35, "vertical shift despite disparity")
	check(
		is_inf(Align.measure(shifted_frame(0, 4, false, true), false)),
		"local subject cannot shift entire frame"
	)
	check(
		Align.natural_dy(40, 30, -30) > 0.2 and absf(Align.natural_dy(40, 30, -80)) < 0.001,
		"epipolar correction"
	)
	var epoch := align.begin(true)
	for i in 4:
		check(align.ready(i * 1000000, i * 1000) and not align.done, "distinct samples required")
		align.observe(4.0, epoch)
		check(not align.ready(i * 1000000, i * 1000 + 950), "paused sample cannot vote twice")
	check(
		(
			align.done
			and is_equal_approx(align.offset(), 0.5)
			and is_equal_approx(align.offset(true), -0.5)
		),
		"four matching frames confirmed"
	)
	var mode := {"geometry": 1, "stereo_sbs": true, "swap_eyes": true}
	check(is_equal_approx(align.shown_vertical(mode), -0.5), "logical eye order")
	check(
		align.set_manual_vertical(mode, 1.02) and is_equal_approx(align.shown_vertical(mode), 1.0),
		"manual offset takes priority"
	)
	align.observe(4.0, epoch)
	check(not align.enabled and align.offset() == 0, "manual adjustment invalidates late replies")
	align.begin(true)
	for i in Align.MAX_READS:
		align.ready(i * 2000000, i * 2000)
		align.observe(INF)
	check(align.done and align.offset() == 0, "bounded black intro")
	completed += 1


func stereo() -> void:
	for size in [-50, 0, 50]:
		check(Stereo.valid({"stereo_size": size}), "integer stereo steps")
	for invalid in [-51, 50.5, 1.5, INF, "10"]:
		check(not Stereo.valid({"stereo_size": invalid}), "invalid stereo size")
	var mode := {"geometry": 1, "stereo_sbs": true, "stereo_size": 50, "swap_eyes": false}
	var memory := preload("res://scripts/file_mode_memory.gd").new("user://stereo")
	check(memory.remember("file:///a", mode) and memory.save(), "persist size")
	memory.load_saved()
	check(
		memory.lookup("file:///a").stereo_size == 50 and memory.lookup("file:///b").is_empty(),
		"size is per file"
	)
	for projection in [0, 1, 2, 3]:
		mode.geometry = projection
		check(
			Stereo.size_offset(mode, 2.0).is_equal_approx(
				Vector3.RIGHT * (0.1 if projection in [1, 2] else 0.0)
			),
			"size only for VR180/lenses"
		)
	mode.geometry = 2
	var picture := ShaderMaterial.new()
	picture.shader = preload("res://shaders/video_opaque_pair.gdshader")
	Stereo.apply_size(picture, mode, 50.0)
	check(
		picture.get_shader_parameter("stereo_size_offset").is_equal_approx(Vector3.RIGHT * 2.5),
		"stereo size reaches presentation shader"
	)
	mode.viewing_eye = 1
	check(Stereo.size_offset(mode, 2.0) == Vector3.ZERO, "no single-eye size shift")
	check(
		(
			Grips.valid({"view_zoom": 3.0})
			and not Grips.valid({"view_zoom": 3.1})
			and Grips.ZOOM_LIMITS.x == -0.5
		),
		"far zoom range"
	)
	check(
		Grips.viewer_seat({"view_zoom": 3.0}, 50) == Vector3(0, 0, 150), "viewer beyond near side"
	)
	var grips := Grips.new()
	grips.poll("right_hand", Vector2.ZERO, true)
	grips.alignment_hand = "left_hand"
	check(grips.poll("right_hand", Vector2.RIGHT, true).is_empty(), "swapping re-arms sticks")
	for hand in ["left_hand", "right_hand"]:
		grips.poll(hand, Vector2.ZERO, true)
		check(
			(
				grips.poll(hand, Vector2.RIGHT, true).key
				== ("stereo_horizontal" if hand == "left_hand" else "view_horizontal")
			),
			"alignment hand"
		)
	grips.stereo_axis = "stereo_size"
	grips.poll("left_hand", Vector2.ZERO, true)
	check(grips.poll("left_hand", Vector2.RIGHT, true).key == "stereo_size", "select size")
	check(
		(
			Focus.INTERVAL_MS == 200
			and Focus.measurable(Vector2.ZERO, 2, 180)
			and not Focus.measurable(Vector2(1.25, 0.7), 2, 180)
		),
		"lens probe coverage"
	)
	var focus := Focus.new()
	for angle in [2, 9, 3]:
		focus.observe(
			{"valid": true, "degrees": angle}, 0.064, Vector2.ZERO, false, 0.0, 200 * angle
		)
	check(is_equal_approx(focus.inverse, deg_to_rad(3) / 0.064), "median rejects a focus outlier")
	var params := Focus.Probe.probe_parameters(
		{"geometry": 2, "stereo_vertical": 1.5, "fisheye_fov": 200.0}
	)
	check(
		params.stereo_vertical == 1.5 and params.fisheye_fov == 200,
		"vertical alignment reaches lens probe"
	)
	completed += 1


func space_lock() -> void:
	var lock := Space.new()
	var pose := Transform3D(Basis(Vector3.UP, 0.5), Vector3(1, 1, 1))
	lock.lock(pose)
	var locked := lock.transform(Transform3D.IDENTITY)
	check(
		locked.origin == pose.origin and locked.basis.orthonormalized().is_equal_approx(pose.basis),
		"6DoF pose fixed"
	)
	check(lock.radius == 1 and is_equal_approx(locked.basis.x.length(), 0.02), "one metre sphere")
	lock.radius = 0.01
	check(is_equal_approx(lock.radius, 0.3), "minimum radius")
	lock.radius = 10
	check(
		lock.radius == 3 and lock.centre(Vector3(8, 1, 1)) == pose.origin,
		"walking beyond radius keeps anchor"
	)
	lock.release()
	check(lock.transform(pose) == pose, "unlocked")
	var menu := SpaceMenu.new()
	var state := {"space_lock": true, "geometry": 2}
	check(
		(
			menu.blocked(state, "view_zoom")
			and menu.blocked(state, "stereo_size")
			and not menu.blocked(state, "stereo_horizontal")
		),
		"lock gates suspended axes"
	)
	completed += 1


func detection() -> void:
	for pair in [
		[R.VR180_SBS, S.TWO],
		[R.VR180_MONO, S.SQUARE],
		[R.VR360_TB, S.SQUARE],
		[R.FLAT, S.TWO],
		[R.UNKNOWN, S.TWO]
	]:
		check(Match.classify(frame(pair[0]), pair[1]) == pair[0], "coarse %s" % R.keys()[pair[0]])
	check(Match.classify(frame(R.VR180_SBS), S.WIDE) == R.FLAT_SBS, "flat full SBS")
	check(Match.classify(panorama(), S.TWO) == R.VR360_MONO, "wrapped poles")
	var flat := frame(R.FLAT)
	flat.blit_rect(flat.duplicate(), Rect2i(18, 0, 31, 96), Vector2i(98, 0))
	check(Match.classify(flat, S.TWO) == R.FLAT, "continuous middle veto")
	flat.fill_rect(Rect2i(0, 0, 160, 9), Color.BLACK)
	flat.fill_rect(Rect2i(0, 87, 160, 9), Color.BLACK)
	check(Match.classify(flat, S.TWO) == R.FLAT, "letterbox veto")
	var detail := detail_frame(true)
	check(
		(
			Match.classify_detail(detail, true) == R.VR180_SBS
			and detail.get_size() == Match.DETAIL_SIZE
		),
		"large disparities and immutable input"
	)
	check(Match.classify_detail(detail_frame(false), true) == R.FLAT, "unmatched detail")
	var detection := Detection.new()
	var format := {"width": 7680, "height": 3840}
	var title := "ABVR-123_8K.mp4"
	check(
		(
			Detection.vr_series_hint(title, 7680, 3840)
			and not Detection.vr_series_hint(title, 1920, 960)
		),
		"VR series hint needs matching high resolution"
	)
	detection.match_ratio = true
	check(detection.begin_layout(title, format).geometry == 1, "provisional VR series")
	var request := detection.request_layout(0, false, 0)
	check(Detection.analyze_layout(request, frame(R.VR180_SBS)) == R.VR180_SBS, "worker request")
	detection.cancel()
	check(
		detection.accept_layout(request.token, R.VR180_SBS, false).is_empty(),
		"discard manual override race"
	)
	check(
		(
			(
				(
					detection
					. begin_layout("film_360_TB.mp4", format, {"geometry": 0, "stereo_sbs": false})
					. geometry
				)
				== 0
			)
			and not detection.probe
		),
		"manual choice wins"
	)
	detection.match_filename = false
	detection.match_ratio = false
	detection.match_frames = false
	check(
		detection.begin_layout("film_360_TB.mp4", format).geometry == 0 and not detection.probe,
		"all inference off"
	)
	format.video_3d_format = "HalfTopAndBottom"
	var server := detection.begin_layout("", format)
	check(
		server.stereo and server.stereo_half and server.top_bottom and server.geometry == 0,
		"server metadata"
	)
	detection.match_filename = true
	check(
		not detection.begin_layout("film_2D.mp4", format).stereo, "explicit mono wins over server"
	)
	format.erase("video_3d_format")
	detection.match_frames = true
	detection.begin_layout("", format)
	for i in 2:
		request = detection.request_layout(i * 250000, false, i * 250)
		var choice := detection.accept_layout(request.token, R.VR180_SBS, false, i * 250)
		check(choice.is_empty() if i == 0 else choice.geometry == 1, "two votes")
	detection.begin_layout("", format)
	for i in Match.DELAYS.size():
		request = detection.request_layout(i * 1000000, false, i * 3000)
		detection.accept_layout(request.token, R.UNKNOWN, false, i * 3000)
	check(
		detection.request_layout(9000000, false, 20000).is_empty(),
		"black intro waits until 10 seconds"
	)
	request = detection.request_layout(10000000, false, 21000)
	check(request.reviewing and request.size == Match.DETAIL_SIZE, "fresh detail read after intro")
	detection.cancel()
	var probe := Match.new()
	probe.shape = S.TWO
	probe.ready(0, false)
	for i in 5:
		probe.vote(R.UNKNOWN, false)
	for t in Match.REVIEWS_US:
		check(
			(
				probe.defer_result(R.UNKNOWN, false)
				and not probe.ready(t - 1, false)
				and not probe.ready(t, true)
			),
			"wait for playback"
		)
		check(probe.ready(t, false) and probe.wants_detail(), "review %s" % t)
		probe.last_pts = t
	check(not probe.defer_result(R.UNKNOWN, false), "bounded review after 60 s")
	completed += 1


func chroma() -> void:
	var key := Keyer.new()
	var memory := Memory.new("user://keys")
	var settings := ConfigFile.new()
	key.open_file(memory, "file:///a", 1, false)
	check(not key.wanted() and key.preset == "green", "default green key off")
	check(
		(
			not key.set_enabled(true, true)
			and not key.set_enabled(true)
			and key.set_enabled(true, false)
		),
		"packed exclusion"
	)
	check(key.set_preset("blue") and not key.set_preset("red"), "green or blue only")
	check(
		(
			key.set_parameter("similarity", 0.4)
			and key.set_parameter("smoothness", 0.2)
			and key.set_parameter("despill", 2.0)
		),
		"key controls"
	)
	check(
		not key.set_parameter("similarity", NAN) and key.despill == 1.0, "finite bounded controls"
	)
	check(key.commit(memory, settings), "save key")
	memory.load_saved()
	key.open_file(memory, "file:///b", 2, false, true, settings)
	check(
		not key.wanted() and key.preset == "blue" and is_equal_approx(key.similarity, 0.4),
		"reuse without enabling"
	)
	key.open_file(memory, "file:///b", 2, false, false, settings)
	check(key.preset == "green", "reuse disabled")
	key.open_file(memory, "file:///a", 3, false, false, settings)
	check(
		(
			key.accepts_frame("file:///a", 3)
			and not key.accepts_frame("file:///a", 1)
			and key.preset == "blue"
		),
		"stored per file and session"
	)
	var params := key.layer_params(
		true, 1, false, 190, Vector2(PI, PI), Vector2i(4096, 2048), Vector2.ONE
	)
	check(
		(
			params.size() == 14
			and params[10] == 1
			and is_equal_approx(params[11], 0.4)
			and params[13] == 1
		),
		"native parameters"
	)
	var material := key.create_standalone_material()
	check(
		(
			material.get_shader_parameter("chroma_preset") == 1
			and is_equal_approx(material.get_shader_parameter("chroma_smoothness"), 0.2)
		),
		"eye shader parameters"
	)
	var movie := Fixtures.Movie.new()
	root.add_child(movie)
	check(
		(
			key.sync_eye_buffer(movie.panel, movie.material, movie.borrowed_color(), false)
			and key.is_active()
		),
		"borrow RGBA frame"
	)
	check(
		(
			not key.sync_eye_buffer(movie.panel, movie.material, movie.borrowed_color(), true)
			and movie.panel.material_override == movie.material
		),
		"packed alpha restores original material"
	)
	movie.free()
	key.set_enabled(false)
	check(
		key.commit(memory) and memory.lookup("file:///a").is_empty(),
		"disable forgets persisted key"
	)
	completed += 1


class FlatView:
	extends Fixtures.Movie
	var local_uri := "file:///flat"

	func has_active_presentation() -> bool:
		return true


func windows() -> void:
	var world := Box.FreeView.new()
	root.add_child(world)
	world.place(Transform3D.IDENTITY)
	var box := Box.new()
	box.begin(world, false)
	check(
		box.drawing() and box.press("left_hand", Vector3.ZERO, Vector3(-0.3, -0.2, -1)),
		"library window"
	)
	box.drag(Vector3.ZERO, Vector3(0.3, 0.2, -1))
	check(
		not box.release("right_hand", null) and box.release("left_hand", null), "draw hand owns box"
	)
	var rect := box.rect
	var mask := box.mask()
	check(
		mask.image.get_pixel(512, 256).a == 0 and mask.image.get_pixel(0, 0).a == 1,
		"mask cuts only the selected area"
	)
	box.end()
	box.begin(world, false)
	check(box.shown() and box.rect == rect and box.valid_for(world), "restore free view")
	box.begin(world, true)
	check(box.cancel_draw() and box.rect == rect, "cancel restores previous window")
	check(
		Box.span(Vector2(3.1, 0), Vector2(-3.1, 1), "sphere").size.x < 0.1, "seam uses shorter arc"
	)
	box.end()
	var plane := FlatView.new()
	root.add_child(plane)
	box.begin(plane, false)
	check(
		box.drawing() and box.press("right_hand", Vector3.BACK, Vector3(-0.3, -0.2, -1)),
		"independent plane coordinates"
	)
	box.drag(Vector3.BACK, Vector3(0.3, 0.2, -1))
	box.release("right_hand", Transform3D.IDENTITY)
	var plane_rect := box.rect
	var settings := ConfigFile.new()
	box.save(settings)
	box.end()
	box = Box.new()
	box.restore(settings)
	box.begin(plane, false)
	check(box.shown() and box.rect == plane_rect, "video window survives reopen")
	box.begin(world, false)
	check(box.shown() and box.rect == rect, "library retains its own position")
	box.end()
	plane.free()
	check(
		Globe.view_basis(Transform3D.IDENTITY, Transform3D.IDENTITY, 50).is_equal_approx(
			Basis.IDENTITY
		),
		"forward globe orientation"
	)
	var globe := Globe.new()
	var texture := ImageTexture.create_from_image(frame(R.VR180_SBS))
	check(
		globe.begin(world, Transform3D.IDENTITY, texture, 1, true, {"geometry": 1}),
		"preview accepts immersive snapshot"
	)
	globe.animate(1)
	check(globe.held(), "globe held")
	globe.request_exit()
	check(globe.animate(1) and not globe.finish(2), "session change prevents resume")
	var menu := ExitMenu.new()
	root.add_child(menu)
	menu.follow_head(Transform3D.IDENTITY)
	check(
		menu.global_position == ExitMenu.OFFSET and menu.controls_snapshot().size() == 1,
		"reachable exit action"
	)
	menu.free()
	world.free()
	completed += 1


func crop() -> void:
	var cropper := Bars.new()
	cropper.automatic = true
	var eye := Image.create_empty(320, 180, false, Image.FORMAT_RGBA8)
	eye.fill_rect(Rect2i(0, 18, 320, 144), Color.WHITE)
	var sample := Bars.measure(eye)
	for i in 3:
		cropper.accept(sample, cropper.epoch, 0, Vector2i.ZERO)
	check(cropper.margins().is_equal_approx(Vector4(0, 0.1, 0, 0.1)), "three stable bar detections")
	cropper.due(1950, true, 1, false)
	var old := cropper.epoch
	cropper.seek()
	cropper.accept({}, old, 0, Vector2i.ZERO)
	check(
		cropper.margins().y > 0 and cropper.due(2000, false, 100, false),
		"retain crop through paused seek"
	)
	var sub := eye.duplicate() as Image
	sub.fill_rect(Rect2i(110, 173, 100, 3), Color.WHITE)
	for tb in [false, true]:
		var size := Bars.sample_size(true, tb)
		var pair := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBA8)
		pair.blit_rect(eye, Rect2i(Vector2i.ZERO, Bars.SAMPLE), Vector2i.ZERO)
		pair.blit_rect(sub, Rect2i(Vector2i.ZERO, Bars.SAMPLE), size - Bars.SAMPLE)
		var combined := Bars.measure_frame(pair, true, tb)
		check(
			combined.bars.w == 0.0 and combined.detail.w < 0.1,
			"subtitle in second eye limits common crop"
		)
		cropper.accept(combined, cropper.epoch, 0, Vector2i.ZERO)
	check(
		cropper.margins().w == 0 and cropper.margins().y > 0,
		"burned-in subtitle restores bottom only"
	)
	cropper.seek()
	for i in 4:
		cropper.accept(sample, cropper.epoch, 0, Vector2i.ZERO)
	check(cropper.margins().w == 0, "subtitle guard survives seek")
	cropper.begin_edit()
	check(
		(
			cropper.edit("x", Vector2(0.1, 0.8))
			and cropper.edit("y", Vector2(0.2, 0.7))
			and cropper.commit()
		),
		"manual four-edge crop"
	)
	var saved: Variant = cropper.snapshot()
	cropper.restore(saved)
	check(
		(
			cropper.margins().is_equal_approx(Vector4(0.1, 0.2, 0.2, 0.3))
			and not cropper.wants_sample()
		),
		"manual overrides auto"
	)
	cropper.restore([0, 0, 0, 0])
	check(cropper.manual and cropper.margins() == Vector4.ZERO, "explicit zero")
	check(not Bars.valid([0.6, 0, 0.4, 0]), "reject degenerate trim")
	completed += 1


func controls() -> void:
	check(
		(
			Geometry.effective_swap(false, 1, Vector2i.RIGHT)
			and not Geometry.effective_swap(true, 2, Vector2i.RIGHT)
		),
		"VR horizontal reverses disparity once"
	)
	check(
		(
			not Geometry.effective_swap(false, 3, Vector2i.DOWN)
			and not Geometry.effective_swap(false, 0, Vector2i.RIGHT)
		),
		"flat or vertical retains order"
	)
	var material := ShaderMaterial.new()
	material.shader = preload("res://shaders/video_pair.gdshader")
	Geometry.apply_view(material, Vector2i.ONE, Vector4(0.1, 0, 0, 0))
	check(material.get_shader_parameter("mirror_axes") == Vector2.ONE, "both reflection axes")
	for factor in [0.5, 1.0, 1.5, 2.0]:
		check(
			is_equal_approx(Aspect.slider_value(Aspect.slider_fraction(factor)), factor),
			"logarithmic fine adjustment"
		)
	check(
		(
			Aspect.display_ratio(1, "9:16", 1) == 9.0 / 16.0
			and Aspect.display_ratio(1, "21:9", 1) == 21.0 / 9.0
		),
		"portrait and widescreen"
	)
	var mode := {"stereo_sbs": true}
	var size := Screen.picture_size(Vector2(3840, 1080), mode)
	check(is_equal_approx(size.x / size.y, 16.0 / 9.0), "per-eye aspect")
	var half := Screen.picture_size(
		Vector2(1920, 1080), {"stereo_sbs": true, "stereo_half": true, "pixel_aspect": 2.0}
	)
	check(half.is_equal_approx(size), "half packing does not double container stretch")
	mode.video_aspect_preset = "4:3"
	mode.video_aspect_factor = 1.5
	size = Screen.picture_size(Vector2(3840, 1080), mode, "tv100")
	check(is_equal_approx(size.x / size.y, 2.0), "custom ratio fits preset")
	var config := ConfigFile.new()
	var guard := Guard.new(config)
	guard.set_locked(true)
	check(
		(
			Guard.new(config).guard("screen_scale")
			and not guard.guard("volume")
			and not guard.guard("screen_move", "", 1)
		),
		"flat edit lock"
	)
	var hand := Hands.new()
	hand.sync_context(1, true)
	hand.set_locked(true)
	check(
		(
			hand.consume("left_hand", Hands.Source.BARE, true)
			and not hand.blocked("right_hand", Hands.Source.CONTROLLER)
		),
		"lock bare hands only"
	)
	hand.set_locked(false)
	check(
		(
			hand.consume("left_hand", Hands.Source.BARE, true)
			and hand.consume("left_hand", Hands.Source.BARE, false)
			and not hand.consume("left_hand", Hands.Source.BARE, true)
		),
		"unlock requires pinch release"
	)
	hand.set_locked(true)
	hand.sync_context(2, true)
	check(not hand.locked, "lock expires on session change")
	var pose := Transform3D(Basis.IDENTITY, Vector3.FORWARD * 1.4)
	check(
		(
			Depth.place(pose, Transform3D.IDENTITY, Depth.DEFAULT) == pose
			and is_equal_approx(
				Depth.place(pose, Transform3D.IDENTITY, Depth.MEDIUM).origin.z, -3.0
			)
		),
		"control bar distances"
	)
	check(
		Depth.eye_pose(Transform3D.IDENTITY, pose, Depth.MONO) == Transform3D.IDENTITY,
		"zero parallax uses head centre"
	)
	completed += 1


class Bridge:
	extends Fixtures.Backend
	var keyed := false

	func video_layer_filters_supported() -> bool:
		return true

	func video_layer_color_scale_bias() -> bool:
		return true

	func video_layer_alpha_blend() -> bool:
		return true

	func set_mpv_chroma_key(
		on: bool, _preset: int, _similarity: float, _smoothness: float, _despill: float
	) -> bool:
		keyed = on
		return true


func grading() -> void:
	var grade := Grade.new()
	for key in Grade.INVERTED:
		check(
			(
				Grade.slider_value(key, 1) < 1
				and Grade.slider_value(key, 0) > 1
				and is_equal_approx(Grade.shown(key, 0.8), 1.25)
			),
			"brighter to right"
		)
		check(
			is_equal_approx(Grade.slider_value(key, Grade.slider_fraction(key, 1.2)), 1.2),
			"gamma round trip"
		)
	grade.restore({"preset": "Custom", "custom": {"gamma": 1.2}})
	check(
		grade.snapshot().custom.gamma == 1.2 and grade.layer_terms().is_empty(),
		"stored exponent preserved"
	)
	grade.adjust("gamma", 1.0)
	grade.adjust("contrast", 1.1)
	grade.adjust("red_offset", 0.04)
	var terms := grade.layer_terms()
	for anchor in [0.15, 0.6]:
		var linear := Color(anchor, anchor, anchor).srgb_to_linear()
		var expected := (
			Color(anchor * 1.1 - 0.01, anchor * 1.1 - 0.05, anchor * 1.1 - 0.05).srgb_to_linear()
		)
		check(
			absf(linear.r * terms.scale.x + terms.bias.x - expected.r) < 0.00001, "red anchor fit"
		)
		check(
			absf(linear.b * terms.scale.z + terms.bias.z - expected.b) < 0.00001, "blue anchor fit"
		)
	check(
		Layout.options(grade, 0, 1, {}).is_empty() and Layout.options(null, 0, 2, {}).filters == 0,
		"legacy provider gate"
	)
	check(Layout.options(null, 0, 0, {}, Layout.MASKED).is_empty(), "mask needs capability")
	var movie := Fixtures.Movie.new()
	root.add_child(movie)
	var bridge := Bridge.new()
	movie.platform = bridge
	movie.media.begin(11)
	movie.media.state = "playing"
	movie.media.last_pair = {
		"width": 64, "height": 32, "frame_id": 1, "source_epoch": 1, "slot_token": 1
	}
	movie.color_grade = grade
	movie.sharpness = 0.6
	var layers := Fixtures.TestLayers.new()
	layers.configure(false, movie, Fixtures.Display.new())
	layers.provider = Layers.Provider.new()
	layers.bound = true
	layers.picture_supported = true
	layers.capacity = 2
	layers.limit = Vector2i(4096, 4096)
	layers.types = {0: true, 1: true, 2: true}
	layers.update_capabilities(bridge)
	layers.chroma = Keyer.new()
	layers.chroma.set_enabled(true)
	layers.tick(movie)
	check(movie.layer_shown and bridge.sent.size() == 56 and bridge.keyed, "compositor key path")
	for i in [0, 28]:
		check(
			bridge.sent[i + 18] == 9 and bridge.sent[i + 27] == 1,
			"filter and premultiplied alpha flags"
		)
		for c in 3:
			check(
				(
					is_equal_approx(bridge.sent[i + 20 + c], terms.scale[c])
					and is_equal_approx(bridge.sent[i + 23 + c], terms.bias[c])
				),
				"per-eye color terms"
			)
	check(
		Layout.options(null, 0, 0, layers.capabilities(), Layout.MASKED).blend == 8,
		"mask blend bit"
	)
	layers.chroma.set_parameter("similarity", 0.3)
	layers.tick(movie)
	check(bridge.draws == 2, "paused key edit redraws")
	Geometry.apply_view(movie.material, Vector2i.RIGHT)
	layers.tick(movie)
	check(not movie.layer_shown and not bridge.keyed, "mirrored video cannot bypass the eye shader")
	Geometry.apply_view(movie.material, Vector2i.ZERO)
	layers.tick(movie)
	check(movie.layer_shown, "unmirrored video returns to the layer")
	grade.adjust("saturation", 0.5)
	layers.tick(movie)
	check(not movie.layer_shown and not bridge.keyed, "nonlinear grading returns to eye shader")
	layers.shutdown(movie)
	movie.free()
	completed += 1
