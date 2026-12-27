extends RefCounted
## Two text channels share the existing playback clock and caption renderer.
const Timing := preload("res://scripts/file_subtitle_timing.gd")
const Style := preload("res://scripts/subtitle_style.gd")
const State := preload("res://scripts/mpv_subtitle_state.gd")
const Methods := preload("res://scripts/platform_methods.gd")
var video: Node
var state := State.new()
var enabled := false


func _init(owner: Node) -> void:
	video = owner


func supported() -> bool:
	return Methods.supports(video.platform, "set_mpv_secondary_subtitle")


func primary_id() -> int:
	if video.subtitles.requested_track >= 0:
		return video.subtitles.requested_track
	return int(
		video.subtitles.cue.get(
			"track_id",
			video.media.playback.get("details", {}).get("subtitle", {}).get("track_id", 0)
		)
	)


func primary_is_bitmap() -> bool:
	if not video.subtitles.bitmap.is_empty():
		return true
	var id := primary_id()
	for track in video.media.playback.get("details", {}).get("subtitle_tracks", []):
		if int(track.get("id", 0)) == id:
			return track.get("codec") == "hdmv_pgs_subtitle"
	return false


func reset() -> void:
	enabled = false
	state.select(0)
	state.clear(true)


func select(id: int, remember: bool = true) -> bool:
	if id < 0 or not supported() or not video.media.accepts(video.media.session_id):
		return false
	if (
		id > 0
		and (
			id == primary_id()
			or not video.subtitle_tracks(true).any(func(track): return int(track.id) == id)
		)
	):
		return false
	if not video.platform.set_mpv_secondary_subtitle(video.media.session_id, id):
		return false
	state.select(id)
	if video.has_method("refresh_track_timing"):
		video.refresh_track_timing(id > 0)
	if id > 0:
		enabled = true
	if remember:
		video._remember_track("secondary_subtitle", id)
	video._subtitle_poll_ms = 0
	video.changed.emit()
	return true


func set_enabled(value: bool) -> bool:
	if not supported() or not video.media.accepts(video.media.session_id):
		return false
	if not value and not select(0):
		return false
	enabled = value
	state.clear()
	video.changed.emit()
	return true


func primary_changed() -> void:
	if primary_id() > 0 and primary_id() == state.requested_track:
		# Primary selection owns a collision. Keep both UI and saved secondary off.
		select(0)
	if primary_id() == 0:
		state.clear()


func observe(snapshot: Dictionary) -> void:
	if not enabled or int(snapshot.get("session_id", -1)) != video.media.session_id:
		state.clear()
		return
	var secondary: Variant = snapshot.get("secondary", {})
	if not secondary is Dictionary or secondary.is_empty():
		state.clear()
		return
	var cue: Dictionary = secondary.duplicate(true)
	for key in [
		"session_id",
		"source_epoch",
		"generation",
		"mpv_source_handle",
		"age_ms",
		"timeline_valid",
		"position_seconds"
	]:
		cue[key] = snapshot.get(key, -1)
	cue.required_command_id = snapshot.get("required_secondary_command_id", 0)
	state.observe(cue, video.media.session_id, video.presentation_context())


## Apply only after the bridge accepts the delay. Each channel validates incoming
## cue timestamps against its own requested delay until the next selection.
func apply_delays(primary: float, secondary: float) -> void:
	video.subtitles.set_delay(Timing.delay(primary))
	state.set_delay(Timing.delay(secondary))


func track_delays(
	memory: Timing, uri: String, primary: Dictionary, secondary: Dictionary
) -> Dictionary:
	var first := Timing.track_key(primary)
	var second := Timing.track_key(secondary)
	return {
		"primary": memory.for_track(uri, first, true) if not first.is_empty() else 0.0,
		"secondary": memory.for_track(uri, second) if not second.is_empty() else 0.0
	}


func compose(line := 0) -> String:
	if video.subtitles.requested_track == 0:
		return ""
	var primary := Style.display_text(video.subtitles.text, line)
	if (
		not enabled
		or state.requested_track == primary_id()
		or state.text.is_empty()
		or primary_is_bitmap()
	):
		return primary
	var second := Style.display_text(state.text, line)
	return second if primary.is_empty() else primary + "\n" + second
