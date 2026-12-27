extends "res://scripts/file_whisper_memory.gd".SettingsBank
## How much opening and ending to skip, kept per folder: the episodes of a series sit together, so
## what one of them is set to holds for the next. Everything else about per-file settings (privacy
## choice, clearing, the two checked banks) is the base class's, asked with the file's own address.
const LONGEST_MS := 300000
## The open file's folder. Other files find theirs from their address.
var _folders := {}


func _bank_path(bank: int) -> String:
	return directory.path_join("folder_skip_range_%d.json" % bank)


func _value_field() -> String:
	return "skip_range"


static func _length(value: Variant) -> bool:
	return (
		(value is int or value is float)
		and is_finite(float(value))
		and float(value) >= 0.0
		and float(value) <= LONGEST_MS
	)


func _valid_value(value: Variant) -> bool:
	return (
		value is Dictionary
		and value.get("enabled") is bool
		and _length(value.get("intro_ms"))
		and _length(value.get("outro_ms"))
	)


func _normalize_value(value: Dictionary) -> Dictionary:
	return {
		"enabled": value.enabled, "intro_ms": int(value.intro_ms), "outro_ms": int(value.outro_ms)
	}


## A path names its own folder, however the file was reached (browsing, search, Recent). A server's
## episode belongs to its season. "" where there is nothing to tell neighbours by: the file stands alone.
static func folder_of(uri: String, location: Dictionary = {}, metadata: Dictionary = {}) -> String:
	if uri.begins_with("file://") or uri.begins_with("smb://") or uri.begins_with("usb://"):
		return "folder://" + uri.get_base_dir().sha256_text()
	var server := str(location.get("server_id", ""))
	if uri.begins_with("medialib://"):
		server = uri.trim_prefix("medialib://").get_slice("/", 0)
	var container := str(metadata.get("season_id", ""))
	var path: Variant = location.get("folder_path", location.get("stack", []))
	if container.is_empty() and path is Array and not path.is_empty() and path.back() is Dictionary:
		container = str(path.back().get("id", ""))
	if not server.is_empty() and not container.is_empty():
		return "folder://" + JSON.stringify([server, container]).sha256_text()
	if location.get("type") == "local" and not str(location.get("folder_uri", "")).is_empty():
		return "folder://" + str(location.folder_uri).sha256_text()
	return ""


## Call when a file opens, and again when a USB drive turns out to be a known one.
func place(uri: String, location: Dictionary, metadata: Dictionary) -> void:
	_folders = {uri: folder_of(str(identity_aliases.get(uri, uri)), location, metadata)}


func folder(uri: String) -> String:
	return _folders[uri] if _folders.has(uri) else folder_of(str(identity_aliases.get(uri, uri)))


func entry_key(uri: String) -> String:
	var name := folder(uri)
	return name.sha256_text() if not name.is_empty() else super.entry_key(uri)


## Moving or renaming one file takes nothing along: what is stored belongs to the folder it left.
func relocate(_old_uri: String, _new_uri: String, _title: String = "") -> bool:
	return false
