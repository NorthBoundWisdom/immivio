extends SceneTree

const Result := preload("res://tests/support/test_result.gd")
const Keyboard := preload("res://scripts/system_keyboard_draft.gd")


class Platform:
	extends RefCounted
	var active := 0
	var next := 0
	var value := ""
	var state := "opening"

	func system_keyboard_open(text: String, _limit: int, _url: bool) -> int:
		next += 1
		active = next
		value = text
		return active

	func system_keyboard_read(id: int) -> String:
		return JSON.stringify({"state": state, "text": value}) if id == active else "{}"

	func system_keyboard_close(id: int) -> void:
		if id == active:
			active = 0


func _initialize() -> void:
	if not Result.prepare(self):
		return
	var keyboard := Keyboard.new()
	var platform := Platform.new()
	assert(keyboard.open(platform, "rename", "ABC001_LR_180", 160))
	assert(keyboard.take("rename") == null and platform.active > 0)
	platform.state = "ready"
	platform.value = "ABC001_TB_360"
	assert(keyboard.take("server") == null)
	assert(keyboard.take("rename") == "ABC001_TB_360")
	assert(platform.active == 0 and keyboard.request == 0)
	assert(keyboard.open(platform, "server", "http://nas/old/test", 2048, true))
	platform.value = "http://nas/new/test"
	assert(keyboard.take("server") == "http://nas/new/test")
	assert(keyboard.open(platform, "rename", "original", 160))
	keyboard.close()
	assert(keyboard.take("rename") == null and platform.active == 0)
	Result.finish(self, 0)
