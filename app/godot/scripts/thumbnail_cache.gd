extends RefCounted
## Pictures for library tiles. Played videos get a frame of the displayed picture (see capture).
## DLNA items prefer the cover their server offers, with the played frame as fallback. Nothing
## here opens or reads a video file. Local previews arrive from Android's bounded worker.
## Settings > clear cache empties this single shared directory.

const DIRECTORY := "user://thumbnails"
const SIZE := Vector2i(320, 180)
const SHADER_2D := preload("res://shaders/thumbnail.gdshader")
const SHADER_OES := preload("res://shaders/thumbnail_oes.gdshader")
const KEEP_TEXTURES := 96
const MAX_IMAGES := -1
const MAX_BYTES := 1024 * 1024 * 1024
const SPECULATIVE_BYTES := 64 * 1024 * 1024
const INDEX_FILE := DIRECTORY + "/index.bin"
const INDEX_BYTES := 48 * 1024 * 1024
static var revision := 0
static var _reads := {}
static var _job := {}
static var _task := -1
static var _last_upload_frame := -1
static var _clear_task := -1
static var _records := {}
static var _disk_bytes := 0
static var _speculative_bytes := 0
static var _index_result := {}
static var _index_bytes := 0
static var _index_speculative := 0
static var _index_loaded := false
static var _index_task := -1
static var _save_task := -1
static var _dirty := false
static var _save_after := 0
static var _failed := {}

static var _textures: Dictionary = {}  # file path -> ImageTexture, most recent last
static var _protected: Dictionary = {}  # the current recent entries survive normal browsing


static func protect_keys(keys: Array) -> void:
	_protected.clear()
	for key in keys.slice(0, 32):
		if key is String and not key.is_empty():
			_protected[path_for(key)] = true


static func path_for(key: String) -> String:
	return DIRECTORY.path_join(key.sha1_text() + ".jpg")


static func relocate(old_uri: String, new_uri: String) -> void:
	if clearing() or old_uri == new_uri:
		return
	if is_preview(old_uri):
		forget(old_uri)
		forget(new_uri)
		return
	_ensure_index()
	var old_path := path_for(old_uri)
	var new_path := path_for(new_uri)
	DirAccess.remove_absolute(new_path + ".preview")
	_invalidate(old_path)
	_invalidate(new_path)
	_untrack(new_path.get_file())
	if FileAccess.file_exists(new_path):
		DirAccess.remove_absolute(new_path)
	if FileAccess.file_exists(old_path):
		if DirAccess.rename_absolute(old_path, new_path) == OK:
			var record: Dictionary = _records.get(old_path.get_file(), {})
			_untrack(old_path.get_file())
			if not record.is_empty():
				_track(new_path.get_file(), record)


static func has(key: String) -> bool:
	return (
		not clearing()
		and not key.is_empty()
		and (
			_records.has(path_for(key).get_file())
			if _index_loaded
			else FileAccess.file_exists(path_for(key))
		)
	)


static func is_preview(key: String) -> bool:
	return not clearing() and FileAccess.file_exists(path_for(key) + ".preview")


static func preview_matches(key: String, signature: String) -> bool:
	return (
		not is_preview(key)
		or FileAccess.get_file_as_string(path_for(key) + ".preview") == signature.sha256_text()
	)


static func forget(key: String) -> void:
	if clearing():
		return
	_ensure_index()
	_untrack(path_for(key).get_file())
	_invalidate(path_for(key))
	DirAccess.remove_absolute(path_for(key))
	DirAccess.remove_absolute(path_for(key) + ".preview")


static func texture(key: String) -> Texture2D:
	if key.is_empty() or clearing():
		return null
	return _request(path_for(key), true)


static func cover_texture(path: String) -> Texture2D:
	if path.is_empty() or clearing():
		return null
	return _request(path, false)


static func _request(path: String, local: bool) -> Texture2D:
	if _textures.has(path):
		var cached: Texture2D = _textures[path]
		_textures.erase(path)
		_textures[path] = cached
		return cached
	if local and _index_loaded and not _records.has(path.get_file()):
		return null
	if not _failed.has(path) and _job.get("path") != path and not _reads.has(path):
		_enqueue(path, {"path": path, "local": local})
	return null


static func queue_image(
	key: String,
	bytes: PackedByteArray,
	signature := "",
	mode: Dictionary = {},
	source_size := Vector2.ZERO
) -> void:
	if clearing() or bytes.is_empty() or key.is_empty():
		return
	var path := path_for(key)
	_invalidate(path)
	_enqueue(
		path,
		{
			"path": path,
			"local": true,
			"key": key,
			"body": bytes,
			"signature": signature,
			"mode": mode,
			"source_size": source_size
		}
	)


static func _enqueue(path: String, job: Dictionary) -> void:
	_reads[path] = job
	if _reads.size() > KEEP_TEXTURES:
		_reads.erase(_reads.keys()[0])


static func _invalidate(path: String) -> void:
	_reads.erase(path)
	_failed.erase(path)
	_textures.erase(path)
	if _job.get("path") == path:
		_job.discard = true


static func _decode_image(input: Dictionary, output: Array) -> void:
	var image := Image.new()
	if input.has("body"):
		var bytes: PackedByteArray = input.body
		if (
			image.load_jpg_from_buffer(bytes) != OK
			and image.load_png_from_buffer(bytes) != OK
			and image.load_webp_from_buffer(bytes) != OK
		):
			return
		if not input.signature.is_empty():
			if image.get_width() > 1280 or image.get_height() > 1280:
				return
			image = preview_frame(image, input.mode, input.source_size)
		output.append(fit(image))
	elif input.local:
		var file := FileAccess.open(input.path, FileAccess.READ)
		if not file or file.get_length() > 512 * 1024:
			return
		if (
			image.load_jpg_from_buffer(file.get_buffer(file.get_length())) == OK
			and image.get_size() == SIZE
		):
			output.append(image)
	elif image.load(input.path) == OK and not image.is_empty():
		output.append(image)


static func can_upload() -> bool:
	return _last_upload_frame != Engine.get_process_frames()


static func _upload(path: String, image: Image) -> void:
	_last_upload_frame = Engine.get_process_frames()
	_textures[path] = ImageTexture.create_from_image(image)
	while _textures.size() > KEEP_TEXTURES:
		_textures.erase(_textures.keys()[0])
	revision += 1


static func poll() -> void:
	if clearing():
		if WorkerThreadPool.is_task_completed(_clear_task):
			WorkerThreadPool.wait_for_task_completion(_clear_task)
			_clear_task = -1
		return
	if not _index_loaded:
		if _index_task < 0:
			_index_task = WorkerThreadPool.add_task(_read_index)
		if not WorkerThreadPool.is_task_completed(_index_task):
			return
		_ensure_index()
	if _save_task >= 0 and WorkerThreadPool.is_task_completed(_save_task):
		WorkerThreadPool.wait_for_task_completion(_save_task)
		_save_task = -1
	if _dirty and _save_task < 0 and Time.get_ticks_msec() >= _save_after:
		_save_task = WorkerThreadPool.add_task(_save_index.bind(_records.duplicate()))
		_dirty = false
	if _task >= 0:
		if not WorkerThreadPool.is_task_completed(_task) or not can_upload():
			return
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
		var job := _job
		_job = {}
		if not job.get("discard", false):
			if job.result.is_empty():
				_failed[job.path] = true
				if _failed.size() > KEEP_TEXTURES:
					_failed.erase(_failed.keys()[0])
				if job.local and not job.has("body"):
					_remove_file(job.path.get_file())
				revision += 1
			elif job.has("body"):
				if job.signature.is_empty() or not has(job.key):
					store(job.key, job.result[0], job.signature)
			else:
				_upload(job.path, job.result[0])
				if job.local:
					var name: String = job.path.get_file()
					var record: Dictionary = _records.get(name, {})
					if not record.is_empty():
						_untrack(name)
						_track(
							name,
							record.merged(
								{"used": int(Time.get_unix_time_from_system() * 1000)}, true
							)
						)
	while not _reads.is_empty():
		var path: String = _reads.keys().front()
		var job: Dictionary = _reads[path]
		_reads.erase(path)
		if job.local and not job.has("body") and not _records.has(path.get_file()):
			continue
		_job = job
		_job.result = []
		_task = WorkerThreadPool.add_task(_decode_image.bind(job.duplicate(), _job.result))
		break


static func pending(key: String) -> bool:
	var path := path_for(key)
	return _reads.has(path) or _job.get("path") == path


static func failed(path: String) -> bool:
	return _failed.has(path)


## Fills SIZE (centre crop, no bars) and stores it as the picture of [key].
static func store(key: String, image: Image, preview_signature: String = "") -> bool:
	if clearing() or key.is_empty() or not image or image.is_empty():
		return false
	_ensure_index()
	var picture := fit(image)
	DirAccess.make_dir_recursive_absolute(DIRECTORY)
	var path := path_for(key)
	_invalidate(path)
	var bytes := picture.save_jpg_to_buffer(0.85)
	var file := FileAccess.open(path + ".tmp", FileAccess.WRITE)
	if not file or not file.store_buffer(bytes):
		return false
	file.close()
	if DirAccess.rename_absolute(path + ".tmp", path) != OK:
		return false
	if preview_signature.is_empty():
		DirAccess.remove_absolute(path + ".preview")
	else:
		var marker := FileAccess.open(path + ".preview", FileAccess.WRITE)
		if not marker:
			forget(key)
			return false
		marker.store_string(preview_signature.sha256_text())
		marker.close()
	var preview := not preview_signature.is_empty()
	_untrack(path.get_file())
	_track(
		path.get_file(),
		{
			"bytes": bytes.size() + (64 if preview else 0),
			"quality": "speculative" if preview else "played",
			"used": int(Time.get_unix_time_from_system() * 1000)
		}
	)
	if can_upload():
		_upload(path, picture)
	else:
		_request(path, true)
	prune(MAX_IMAGES, MAX_BYTES, path)
	return true


static func _read_index() -> void:
	var records: Dictionary = {}
	var prior: Dictionary = {}
	var saved := FileAccess.open(INDEX_FILE, FileAccess.READ)
	if saved and saved.get_length() <= INDEX_BYTES:
		var parsed: Variant = saved.get_var()
		if parsed is Dictionary:
			prior = parsed
	var directory := DirAccess.open(DIRECTORY)
	if directory:
		for name in directory.get_files():
			if (
				name in ["index.bin.tmp", "index.bin.pending"]
				or _generated_image(name.trim_suffix(".tmp")) and name.ends_with(".tmp")
				or _generated_image(name.trim_suffix(".prefetch")) and name.ends_with(".prefetch")
			):
				directory.remove(name)
			if not _generated_image(name):
				continue
			var record: Dictionary = prior[name] if prior.get(name) is Dictionary else {}
			# Directory membership is authoritative. Reuse metadata for known JPEGs
			# instead of opening every image before the first tile can appear.
			var length := int(record.bytes) if record.get("bytes") is int else 0
			if length <= 0 or length > 512 * 1024:
				var file := FileAccess.open(DIRECTORY.path_join(name), FileAccess.READ)
				if not file:
					continue
				length = (
					file.get_length()
					+ (64 if FileAccess.file_exists(DIRECTORY.path_join(name) + ".preview") else 0)
				)
			var used := int(record.used) if record.get("used") is int else 0
			if used <= 0:
				used = FileAccess.get_modified_time(DIRECTORY.path_join(name)) * 1000
			records[name] = {
				"bytes": length,
				"local": bool(record.get("local", false)),
				"quality":
				(
					"speculative"
					if (
						record.get("quality") == "speculative"
						or (
							record.is_empty()
							and FileAccess.file_exists(DIRECTORY.path_join(name) + ".preview")
						)
					)
					else "played"
				),
				"used": used
			}
	var ordered := records.keys()
	ordered.sort_custom(func(a, b): return records[a].used < records[b].used)
	_index_result = {}
	_index_bytes = 0
	_index_speculative = 0
	for name in ordered:
		_index_result[name] = records[name]
		_index_bytes += records[name].bytes
		if records[name].quality == "speculative":
			_index_speculative += records[name].bytes


static func _ensure_index() -> void:
	if _index_loaded:
		return
	if _index_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_index_task)
		_index_task = -1
	else:
		_read_index()
	_records = _index_result
	_index_result = {}
	_disk_bytes = _index_bytes
	_speculative_bytes = _index_speculative
	_index_loaded = true
	if not clearing():
		prune()


static func _generated_image(name: String) -> bool:
	return (
		name.length() == 44 and name.ends_with(".jpg") and name.get_basename().is_valid_hex_number()
	)


static func _save_index(records: Dictionary) -> void:
	var file := FileAccess.open(INDEX_FILE + ".tmp", FileAccess.WRITE)
	if not file:
		return
	file.store_var(records)
	file.close()
	DirAccess.rename_absolute(INDEX_FILE + ".tmp", INDEX_FILE)


static func _track(name: String, record: Dictionary) -> void:
	_records[name] = record
	_disk_bytes += record.bytes
	if record.quality == "speculative":
		_speculative_bytes += record.bytes
	_mark_dirty()


static func _untrack(name: String) -> void:
	if not _records.has(name):
		return
	var record: Dictionary = _records[name]
	_disk_bytes -= record.bytes
	if record.quality == "speculative":
		_speculative_bytes -= record.bytes
	_records.erase(name)
	_mark_dirty()


static func _mark_dirty() -> void:
	if not _dirty:
		_save_after = Time.get_ticks_msec() + 1000
	_dirty = true


static func _remove_file(name: String) -> bool:
	if not _generated_image(name):
		return false
	var path := DIRECTORY.path_join(name)
	if FileAccess.file_exists(path) and DirAccess.remove_absolute(path) != OK:
		return false
	DirAccess.remove_absolute(path + ".preview")
	_untrack(name)
	_invalidate(path)
	return true


static func prune(max_images: int = -1, max_bytes: int = MAX_BYTES, keep: String = "") -> void:
	if clearing():
		return
	_ensure_index()
	_evict(_speculative_bytes - SPECULATIVE_BYTES, true, keep)
	_evict(_disk_bytes - max_bytes, true, keep, max_images)
	_evict(_disk_bytes - max_bytes, false, keep, max_images)


static func _evict(bytes: int, speculative_only: bool, keep: String, max_images: int = -1) -> void:
	if bytes <= 0 and (max_images < 0 or _records.size() <= max_images):
		return
	for name in _records.keys():
		if bytes <= 0 and (max_images < 0 or _records.size() <= max_images):
			break
		var path := DIRECTORY.path_join(name)
		var record: Dictionary = _records[name]
		if (
			path == keep
			or _protected.has(path)
			or (speculative_only and record.quality != "speculative")
		):
			continue
		if _remove_file(name):
			bytes -= int(record.bytes)


static func fit(image: Image) -> Image:
	var picture := image.duplicate() as Image
	if picture.is_compressed():
		picture.decompress()
	picture.convert(Image.FORMAT_RGB8)
	var scale := maxf(float(SIZE.x) / picture.get_width(), float(SIZE.y) / picture.get_height())
	var scaled := Vector2i(
		maxi(SIZE.x, ceili(picture.get_width() * scale)),
		maxi(SIZE.y, ceili(picture.get_height() * scale))
	)
	picture.resize(scaled.x, scaled.y, Image.INTERPOLATE_BILINEAR)
	return picture.get_region(Rect2i((scaled - SIZE) / 2, SIZE))


## Files and bytes in the cache.
static func usage() -> Vector2i:
	if clearing():
		return Vector2i.ZERO
	var dir := DirAccess.open(DIRECTORY)
	if not dir:
		return Vector2i.ZERO
	var files := 0
	var bytes := 0
	for name in dir.get_files():
		if not _generated_image(name):
			continue
		var file := FileAccess.open(DIRECTORY.path_join(name), FileAccess.READ)
		if file:
			files += 1
			bytes += file.get_length()
	return Vector2i(files, bytes)


static func clear_memory() -> void:
	_textures.clear()
	_reads.clear()
	_failed.clear()
	if not _job.is_empty():
		_job.discard = true


static func clearing() -> bool:
	return _clear_task >= 0


static func clear_in_background() -> void:
	if clearing():
		return
	clear_memory()
	_records.clear()
	_disk_bytes = 0
	_speculative_bytes = 0
	_dirty = false
	_index_loaded = true
	_clear_task = WorkerThreadPool.add_task(_erase_files.bind(_save_task, _index_task, _task))
	_save_task = -1
	_index_task = -1
	_task = -1
	_job = {}
	revision += 1


static func _erase_files(save_task: int, index_task: int, read_task: int) -> void:
	for task in [save_task, index_task, read_task]:
		if task >= 0:
			WorkerThreadPool.wait_for_task_completion(task)
	_index_result.clear()
	var dir := DirAccess.open(DIRECTORY)
	if not dir:
		return
	for name in dir.get_files():
		if (
			name in ["index.bin", "index.bin.tmp"]
			or _generated_image(name.trim_suffix(".preview").trim_suffix(".tmp"))
		):
			dir.remove(name)


static func finish() -> void:
	for task in [_task, _clear_task, _save_task, _index_task]:
		if task >= 0:
			WorkerThreadPool.wait_for_task_completion(task)
	_task = -1
	_job = {}
	_reads.clear()
	_save_task = -1
	_clear_task = -1
	_index_task = -1
	if _dirty:
		_save_index(_records)
		_dirty = false


static func clear() -> void:
	clear_in_background()
	finish()


## Part of one eye that makes a 16:9 picture: the whole flat frame, the centre of VR180 /
## fisheye, a quarter of the 360 panorama. (x, y, width, height) in eye UV, row 0 on top.
static func crop_for(geometry: int, eye_size: Vector2) -> Vector4:
	var width: float = [1.0, 0.5, 0.5, 0.25][clampi(geometry, 0, 3)]
	var height := width * eye_size.x / maxf(1.0, eye_size.y) * float(SIZE.y) / SIZE.x
	if height > 1.0:
		width /= height
		height = 1.0
	return Vector4((1.0 - width) * 0.5, (1.0 - height) * 0.5, width, height)


## Match displayed-frame crops without presenting both packed eyes in a tile.
static func preview_frame(image: Image, mode: Dictionary, source_size: Vector2) -> Image:
	var start := Vector2.ZERO
	var span := Vector2.ONE
	var eye := source_size
	if bool(mode.get("stereo", false)):
		if bool(mode.get("top_bottom", false)):
			span.y = 0.5
			if not bool(mode.get("stereo_half", false)):
				eye.y *= 0.5
		else:
			span.x = 0.5
			if not bool(mode.get("stereo_half", false)):
				eye.x *= 0.5
		if bool(mode.get("swap", false)):
			start = Vector2.ONE - span
	var crop := crop_for(int(mode.get("geometry", 0)), eye)
	var size := Vector2(image.get_size())
	var at := Vector2i((start + Vector2(crop.x, crop.y) * span) * size)
	var extent := Vector2i(Vector2(crop.z, crop.w) * span * size).max(Vector2i.ONE)
	var picture := image.get_region(Rect2i(at, extent))
	# Half-width/half-height packing has non-square eye pixels. The UV crop is
	# already 16:9 in display space; stretch it before the cache's cover-fit step.
	picture.resize(SIZE.x, SIZE.y, Image.INTERPOLATE_BILINEAR)
	return picture


## Renders the left eye of a bound video frame (an RGBA texture, or the decoder's external image)
## into SIZE. Call while that frame is bound; resolves after the frame is drawn.
static func capture(
	parent: Node,
	color: RID,
	decoder: bool,
	stereo_sbs: bool,
	crop: Vector4,
	uv_scale: Vector2 = Vector2.ONE,
	top_bottom: bool = false,
	size: Vector2i = SIZE
) -> Image:
	var viewport := SubViewport.new()
	viewport.size = size
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 1.0
	camera.position = Vector3(0, 0, 1)
	viewport.add_child(camera)
	var quad := MeshInstance3D.new()
	var mesh := QuadMesh.new()
	mesh.size = Vector2(float(size.x) / size.y, 1.0)
	quad.mesh = mesh
	var material := ShaderMaterial.new()
	material.shader = SHADER_OES if decoder else SHADER_2D
	material.set_shader_parameter("stereo_sbs", stereo_sbs)
	material.set_shader_parameter("top_bottom", top_bottom)
	material.set_shader_parameter("crop", crop)
	material.set_shader_parameter("color_uv_scale", uv_scale)
	quad.material_override = material
	viewport.add_child(quad)
	parent.add_child(viewport)
	RenderingServer.material_set_param(material.get_rid(), "color_texture", color)
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	RenderingServer.material_set_param(material.get_rid(), "color_texture", null)
	viewport.queue_free()
	return image
