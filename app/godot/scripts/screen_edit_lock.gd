extends RefCounted
## Gate user edits only. Loading or restoring a screen never goes through this guard.
signal blocked_edit(key: String, hand: String)
const KEYS := [
	"screen_distance",
	"screen_scale",
	"screen_rotation",
	"screen_curve",
	"screen_preset",
	"screen_eye_level",
	"screen_save_default",
	"screen_fixed",
	"video_aspect_preset",
	"video_aspect_factor",
	"video_trim",
	"screen_move",
	"screen_resize"
]
var settings: ConfigFile
var reveal_until := 0


func _init(config: ConfigFile = null) -> void:
	settings = config if config else ConfigFile.new()


func locked(geometry := 0) -> bool:
	return geometry == 0 and bool(settings.get_value("screen", "edit_locked", false))


func set_locked(value: bool, path := "") -> bool:
	var old := locked()
	settings.set_value("screen", "edit_locked", value)
	if not path.is_empty() and settings.save(path) != OK:
		settings.set_value("screen", "edit_locked", old)
		return false
	return true


func guard(key: String, hand := "", geometry := 0) -> bool:
	if key not in KEYS or not locked(geometry):
		return false
	reveal_until = Time.get_ticks_msec() + 3000
	blocked_edit.emit(key, hand)
	return true
