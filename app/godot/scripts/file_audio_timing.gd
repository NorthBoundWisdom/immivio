extends "res://scripts/file_subtitle_timing.gd".TrackTiming
## Independent per-video timing; never stored in the global audio appearance.
const MAX_DELAY := 10.0


func limit_seconds() -> float:
	return MAX_DELAY


static func delay(value: float) -> float:
	return quantize(value, MAX_DELAY)


static func slider_fraction(value: float) -> float:
	return fraction(value, MAX_DELAY)


static func slider_value(f: float) -> float:
	return seconds(f, MAX_DELAY)


static func slider_row(value: float, source_uri: String, audio_key: String = "") -> Dictionary:
	return {
		"key": "audio_delay",
		"value": delay(value),
		"slider": true,
		"span": Vector3(-MAX_DELAY, MAX_DELAY, STEP),
		"unit": " s",
		"signed": true,
		"reset_value": 0.0,
		"reset_when_changed": true,
		"source_uri": source_uri,
		"audio_key": audio_key,
		"nudge_step": STEP,
		"decimals": 1,
		"fine_center": FINE_CENTER
	}


func _bank_path(bank: int) -> String:
	return directory.path_join("file_audio_timing_%d.json" % bank)
