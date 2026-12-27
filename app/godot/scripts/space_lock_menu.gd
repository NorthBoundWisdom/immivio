extends RefCounted
## Menu policy shared by the slider, reset, step and grip-stick handlers.
signal blocked_edit(key: String, hand: String)
const Lock := preload("res://scripts/space_lock.gd")
const KEYS := [
	"view_horizontal",
	"view_vertical",
	"view_zoom",
	"stereo_focus",
	"stereo_focus_mode",
	"stereo_size"
]
const DISTANCE := Vector3(Lock.MIN_RADIUS, Lock.MAX_RADIUS, 0.05)
var flash_until := 0


static func active(state: Dictionary) -> bool:
	return state.get("space_lock", false) and int(state.get("geometry", 0)) != 0


func blocked(state: Dictionary, key: String, hand := "") -> bool:
	if not active(state) or key not in KEYS:
		return false
	flash_until = Time.get_ticks_msec() + 1500
	blocked_edit.emit(key, hand)
	return true
