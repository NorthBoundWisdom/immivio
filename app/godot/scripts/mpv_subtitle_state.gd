extends RefCounted

var requested_track := 0
var requested_delay := 0.0
var sequence := 0
var text := ""
var cue: Dictionary = {}
var bitmap := {}


func clear(reset_sequence: bool = false) -> void:
	text = ""
	cue = {}
	bitmap = {}
	if reset_sequence:
		sequence = 0


func select(track: int) -> void:
	requested_track = track
	clear()


func set_delay(seconds: float) -> void:
	requested_delay = seconds
	clear()


func observe(snapshot: Dictionary, session_id: int, pair: Dictionary) -> bool:
	if (
		int(snapshot.get("session_id", -1)) != session_id
		or int(snapshot.get("sequence", 0)) <= sequence
	):
		return false
	sequence = int(snapshot.sequence)
	clear()
	if (
		requested_track == 0
		or not snapshot.get("timeline_valid", false)
		or pair.is_empty()
		or int(pair.get("session_id", -1)) != session_id
		or int(snapshot.get("age_ms", 1001)) > 1000
	):
		return true
	if (
		int(snapshot.get("mpv_source_handle", -1)) != int(pair.get("mpv_source_handle", 0))
		or int(snapshot.get("source_epoch", -1)) != int(pair.get("source_epoch", 0))
		or int(snapshot.get("generation", -1)) != int(pair.get("generation", 0))
	):
		return true
	if int(snapshot.get("command_id", -1)) < int(snapshot.get("required_command_id", 0)):
		return true
	var actual := int(snapshot.get("track_id", 0))
	if actual <= 0 or (requested_track > 0 and actual != requested_track):
		return true
	var delay := str(snapshot.get("delay_seconds", snapshot.get("subtitle_delay_seconds", "0")))
	if (
		not delay.is_valid_float()
		or not is_finite(float(delay))
		or not is_equal_approx(float(delay), requested_delay)
	):
		return true
	var pixels: Variant = snapshot.get("bitmap", {})
	if pixels is Dictionary and pixels.get("visible", false):
		for field in ["width", "height", "canvas_width", "canvas_height", "x", "y", "version"]:
			var value: Variant = pixels.get(field)
			if (
				not (value is int or value is float)
				or not is_finite(value)
				or float(value) != floorf(value)
				or value < 0
				or (field != "version" and value > 4096)
			):
				return true
		if (
			pixels.version <= 0
			or pixels.width <= 0
			or pixels.height <= 0
			or pixels.width * pixels.height * 4 > 16 * 1024 * 1024
			or pixels.x + pixels.width > pixels.canvas_width
			or pixels.y + pixels.height > pixels.canvas_height
		):
			return true
		bitmap = pixels.duplicate()
		for key in ["mpv_source_handle", "generation", "source_epoch"]:
			bitmap[key] = snapshot[key]
		return true
	var start := str(snapshot.get("start_seconds", ""))
	var end := str(snapshot.get("end_seconds", ""))
	var position := str(snapshot.get("position_seconds", ""))
	if position.is_valid_float():
		position = str(float(position) - float(delay))
	if not start.is_valid_float() or not end.is_valid_float() or not position.is_valid_float():
		return true
	if (
		not is_finite(float(start))
		or not is_finite(float(end))
		or not is_finite(float(position))
		or float(position) < float(start)
		or float(position) >= float(end)
	):
		return true
	# This follows MPV's playback clock. It is not a source-frame ticket.
	text = str(snapshot.get("text", "")).left(4096)
	cue = snapshot.duplicate(true)
	return true


static func text_codec(codec: String) -> bool:
	return (
		codec
		in [
			"subrip",
			"ass",
			"ssa",
			"webvtt",
			"mov_text",
			"text",
			"sami",
			"microdvd",
			"subviewer",
			"ttml"
		]
	)
