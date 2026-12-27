extends TrackTiming
## Independent per-video timing; never stored in the global subtitle appearance.
const MAX_DELAY := 60.0


func limit_seconds() -> float:
	return MAX_DELAY


static func delay(value: float) -> float:
	return quantize(value, MAX_DELAY)


static func slider_fraction(value: float) -> float:
	return fraction(value, MAX_DELAY)


static func slider_value(f: float) -> float:
	return seconds(f, MAX_DELAY)


static func slider_row(value: float, source_uri: String, subtitle_key: String = "") -> Dictionary:
	return {
		"key": "subtitle_delay",
		"value": delay(value),
		"slider": true,
		"span": Vector3(-MAX_DELAY, MAX_DELAY, STEP),
		"fine_center": 5.0,
		"unit": " s",
		"signed": true,
		"reset_value": 0.0,
		"reset_when_changed": true,
		"source_uri": source_uri,
		"subtitle_key": subtitle_key,
		"nudge_step": STEP
	}


func _bank_path(bank: int) -> String:
	return directory.path_join("file_subtitle_timing_%d.json" % bank)


class TrackTiming:
	extends "res://scripts/file_whisper_memory.gd".SettingsBank

	const STEP := 0.1
	const FINE_CENTER := 5.0

	func limit_seconds() -> float:
		return 60.0

	static func quantize(value: float, limit: float) -> float:
		return snappedf(clampf(value, -limit, limit), STEP) if is_finite(value) else 0.0

	## The middle half of the rail covers -5s .. +5s.
	static func fraction(value: float, limit: float) -> float:
		var magnitude := absf(quantize(value, limit))
		var distance := (
			magnitude / FINE_CENTER
			if magnitude <= FINE_CENTER
			else 1.0 + inverse_lerp(FINE_CENTER, limit, magnitude)
		)
		return 0.5 + signf(value) * distance * 0.25 if is_finite(value) else 0.5

	static func seconds(f: float, limit: float) -> float:
		var d := absf(clampf(f, 0, 1) - 0.5) * 4.0
		var magnitude := d * FINE_CENTER if d <= 1.0 else lerpf(FINE_CENTER, limit, d - 1.0)
		return quantize(signf(f - 0.5) * magnitude, limit) if is_finite(f) else 0.0

	static func track_key(track: Dictionary) -> String:
		if track.is_empty():
			return ""
		if bool(track.get("external", false)) and not str(track.get("source_uri", "")).is_empty():
			return ("source:" + str(track.source_uri)).sha256_text()
		var filename := str(track.get("source_file", ""))
		if bool(track.get("external", false)) and not filename.is_empty():
			return ("file:" + filename).sha256_text()
		# Embedded tracks have no sibling file; retain their identity within this video.
		return (
			JSON
			. stringify(
				[
					track.get("id", 0),
					track.get("title", ""),
					track.get("language", ""),
					track.get("codec", ""),
					track.get("external", false)
				]
			)
			. sha256_text()
		)

	func for_track(uri: String, key: String, inherit_legacy: bool = false) -> float:
		var saved := lookup(uri)
		if key.is_empty():
			return float(saved.get("delay_seconds", 0.0))
		if saved.get("tracks", {}).has(key):
			return float(saved.tracks[key])
		return (
			float(saved.get("delay_seconds", 0.0))
			if inherit_legacy and not saved.has("tracks")
			else 0.0
		)

	func remember_track(uri: String, key: String, seconds: float) -> bool:
		var saved := lookup(uri)
		if not is_finite(seconds):
			return false
		if key.is_empty() or not saved.has("delay_seconds"):
			saved.delay_seconds = quantize(seconds, limit_seconds())
		if not key.is_empty():
			if key.length() != 64 or not key.is_valid_hex_number(false):
				return false
			var tracks: Dictionary = saved.get("tracks", {})
			tracks.erase(key)
			tracks[key] = quantize(seconds, limit_seconds())
			while tracks.size() > 32:
				tracks.erase(tracks.keys()[0])
			saved.tracks = tracks
		return remember(uri, saved)

	func _value_field() -> String:
		return "timing"

	func _valid_value(value: Variant) -> bool:
		if not value is Dictionary or value.size() < 1 or value.size() > 2:
			return false
		var seconds: Variant = value.get("delay_seconds")
		if not valid_seconds(seconds):
			return false
		if value.size() == 1:
			return true
		if not value.get("tracks") is Dictionary or value.tracks.size() > 32:
			return false
		for key in value.tracks:
			if (
				not key is String
				or key.length() != 64
				or not key.is_valid_hex_number(false)
				or not valid_seconds(value.tracks[key])
			):
				return false
		return true

	func valid_seconds(value: Variant) -> bool:
		return (
			(value is float or value is int)
			and is_finite(float(value))
			and absf(float(value)) <= limit_seconds()
		)

	func _normalize_value(value: Dictionary) -> Dictionary:
		var result := {"delay_seconds": quantize(float(value.delay_seconds), limit_seconds())}
		if value.has("tracks"):
			result.tracks = {}
			for key in value.tracks:
				result.tracks[key] = quantize(float(value.tracks[key]), limit_seconds())
		return result
