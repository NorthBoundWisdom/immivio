extends RefCounted
const Methods := preload("res://scripts/platform_methods.gd")
var request := 0
var field := ""
var _platform: Object


func available(platform: Object) -> bool:
	return Methods.supports(platform, "system_keyboard_open")


func open(platform: Object, key: String, value: String, limit: int, url: bool = false) -> bool:
	close()
	if not available(platform):
		return false
	_platform = platform
	request = int(platform.system_keyboard_open(value, limit, url))
	field = key if request > 0 else ""
	return request > 0


func take(key: String) -> Variant:
	if key != field or request <= 0 or not is_instance_valid(_platform):
		return null
	var result: Variant = JSON.parse_string(str(_platform.system_keyboard_read(request)))
	if result is Dictionary and result.get("state", "") == "opening":
		return null
	close()
	if not result is Dictionary or result.get("state", "") != "ready":
		return null
	return str(result.get("text", "")).replace("\r", "").replace("\n", "")


func close() -> void:
	if request > 0 and is_instance_valid(_platform):
		_platform.system_keyboard_close(request)
	request = 0
	field = ""
	_platform = null
