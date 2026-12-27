extends RefCounted
## Only optional actions are ordered here. The play button and seek bar stay available.
const I18n := preload("res://scripts/i18n.gd")
const BUTTONS := {
	"back": "Seek backward",
	"forward": "Seek forward",
	"previous_video": "Previous video",
	"next_video": "Next video",
	"frame_back": "Previous frame",
	"frame_forward": "Next frame",
	"mute": "Mute",
	"audio_next": "Next audio track",
	"subtitle_next": "Next subtitle track",
	"mirror_video": "Flip horizontally",
	"chroma": "Chroma key",
	"eyes": "Swap eyes",
	"speed": "Playback speed",
	"add_bookmark": "Add bookmark",
	"loop": "Repeat",
	"skip_intro": "Skip intro",
	"skip_outro": "Skip outro",
	"chapters": "Chapters"
}
const DEFAULT := ["back", "forward", "mute", "speed"]
var buttons: Array = DEFAULT.duplicate()


func restore(data: Variant) -> void:
	buttons = DEFAULT.duplicate()
	if not data is Array:
		return
	var clean := []
	for item in data:
		if item is String and BUTTONS.has(item) and item not in clean:
			clean.append(item)
	if data.is_empty() or not clean.is_empty():
		buttons = clean


func load_settings(settings: ConfigFile) -> void:
	restore(settings.get_value("controls", "toolbar", DEFAULT))


func save(settings: ConfigFile) -> void:
	settings.set_value("controls", "toolbar", buttons.duplicate())


func include_button(id: String, enabled: bool) -> bool:
	if not BUTTONS.has(id):
		return false
	if enabled and id not in buttons:
		buttons.append(id)
	if not enabled:
		buttons.erase(id)
	return true


func move(id: String, index: int) -> bool:
	if id not in buttons or index < 0 or index >= buttons.size():
		return false
	buttons.erase(id)
	buttons.insert(index, id)
	return true


func rows() -> Array:
	var result := []
	for id in buttons + BUTTONS.keys().filter(func(key): return key not in buttons):
		result.append(
			{"key": id, "label": I18n.t(BUTTONS[id]), "value": id in buttons, "switch": true}
		)
	return result


static func icon(id: String) -> String:
	return (
		{
			"audio_next": "audio",
			"subtitle_next": "subtitle",
			"mirror_video": "mirror",
			"speed": "time",
			"add_bookmark": "bookmark_add"
		}
		. get(id, id)
	)
