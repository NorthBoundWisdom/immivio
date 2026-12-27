extends RefCounted

# Two checksummed generations keep the previous valid configuration available
# while the older bank is replaced. One writer, owned by the video controller.
const VERSION := 3
const RETIRED_FIELDS := [
	"alpha_requested", "depth_requested", "auto_depth", "depth_strength", "profile"
]
const LIMIT := 128
const MAX_BYTES := 262144
const StereoView := preload("res://scripts/stereo_view.gd")
var directory := "user://settings"
var entries: Dictionary = {}
const CLEAN_PAGES := 6
var _pages := {}
var _page_dirty := false
var _stored_bytes := 0
var identity_aliases := {}
var sequence := 0
var active_bank := -1
var dirty: bool:
	get:
		if _page_dirty:
			return true
		for page in _pages.values():
			if page._page_dirty:
				return true
		return false
	set(value):
		_page_dirty = value

var read_only := false
var last_error := OK


func _init(path: String = "user://settings") -> void:
	directory = path


static func key_for(uri: String) -> String:
	if uri.is_empty() or uri.length() > 8192:
		return ""
	# Network library URIs are stable (smb://<server id>/..., DLNA http media URLs); the
	# loopback SMB proxy URL is per run and never stored.
	var network := (
		uri.begins_with("smb://")
		or uri.begins_with("medialib://")
		or (
			(uri.begins_with("http://") or uri.begins_with("https://"))
			and not uri.begins_with("http://127.0.0.1")
		)
	)
	if not (
		uri.begins_with("content://")
		or uri.begins_with("file://")
		or uri.begins_with("usb://")
		or network
	):
		return ""
	# Android document identifiers and file paths can be case-sensitive.
	return uri.sha256_text()


static func clean_mode(value: Dictionary) -> Dictionary:
	var mode := value.duplicate(true)
	for key in RETIRED_FIELDS:
		mode.erase(key)
	if mode.has("color_grade"):
		if mode.color_grade is Dictionary:
			var grade := preload("res://scripts/color_grade.gd").new()
			grade.restore(mode.color_grade)
			mode.color_grade = grade.snapshot()
		else:
			mode.erase("color_grade")
	return mode


static func valid_mode(value: Variant) -> bool:
	if not value is Dictionary:
		return false
	if value.has("stereo_focus_mode"):
		var mode: Variant = value.stereo_focus_mode
		if (
			not (mode is int or mode is float)
			or not is_finite(float(mode))
			or float(mode) != floorf(float(mode))
			or int(mode) not in [0, 1, 2]
		):
			return false
	if (
		value.has("stereo_focus")
		and (
			not (value.stereo_focus is int or value.stereo_focus is float)
			or not is_finite(float(value.stereo_focus))
			or float(value.stereo_focus) < 0.3
			or float(value.stereo_focus) > 50
		)
	):
		return false
	if value.has("layout_auto") and not value.layout_auto is bool:
		return false
	var geometry: Variant = value.get("geometry")
	if (
		not (geometry is int or geometry is float)
		or not is_finite(float(geometry))
		or float(geometry) != floorf(float(geometry))
		or int(geometry) not in [0, 1, 2, 3]
	):
		return false
	for name in ["stereo_sbs", "swap_eyes"]:
		if not value.get(name) is bool:
			return false
	for name in ["top_bottom", "stereo_half", "subtitle_below_screen"]:
		if value.has(name) and not value[name] is bool:
			return false
	if value.has("flat_quarter_turns"):
		var turns: Variant = value.flat_quarter_turns
		if not (turns is int or turns is float) or float(turns) not in [0.0, 1.0, 2.0, 3.0]:
			return false
	if not preload("res://scripts/video_aspect.gd").valid(value):
		return false
	for flag in ["mirror_h", "mirror_v", "auto_crop", "auto_vertical"]:
		if value.has(flag) and not value[flag] is bool:
			return false
	if (
		value.has("video_trim")
		and not preload("res://scripts/video_black_bars.gd").valid(value.video_trim)
	):
		return false
	for key in ["subtitle_delay_ms", "secondary_delay_ms", "audio_delay_ms"]:
		if (
			value.has(key)
			and (
				not (value[key] is int or value[key] is float)
				or not is_finite(float(value[key]))
				or float(value[key]) != floorf(float(value[key]))
				or absf(float(value[key])) > (10000 if key == "audio_delay_ms" else 60000)
			)
		):
			return false
	if value.has("external_subtitle_uri"):
		if not value.external_subtitle_uri is String or value.external_subtitle_uri.length() > 8192:
			return false
		if (
			not value.external_subtitle_uri.is_empty()
			and not (
				value.external_subtitle_uri.begins_with("content://")
				or value.external_subtitle_uri.begins_with("file://")
				or value.external_subtitle_uri.begins_with("smb://")
			)
		):
			return false
	if value.has("track_choices"):
		if not value.track_choices is Dictionary or value.track_choices.size() > 3:
			return false
		for kind in value.track_choices:
			if (
				kind not in ["audio", "subtitle", "secondary_subtitle"]
				or not preload("res://scripts/track_preference.gd").valid(value.track_choices[kind])
			):
				return false
	if (
		value.has("subtitle_encodings")
		and not preload("res://scripts/file_subtitle_encoding.gd").valid(value.subtitle_encodings)
	):
		return false
	return (
		StereoView.valid(value) and preload("res://scripts/immersive_adjustments.gd").valid(value)
	)


func _bank_path(bank: int) -> String:
	return directory.path_join("file_modes_%d.json" % bank)


func _schema_version() -> int:
	return VERSION


static func _decode(text: String) -> Variant:
	var parser := JSON.new()
	return parser.data if parser.parse(text) == OK else null


static func _recover_saved_value(value: Variant) -> Dictionary:
	if not value is Dictionary:
		return {}
	if valid_mode(value):
		return clean_mode(value)
	# Preserve the original projection and packing. Repair optional settings independently.
	var mode := clean_mode(value)
	if (
		mode.has("video_trim")
		and not preload("res://scripts/video_black_bars.gd").valid(mode.video_trim)
	):
		mode.erase("video_trim")
	var defaults := {
		"secondary_delay_ms": 0,
		"stereo_size": 0,
		"auto_vertical": false,
		"mirror_h": false,
		"mirror_v": false,
		"auto_crop": false,
		"video_aspect_factor": 1.0,
		"video_aspect_preset": "original",
		"viewing_eye": 0,
		"stereo_horizontal": 0.0,
		"stereo_vertical": 0.0,
		"stereo_focus_mode": 0,
		"stereo_focus": 1.5,
		"flat_quarter_turns": 0,
		"audio_delay_ms": 0,
		"subtitle_delay_ms": 0
	}
	for field in preload("res://scripts/immersive_adjustments.gd").KEYS:
		defaults[field] = 0.0
	var core := mode.duplicate()
	for field in defaults:
		core.erase(field)
	if not valid_mode(core):
		return {}
	for field in defaults:
		if mode.has(field):
			core[field] = mode[field]
			if not valid_mode(core):
				core[field] = defaults[field]
	return core


func _read_bank(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if not file or file.get_length() > _max_bytes():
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
		or float(serial) != floorf(float(serial))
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
	var migrated: bool = version != VERSION
	for key in payload.entries:
		var entry: Variant = payload.entries[key]
		if (
			not key is String
			or key.length() != 64
			or not key.is_valid_hex_number(false)
			or not entry is Dictionary
		):
			continue
		var updated: Variant = entry.get("updated")
		if (
			not (updated is int or updated is float)
			or not is_finite(float(updated))
			or float(updated) != floorf(float(updated))
			or float(updated) < 1
			or float(updated) > float(serial)
		):
			continue
		var mode := _recover_saved_value(entry.get("mode"))
		if mode.is_empty():
			continue
		migrated = migrated or mode != entry.mode
		mode.geometry = int(mode.geometry)
		result[key] = {"mode": mode, "updated": int(updated)}
	return {
		"sequence": int(serial), "entries": result, "migrated": migrated, "bytes": file.get_length()
	}


func load_saved() -> void:
	_pages.clear()
	_stored_bytes = 0
	entries = {}
	sequence = 0
	active_bank = -1
	dirty = false
	read_only = false
	for bank in 2:
		var value := _read_bank(_bank_path(bank))
		if value.get("unsupported_schema", false):
			read_only = true
			continue
		if not value.is_empty() and int(value.sequence) > sequence:
			sequence = int(value.sequence)
			entries = value.entries
			active_bank = bank
			_stored_bytes = int(value.get("bytes", 0))
			dirty = bool(value.get("migrated", false))


func _max_bytes() -> int:
	return MAX_BYTES


func _paged() -> bool:
	return true


func _page_root() -> String:
	return directory.path_join("pages").path_join(_bank_path(0).get_file().trim_suffix("_0.json"))


func _trim_pages() -> void:
	if _pages.size() <= CLEAN_PAGES:
		return
	for prefix in _pages.keys():
		if _pages.size() <= CLEAN_PAGES:
			break
		if not _pages[prefix]._page_dirty:
			_pages.erase(prefix)


func _open_page(prefix: String) -> RefCounted:
	var page: RefCounted = _pages.get(prefix)
	if page:
		_pages.erase(prefix)
	else:
		page = get_script().new(_page_root().path_join(prefix))
		page.load_saved()
	_pages[prefix] = page
	return page


# Keep both original bank generations in place as the root page. Overflow pages
# branch on successive hash digits, even if space later opens up in a parent.
func _page_for(key: String, inserting := false) -> RefCounted:
	if not _paged() or entries.has(key) or key.is_empty():
		return self
	var page: RefCounted = self
	for length in range(1, key.length() + 1):
		var prefix := key.left(length)
		if (
			not _pages.has(prefix)
			and not DirAccess.dir_exists_absolute(_page_root().path_join(prefix))
		):
			if (
				not inserting
				or (page.entries.size() < LIMIT and page._stored_bytes < MAX_BYTES * 0.75)
			):
				break
		page = _open_page(prefix)
		if page.entries.has(key) or page.read_only:
			break
	return page


func lookup(uri: String) -> Dictionary:
	var key := entry_key(uri)
	var page := _page_for(key)
	var value: Dictionary = page.entries.get(key, {})
	_trim_pages()
	return value.get("mode", {}).duplicate(true)


func remember(uri: String, mode: Dictionary) -> bool:
	mode = clean_mode(mode)
	var key := entry_key(uri)
	if key.is_empty() or not valid_mode(mode):
		return false
	if lookup(uri) == mode:
		return true
	var page := _page_for(key, true)
	page._put_entry(key, {"mode": mode, "updated": page.sequence + 1})
	return true


func _put_entry(key: String, entry: Dictionary) -> void:
	# Reserve space for pending writes too, including JSON escaping of subtitle paths.
	if _paged():
		if entries.has(key):
			_stored_bytes -= JSON.stringify(JSON.stringify(entries[key])).to_utf8_buffer().size()
		else:
			_stored_bytes += key.length() + 8
		_stored_bytes += JSON.stringify(JSON.stringify(entry)).to_utf8_buffer().size()
	entries[key] = entry
	dirty = true


func entry_key(uri: String) -> String:
	return key_for(str(identity_aliases.get(uri, uri)))


func register_usb_identity(uri: String, identity: String) -> bool:
	if (
		not uri.begins_with("usb://")
		or not identity.begins_with("usb://stable/")
		or identity.length() > 8192
	):
		return false
	var volume := identity.trim_prefix("usb://stable/").get_slice("/", 0)
	if volume.length() != 64 or not volume.is_valid_hex_number(false):
		return false
	if identity_aliases.get(uri, "") == identity:
		return false
	identity_aliases[uri] = identity
	return true


func _commit(staged: String, target: String) -> Error:
	return DirAccess.rename_absolute(staged, target)


func relocate(old_uri: String, new_uri: String, title: String = "") -> bool:
	var old_key := entry_key(old_uri)
	var new_key := entry_key(new_uri)
	var source := _page_for(old_key)
	if old_key.is_empty() or new_key.is_empty() or not source.entries.has(old_key):
		return false
	var target := _page_for(new_key, true)
	if target.read_only or source.read_only:
		return false
	var value: Dictionary = source.entries[old_key].duplicate(true)
	if value.has("uri"):
		value.uri = new_uri
	if value.has("title") and not title.is_empty():
		value.title = title.left(256)
	if value.has("updated"):
		value.updated = target.sequence + 1
	target._put_entry(new_key, value)
	if old_key != new_key:
		source.entries.erase(old_key)
		source.dirty = true
	return true


## The completed native rename lists the video first and its same-directory companions after it.
func relocate_subtitles(video_uri: String, moves: Array) -> void:
	if moves.size() < 2:
		return
	var root := _page_root()
	var folders := (
		DirAccess.get_directories_at(root)
		if DirAccess.dir_exists_absolute(root)
		else PackedStringArray()
	)
	for prefix in folders:
		if prefix.length() <= 64 and prefix.is_valid_hex_number(false):
			_open_page(prefix)
	for page in _pages.values():
		page._rename_subtitles(video_uri, moves)
	_rename_subtitles(video_uri, moves)
	_trim_pages()


func _rename_subtitles(video_uri: String, moves: Array) -> void:
	var local := video_uri.begins_with("file://")
	var folder := video_uri.get_base_dir()
	if local:
		folder = folder.uri_decode()
	var names := {}
	for move in moves.slice(1):
		if move is Dictionary and move.get("from") is String and move.get("to") is String:
			names[move.from] = move.to
	if names.is_empty():
		return
	for entry in entries.values():
		var mode: Dictionary = entry.mode
		var uri := str(mode.get("external_subtitle_uri", ""))
		var path := uri.uri_decode() if local else uri
		if path.get_base_dir() != folder or not names.has(path.get_file()):
			continue
		var renamed: String = names[path.get_file()]
		mode.external_subtitle_uri = uri.get_base_dir().path_join(
			renamed.uri_encode() if local else renamed
		)
		dirty = true


func save() -> bool:
	if read_only and dirty:
		last_error = ERR_UNAVAILABLE
		return false
	if not _save_bank():
		return false
	for page in _pages.values():
		if not page._save_bank():
			last_error = page.last_error
			return false
	_trim_pages()
	last_error = OK
	return true


func _save_bank() -> bool:
	if not _page_dirty:
		return true
	if read_only:
		last_error = ERR_UNAVAILABLE
		return false
	if sequence >= 9007199254740990:
		last_error = ERR_OUT_OF_MEMORY
		return false
	last_error = DirAccess.make_dir_recursive_absolute(directory)
	if last_error != OK:
		return false
	var next_bank := 0 if active_bank != 0 else 1
	var target := _bank_path(next_bank)
	var staged := target + ".tmp"
	var encoded := JSON.stringify({"sequence": sequence + 1, "entries": entries})
	var serialized := JSON.stringify(
		{
			"schema_version": _schema_version(),
			"sequence": sequence + 1,
			"payload_json": encoded,
			"payload_sha256": encoded.sha256_text()
		}
	)
	if serialized.to_utf8_buffer().size() > _max_bytes():
		last_error = ERR_OUT_OF_MEMORY
		return false
	var file := FileAccess.open(staged, FileAccess.WRITE)
	if not file:
		last_error = FileAccess.get_open_error()
		return false
	file.store_string(serialized)
	file.flush()
	last_error = file.get_error()
	file.close()
	if last_error != OK:
		return false
	if _read_bank(staged).get("sequence", 0) != sequence + 1:
		last_error = ERR_FILE_CORRUPT
		return false
	last_error = _commit(staged, target)
	if last_error != OK:
		return false
	sequence += 1
	active_bank = next_bank
	_stored_bytes = serialized.to_utf8_buffer().size()
	dirty = false
	return true
