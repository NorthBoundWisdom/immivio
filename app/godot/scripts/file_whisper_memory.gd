extends SettingsBank
## Audio enhancement belongs to the original video identity, never global volume.


func _bank_path(bank: int) -> String:
	return directory.path_join("file_whisper_%d.json" % bank)


func _value_field() -> String:
	return "whisper"


# The slider has 100 equal dB intervals on either side of unity.
const LIMIT_STEP := 100
const LEGACY_STEP := -100
const WARNING_STEP := 44  # 5^(44/100) > 2


static func multiplier(step: int) -> float:
	return pow(5.0, float(clampi(step, -LIMIT_STEP, LIMIT_STEP)) / LIMIT_STEP)


func _valid_value(value: Variant) -> bool:
	if not value is Dictionary:
		return false
	if value.size() == 1 and value.has("level"):
		return valid_number(value.level, 2)
	if value.size() != 2 or not value.get("enabled") is bool:
		return false
	if value.has("boost"):
		return valid_number(value.boost, 50)
	return valid_number(value.get("step"), LIMIT_STEP, -LIMIT_STEP)


static func valid_number(value: Variant, maximum: int, minimum: int = 0) -> bool:
	return (
		(value is int or value is float)
		and is_finite(float(value))
		and float(value) == floorf(float(value))
		and value >= minimum
		and value <= maximum
	)


func _normalize_value(value: Dictionary) -> Dictionary:
	# Old boost was only a bookmark. The old compressor could attenuate by > 20 dB.
	var enabled := int(value.level) > 0 if value.has("level") else bool(value.enabled)
	return {"enabled": enabled, "step": int(value.get("step", LEGACY_STEP if enabled else 0))}


func store_mix(uri: String, enabled: bool, step: int) -> bool:
	return remember(uri, {"enabled": enabled, "step": step}) and save()


## The platform gets a separate post-volume gain and compressor switch.
func mix(uri: String, volume_percent: float) -> Dictionary:
	var saved := lookup(uri)
	return {
		"volume_percent": clampf(volume_percent, 0, 130) if is_finite(volume_percent) else 100.0,
		"gain": multiplier(int(saved.get("step", 0))),
		"drc": bool(saved.get("enabled", false))
	}


## Small typed settings share Immivio's paged checksummed writer, identity and relocation.
## They have their own banks and payload validators, independent of video geometry.
class SettingsBank:
	extends "res://scripts/file_mode_memory.gd"

	func _schema_version() -> int:
		return 1

	func _max_bytes() -> int:
		return 1048576

	func _value_field() -> String:
		return "setting"

	func _valid_value(_value: Variant) -> bool:
		return false

	func _normalize_value(value: Dictionary) -> Dictionary:
		return value.duplicate(true)

	func remember(uri: String, value: Dictionary) -> bool:
		var key := entry_key(uri)
		if key.is_empty() or read_only or not _valid_value(value):
			return false
		var normalized := _normalize_value(value)
		if lookup(uri) == normalized:
			return true
		var page := _page_for(key, true)
		if page.read_only:
			return false
		page._put_entry(key, {_value_field(): normalized})
		return true

	func lookup(uri: String) -> Dictionary:
		var key := entry_key(uri)
		var page := _page_for(key)
		var result: Dictionary = page.entries.get(key, {}).get(_value_field(), {}).duplicate(true)
		_trim_pages()
		return result

	func _read_bank(path: String) -> Dictionary:
		var file := FileAccess.open(path, FileAccess.READ)
		if not file or file.get_length() > _max_bytes():
			return {}
		var envelope: Variant = _decode(file.get_as_text())
		if not envelope is Dictionary:
			return {}
		var version: Variant = envelope.get("schema_version")
		if not (version is int or version is float):
			return {}
		if version > _schema_version():
			return {"unsupported_schema": true}
		var encoded: Variant = envelope.get("payload_json")
		if (
			version != _schema_version()
			or not encoded is String
			or encoded.sha256_text() != envelope.get("payload_sha256")
		):
			return {}
		var data: Variant = _decode(encoded)
		if (
			not data is Dictionary
			or not data.get("entries") is Dictionary
			or data.entries.size() > LIMIT
		):
			return {}
		var serial: Variant = data.get("sequence")
		if (
			not (serial is float or serial is int)
			or serial != envelope.get("sequence")
			or serial < 1
			or serial > 9007199254740990
			or serial != floorf(serial)
		):
			return {}
		for key in data.entries:
			var entry: Variant = data.entries[key]
			if (
				not key is String
				or key.length() != 64
				or not key.is_valid_hex_number(false)
				or not entry is Dictionary
				or not _valid_value(entry.get(_value_field()))
			):
				return {}
			entry[_value_field()] = _normalize_value(entry[_value_field()])
		return {"sequence": int(serial), "entries": data.entries, "bytes": file.get_length()}


func rows(uri: String) -> Array:
	var saved := lookup(uri)
	return [
		{
			"key": "file_volume",
			"value": int(saved.get("step", 0)),
			"label": "Video volume",
			"slider": true,
			"span": Vector3(-LIMIT_STEP, LIMIT_STEP, 1),
			"reset_value": 0
		},
		{
			"key": "drc",
			"value": bool(saved.get("enabled", false)),
			"switch": true,
			"label": "Boost quiet sounds"
		}
	]
