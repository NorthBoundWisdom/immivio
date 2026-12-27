extends "res://scripts/file_mode_memory.gd"
## Per-file ChromaKey passthrough preference.
## Independent checksummed banks. Only enabled files have entries.

const PRESETS := ["green", "blue"]
const DEFAULT_PRESET := "green"
const SIMILARITY_LIMITS := Vector2(0.05, 0.90)
const DEFAULT_SIMILARITY := 0.55
const SMOOTHNESS_LIMITS := Vector2(0.01, 0.35)
const DEFAULT_SMOOTHNESS := 0.10
const DESPILL_LIMITS := Vector2(0.0, 1.0)
const DEFAULT_DESPILL := 0.55


static func defaults() -> Dictionary:
	return {
		"preset": DEFAULT_PRESET,
		"similarity": DEFAULT_SIMILARITY,
		"smoothness": DEFAULT_SMOOTHNESS,
		"despill": DEFAULT_DESPILL,
	}


func _bank_path(bank: int) -> String:
	return directory.path_join("file_chroma_key_%d.json" % bank)


static func _valid_value(value: Variant) -> bool:
	if not value is Dictionary or not value.get("preset") in PRESETS:
		return false
	for key in ["similarity", "smoothness", "despill"]:
		var v: Variant = value.get(key)
		if not (v is int or v is float) or not is_finite(float(v)):
			return false
	return true


static func _normalize_value(value: Dictionary) -> Dictionary:
	return {
		"preset":
		(
			str(value.get("preset", DEFAULT_PRESET))
			if value.get("preset") in PRESETS
			else DEFAULT_PRESET
		),
		"similarity":
		clampf(
			snappedf(float(value.get("similarity", DEFAULT_SIMILARITY)), 0.005),
			SIMILARITY_LIMITS.x,
			SIMILARITY_LIMITS.y
		),
		"smoothness":
		clampf(
			snappedf(float(value.get("smoothness", DEFAULT_SMOOTHNESS)), 0.005),
			SMOOTHNESS_LIMITS.x,
			SMOOTHNESS_LIMITS.y
		),
		"despill":
		clampf(
			snappedf(float(value.get("despill", DEFAULT_DESPILL)), 0.005),
			DESPILL_LIMITS.x,
			DESPILL_LIMITS.y
		),
	}


static func clean(value: Variant) -> Dictionary:
	return _normalize_value(value) if _valid_value(value) else {}


func _read_bank(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if not file or file.get_length() > MAX_BYTES:
		return {}
	var envelope: Variant = _decode(file.get_as_text())
	if not envelope is Dictionary:
		return {}
	var version: Variant = envelope.get("schema_version")
	if (
		(version is int or version is float)
		and is_finite(float(version))
		and float(version) > VERSION
	):
		return {"unsupported_schema": true}
	if version != 1 and version != 2 and version != VERSION:
		return {}
	var serial: Variant = envelope.get("sequence")
	if (
		not (serial is int or serial is float)
		or not is_finite(float(serial))
		or floorf(float(serial)) != float(serial)
		or float(serial) < 1
		or float(serial) > 9007199254740990.0
	):
		return {}
	var encoded: Variant = envelope.get("payload_json")
	if not encoded is String or encoded.sha256_text() != envelope.get("payload_sha256"):
		return {}
	var payload: Variant = _decode(encoded)
	if (
		not payload is Dictionary
		or payload.get("sequence") != serial
		or not payload.get("entries") is Dictionary
		or payload.entries.size() > LIMIT
	):
		return {}
	var result: Dictionary = {}
	for key in payload.entries:
		var entry: Variant = payload.entries[key]
		if (
			not key is String
			or key.length() != 64
			or not key.is_valid_hex_number(false)
			or not entry is Dictionary
		):
			continue
		var value := clean(entry.get("mode"))
		if not value.is_empty():
			result[key] = {"mode": value, "updated": int(serial)}
	return {"sequence": int(serial), "entries": result, "bytes": file.get_length()}


func remember(uri: String, mode: Dictionary) -> bool:
	var key := entry_key(uri)
	var value := clean(mode)
	if key.is_empty() or value.is_empty() or read_only:
		return false
	if lookup(uri) == value:
		return true
	var page := _page_for(key, true)
	if page.read_only:
		return false
	page._put_entry(key, {"mode": value, "updated": page.sequence + 1})
	return true


func forget(uri: String) -> bool:
	var key := entry_key(uri)
	var page := _page_for(key)
	if key.is_empty() or read_only or page.read_only:
		return false
	if page.entries.erase(key):
		page.dirty = true
	return true
