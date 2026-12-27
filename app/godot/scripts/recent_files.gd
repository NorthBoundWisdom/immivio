extends "res://scripts/file_mode_memory.gd"

# Private recent-file catalog. Unlike per-file mode keys, reopening requires
# retaining the original URI. Permissions are checked again before each open.
const RECENT_LIMIT := 256
const RECENT_VERSION := 3
const MediaFiles := preload("res://scripts/media_files.gd")

const HISTORY_BYTES := 8 * 1024 * 1024
var suppressed := {}
var undo := {}
var _checkpoint_key := ""


func _paged() -> bool:
	return false


func _max_bytes() -> int:
	return HISTORY_BYTES


func load_saved() -> void:
	super()
	_checkpoint_key = ""
	_load_checkpoint()


func _bank_path(bank: int) -> String:
	return directory.path_join("recent_files_%d.json" % bank)


func _schema_version() -> int:
	return RECENT_VERSION


static func valid_entry(entry: Variant, serial: int) -> bool:
	if not entry is Dictionary or not entry.get("uri") is String or key_for(entry.uri).is_empty():
		return false
	if (
		not entry.get("title") is String
		or entry.title.length() > 256
		or not entry.get("persisted") is bool
	):
		return false
	if not MediaFiles.is_video(
		str(entry.uri), str(entry.get("title", "")), str(entry.get("kind", "video"))
	):
		return false
	if entry.has("cover") and not valid_cover(entry.cover):
		return false
	for name in ["position_ms", "duration_ms", "opened"]:
		var number: Variant = entry.get(name)
		if (
			not (number is int or number is float)
			or not is_finite(float(number))
			or floorf(float(number)) != float(number)
		):
			return false
	return (
		int(entry.position_ms) >= 0
		and int(entry.position_ms) <= 2147483647
		and int(entry.duration_ms) >= -1
		and int(entry.duration_ms) <= 2147483647
		and int(entry.opened) >= 1
		and int(entry.opened) <= serial
	)


func _read_bank(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if not file or file.get_length() > HISTORY_BYTES:
		return {}
	var envelope: Variant = _decode(file.get_as_text())
	if not envelope is Dictionary:
		return {}
	var version: Variant = envelope.get("schema_version")
	if (
		(version is int or version is float)
		and is_finite(float(version))
		and float(version) > RECENT_VERSION
	):
		return {"unsupported_schema": true}
	# The catalog payload stayed compatible when the inherited version changed.
	if version != 1 and version != 2 and version != RECENT_VERSION:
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
		or payload.entries.size() > RECENT_LIMIT
	):
		return {}
	var result: Dictionary = {}
	for key in payload.entries:
		var entry: Variant = payload.entries[key]
		if not valid_entry(entry, int(serial)) or key != key_for(str(entry.uri)):
			continue
		var value: Dictionary = entry.duplicate(true)
		if (
			value.has("movie_uri")
			and (
				not value.movie_uri is String
				or not valid_movie_reference(value.uri, value.movie_uri)
			)
		):
			value.erase("movie_uri")
		for name in ["position_ms", "duration_ms", "opened"]:
			value[name] = int(value[name])
		result[key] = value
	return {"sequence": int(serial), "entries": result, "migrated": version != RECENT_VERSION}


func lookup(uri: String) -> Dictionary:
	return entries.get(key_for(uri), {}).duplicate(true)


func list_recent() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	for value in entries.values():
		if MediaFiles.is_video(
			str(value.uri), str(value.get("title", "")), str(value.get("kind", "video"))
		):
			result.append(value.duplicate(true))
	result.sort_custom(
		func(a: Dictionary, b: Dictionary) -> bool:
			return (
				int(a.opened) > int(b.opened) if a.opened != b.opened else str(a.uri) < str(b.uri)
			)
	)
	return result


static func valid_movie_reference(uri: String, reference: String) -> bool:
	var identity := RegEx.create_from_string(
		"^medialib://([A-Za-z0-9-]{1,64})/scene/[A-Za-z0-9-]{1,64}$"
	)
	var movie := identity.search(reference)
	return movie != null and uri.begins_with("medialib://" + movie.get_string(1) + "/scene/")


func opened(uri: String, title: String, persisted: bool, movie_uri: String = "") -> bool:
	var key := key_for(uri)
	if key.is_empty() or not MediaFiles.is_video(uri, title):
		return false
	suppressed.erase(key)
	var old := lookup(uri)
	entries[key] = {
		"uri": uri,
		"title": title.replace("\n", " ").replace("\r", " ").replace("\t", " ").left(256),
		"kind": "video",
		"persisted": persisted,
		"position_ms": int(old.get("position_ms", 0)),
		"duration_ms": int(old.get("duration_ms", -1)),
		"opened": sequence + 1
	}
	if valid_movie_reference(uri, movie_uri):
		entries[key]["movie_uri"] = movie_uri
	if valid_cover(old.get("cover", "")):
		entries[key]["cover"] = old.cover
	# Reserve room for the checksummed JSON envelope and its escaped payload.
	while (
		entries.size() > RECENT_LIMIT
		or JSON.stringify(entries).to_utf8_buffer().size() > HISTORY_BYTES / 3
	):
		var candidates := list_recent()
		var last := candidates.back() as Dictionary
		if last.uri == uri:
			last = candidates[-2]
		entries.erase(key_for(last.uri))
	dirty = true
	return true


static func valid_cover(value: Variant) -> bool:
	return (
		value is String
		and value.length() <= 2048
		and (value.begins_with("http://") or value.begins_with("https://"))
	)


func set_cover(uri: String, cover: String) -> bool:
	var key := key_for(uri)
	if not entries.has(key) or not valid_cover(cover) or entries[key].get("cover", "") == cover:
		return false
	var old: Dictionary = entries[key]
	var updated := old.duplicate(true)
	updated["cover"] = cover
	entries[key] = updated
	if JSON.stringify(entries).to_utf8_buffer().size() > HISTORY_BYTES / 3:
		entries[key] = old
		return false
	dirty = true
	return true


func progress(uri: String, position_ms: int, duration_ms: int, ended: bool = false) -> bool:
	var key := key_for(uri)
	if suppressed.has(key) or not entries.has(key) or position_ms < 0 or duration_ms < -1:
		return false
	var position := mini(position_ms, 2147483647)
	var duration := mini(duration_ms, 2147483647)
	if ended or (duration >= 0 and position >= maxi(0, duration - 2000)):
		position = 0
	var value: Dictionary = entries[key]
	if value.position_ms == position and value.duration_ms == duration:
		return true
	value.position_ms = position
	value.duration_ms = duration
	dirty = true
	return true


## Every entry, and with them the resume positions.
func clear_all() -> bool:
	if entries.is_empty():
		return false
	undo.clear()
	for key in entries:
		suppressed[key] = true
	entries.clear()
	dirty = true
	return true


func forget(uri: String) -> bool:
	var key := key_for(uri)
	if not entries.has(key):
		return false
	undo = {"records": {key: entries[key]}, "until": Time.get_ticks_msec() + 8000}
	suppressed[key] = true
	entries.erase(key)
	dirty = true
	return true


func forget_selected(uris: Array[String]) -> bool:
	var previous := entries.duplicate()
	var previous_suppressed := suppressed.duplicate()
	var previous_undo := undo
	var was_dirty := dirty
	var removed := {}
	for uri in uris:
		if forget(uri):
			removed.merge(undo.records)
	if removed.is_empty():
		return true
	if save():
		undo = {"records": removed, "until": Time.get_ticks_msec() + 8000}
		return true
	entries = previous
	suppressed = previous_suppressed
	undo = previous_undo
	dirty = was_dirty
	return false


func can_undo() -> bool:
	return not undo.is_empty() and Time.get_ticks_msec() < undo.until


func restore() -> bool:
	if not can_undo():
		return false
	var previous := entries.duplicate()
	var was_dirty := dirty
	entries.merge(undo.records)
	while entries.size() > RECENT_LIMIT:
		entries.erase(key_for(list_recent().back().uri))
	dirty = true
	if not save():
		entries = previous
		dirty = was_dirty
		return false
	for key in undo.records:
		suppressed.erase(key)
	undo.clear()
	return true


func save_progress(uri: String, position: int, duration: int, ended: bool, force: bool) -> bool:
	var key := key_for(uri)
	var incremental := (
		not force
		and not dirty
		and not read_only
		and sequence > 0
		and (_checkpoint_key.is_empty() or key == _checkpoint_key)
	)
	if not progress(uri, position, duration, ended):
		return save()
	if incremental and dirty and _write_checkpoint(key):
		_checkpoint_key = key
		dirty = false
		last_error = OK
		return true
	if force and not _checkpoint_key.is_empty():
		dirty = true
	return save()


func _checkpoint_path() -> String:
	return directory.path_join("recent_progress.json")


func _write_checkpoint(key: String) -> bool:
	var entry: Dictionary = entries[key]
	var fields := [sequence, key, entry.position_ms, entry.duration_ms]

	var payload := JSON.stringify(fields)
	var path := _checkpoint_path()
	var file := FileAccess.open(path + ".tmp", FileAccess.WRITE)
	if not file:
		return false
	file.store_string(JSON.stringify({"payload": payload, "sha256": payload.sha256_text()}))
	file.flush()
	var ok := file.get_error() == OK
	file.close()
	return ok and _commit(path + ".tmp", path) == OK


func _load_checkpoint() -> void:
	if sequence == 0 or read_only:
		return
	var file := FileAccess.open(_checkpoint_path(), FileAccess.READ)
	if not file or file.get_length() > 1024:
		return
	var data: Variant = _decode(file.get_as_text())
	if (
		not data is Dictionary
		or not data.get("payload") is String
		or data.payload.sha256_text() != data.get("sha256")
	):
		return
	var fields: Variant = _decode(data.payload)
	if (
		not fields is Array
		or fields.size() != 4
		or fields[0] != sequence
		or not entries.has(fields[1])
	):
		return
	var updated: Dictionary = entries[fields[1]].duplicate()
	updated.position_ms = fields[2]
	updated.duration_ms = fields[3]
	if not valid_entry(updated, sequence):
		return
	_checkpoint_key = fields[1]
	entries[_checkpoint_key].position_ms = int(fields[2])
	entries[_checkpoint_key].duration_ms = int(fields[3])


func _save_bank() -> bool:
	if not dirty:
		return true
	if not super():
		return false
	_checkpoint_key = ""
	for path in [_checkpoint_path(), _checkpoint_path() + ".tmp"]:
		if FileAccess.file_exists(path):
			last_error = DirAccess.remove_absolute(path)
			if last_error != OK:
				dirty = true
				return false
	return true


func resume_position(uri: String) -> int:
	var value := lookup(uri)
	if value.is_empty():
		return 0
	var position := int(value.position_ms)
	var duration := int(value.duration_ms)
	return position if duration < 0 or position < maxi(0, duration - 2000) else 0
