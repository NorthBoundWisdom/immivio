extends RefCounted
## Bounded, local image evidence for unmarked packed stereo. The legacy packing API never changes projection.
const Match := preload("res://scripts/video_layout_match.gd")
const Naming := preload("res://scripts/media_naming.gd")
var match_filename := true
var match_frames := true
var match_ratio := false
var probe: Match
const SIZE := Vector2i(48, 32)
const MAX_SAMPLES := 5
var token := 0
var pending := false
var samples := 0
var captures := 0
var last_frame := -1
var due_ms := 0
var _vote := ""
var _count := 0


func begin(enabled: bool) -> void:
	probe = null
	token += 1
	pending = enabled
	samples = 0
	captures = 0
	last_frame = -1
	due_ms = 0
	_vote = ""
	_count = 0


func cancel() -> void:
	probe = null
	token += 1
	pending = false
	_vote = ""
	_count = 0


func wants(frame: int, allow_still: bool = false) -> bool:
	return (
		pending
		and samples < MAX_SAMPLES
		and captures < 12
		and (allow_still or frame != last_frame)
		and Time.get_ticks_msec() >= due_ms
	)


func started(frame: int) -> int:
	last_frame = frame
	captures += 1
	due_ms = Time.get_ticks_msec() + 350
	return token


func accept(request: int, result: Dictionary) -> String:
	if request != token or not pending:
		return ""
	if not bool(result.get("usable", false)):
		due_ms = Time.get_ticks_msec() + 1500
		pending = captures < 12
		return ""
	samples += 1
	var layout := str(result.get("layout", ""))
	if layout in ["sbs", "tb"]:
		_count = _count + 1 if layout == _vote else 1
		_vote = layout
		if _count >= 2:
			pending = false
			return layout
	else:
		_vote = ""
		_count = 0
	if samples >= MAX_SAMPLES:
		pending = false
	return ""


static func _features(image: Image, rect: Rect2i) -> PackedFloat32Array:
	var eye := image.get_region(rect)
	eye.resize(SIZE.x, SIZE.y, Image.INTERPOLATE_BILINEAR)
	var luma := PackedFloat32Array()
	luma.resize(SIZE.x * SIZE.y)
	for y in SIZE.y:
		for x in SIZE.x:
			luma[y * SIZE.x + x] = eye.get_pixel(x, y).get_luminance()
	var details := PackedFloat32Array()
	details.resize(luma.size())
	for y in range(1, SIZE.y - 1):
		for x in range(1, SIZE.x - 1):
			var i := y * SIZE.x + x
			details[i] = (
				luma[i] - (luma[i - 1] + luma[i + 1] + luma[i - SIZE.x] + luma[i + SIZE.x]) * .25
			)
	return details


static func _tile(a: PackedFloat32Array, b: PackedFloat32Array, x: int, y: int) -> float:
	var best := -1.0
	for shift in range(-4, 5):
		var sa := 0.0
		var sb := 0.0
		var aa := 0.0
		var bb := 0.0
		var ab := 0.0
		for row in range(y, y + 10):
			for col in range(x, x + 10):
				var left := a[row * SIZE.x + col]
				var right := b[row * SIZE.x + col + shift]
				sa += left
				sb += right
				aa += left * left
				bb += right * right
				ab += left * right
		var va := aa - sa * sa / 100.0
		var vb := bb - sb * sb / 100.0
		# Smooth gradients, black bars and fades are not evidence of matching eye images.
		if minf(va, vb) < .002:
			continue
		best = maxf(best, (ab - sa * sb / 100.0) / sqrt(va * vb))
	return best


static func _score(image: Image, stacked: bool) -> Dictionary:
	var size := image.get_size()
	var half := Vector2i(size.x, size.y / 2) if stacked else Vector2i(size.x / 2, size.y)
	var a := _features(image, Rect2i(Vector2i.ZERO, half))
	var b := _features(image, Rect2i(Vector2i(0, half.y) if stacked else Vector2i(half.x, 0), half))
	var scores: Array[float] = []
	for y in [4, 17]:
		for x in [5, 18, 31]:
			var value := _tile(a, b, x, y)
			if value >= 0:
				scores.append(value)
	if scores.size() < 3:
		return {"score": 0.0, "textured": scores.size()}
	scores.sort()
	var top := scores.slice(scores.size() - 3)
	return {
		"score": (top[0] + top[1] + top[2]) / 3.0 if top[0] >= .65 else 0.0,
		"textured": scores.size()
	}


static func classify(image: Image) -> Dictionary:
	if not image or image.is_empty() or image.get_width() < 32 or image.get_height() < 32:
		return {}
	var side := _score(image, false)
	var stacked := _score(image, true)
	var sbs := float(side.score)
	var tb := float(stacked.score)
	var layout := ""
	if maxf(sbs, tb) >= .8 and absf(sbs - tb) >= .15:
		layout = "sbs" if sbs > tb else "tb"
	return {
		"layout": layout,
		"sbs": sbs,
		"tb": tb,
		"usable": maxi(int(side.textured), int(stacked.textured)) >= 3
	}


static func vr180_shape(width: int, height: int) -> bool:
	return height > 0 and width == 2 * height


static func vr_series_hint(file_name: String, width: int, height: int) -> bool:
	if width < 3840 or not vr180_shape(width, height):
		return false
	var title := file_name.get_file().to_lower().replace("@", "_")
	var series := RegEx.create_from_string(
		"(?:^|[^a-z0-9])(?:[a-z]{2,4}vr|vr[a-z]{2,4})[-_ ]?[0-9]{3,6}(?:$|[^a-z0-9])"
	)
	var resolution := RegEx.create_from_string("(?:^|[^a-z0-9])[4-8]k(?:$|[^a-z0-9])")
	return series.search(title) != null and resolution.search(title) != null


## Returns a Naming layout. Explicit user settings use the persisted Immivio field names.
## Call cancel() on any subsequent manual choice, including a repeated choice of 2D.
func begin_layout(file_name: String, format: Dictionary, saved: Dictionary = {}) -> Dictionary:
	cancel()
	if not saved.is_empty() and not saved.get("layout_auto", false):
		var manual := Match.layout(Match.Result.FLAT)
		manual.geometry = saved.get("geometry", 0)
		manual.stereo = saved.get("stereo_sbs", saved.get("stereo", false))
		manual.top_bottom = saved.get("top_bottom", false)
		manual.stereo_half = saved.get("stereo_half", false)
		manual.swap = saved.get("swap_eyes", saved.get("swap", false))
		return manual
	var width := int(format.get("width", 0))
	var height := int(format.get("height", 0))
	var title := file_name if match_filename else ""
	var stated := Naming.from_name(title)
	var server := str(format.get("video_3d_format", ""))
	if (
		server in ["HalfSideBySide", "FullSideBySide", "HalfTopAndBottom", "FullTopAndBottom"]
		and not Naming.has_layout_marker(title)
	):
		stated.stereo = true
		stated.top_bottom = server.ends_with("TopAndBottom")
		stated.stereo_half = server.begins_with("Half")
		if not stated.has("geometry"):
			stated.geometry = 0
	var shape := Match.candidate(stated, width, height, format)
	if shape == Match.Shape.OTHER:
		if stated.is_empty() and not Naming.has_stereo_metadata(format):
			return Match.layout(Match.Result.FLAT)
		var result := Naming.complete(stated, width, height, format, title)
		for key in ["packed", "alpha", "fisheye_fov"]:
			if stated.has(key):
				result[key] = stated[key]
		return result
	var fallback := Match.layout(Match.Result.FLAT)
	if match_ratio:
		fallback = (
			Match.layout(Match.Result.VR180_SBS)
			if vr180_shape(width, height)
			else Naming.complete({}, width, height)
		)
	if not match_frames:
		return fallback
	probe = Match.new()
	probe.shape = shape
	probe.fallback = fallback
	probe.series_hint = match_ratio and vr_series_hint(title, width, height)
	probe.extended_review = probe.series_hint
	return fallback if probe.series_hint else Match.layout(Match.Result.FLAT)


## pts_us follows the media clock, now_ms the monotonic clock. Only one read may be in flight.
func request_layout(pts_us: int, paused: bool, now_ms: int = Time.get_ticks_msec()) -> Dictionary:
	if (
		not probe
		or probe.busy
		or pts_us < 0
		or probe.last_pts == pts_us
		or now_ms < probe.next_ms
		or not probe.ready(pts_us, paused)
	):
		return {}
	probe.last_pts = pts_us
	probe.busy = true
	token += 1
	var detail := probe.wants_detail()
	if detail:
		probe.details += 1
	return {
		"token": token,
		"shape": probe.shape,
		"size": Match.DETAIL_SIZE if detail else Match.SIZE,
		"reviewing": probe.reviews > 0
	}


## Worker entry point. Read a fresh uncropped sample at the requested size.
static func analyze_layout(request: Dictionary, image: Image) -> int:
	if request.size == Match.DETAIL_SIZE:
		return Match.classify_detail(image, request.reviewing)
	return Match.classify(image, request.shape)


func accept_layout(
	request: int, evidence: int, paused: bool, now_ms: int = Time.get_ticks_msec()
) -> Dictionary:
	if not probe or request != token or not probe.busy:
		return {}
	probe.busy = false
	var result := probe.vote(evidence, paused, now_ms)
	# After the initial black samples, let playback advance to the scheduled reviews.
	var black_intro := probe.attempts >= Match.DELAYS.size() and probe.picture_attempts == 0
	if (
		result == Match.Result.UNKNOWN
		and not paused
		and not black_intro
		and not probe.expired(paused)
	):
		return {}
	if probe.defer_result(result, paused):
		return {} if probe.series_hint and not probe.saw_flat else Match.layout(Match.Result.FLAT)
	result = probe.confirmed(result)
	var chosen := (
		probe.unresolved_layout() if result == Match.Result.UNKNOWN else Match.layout(result)
	)
	probe = null
	return chosen
