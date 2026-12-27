extends RefCounted
## Owns playback/queue actions and source selection.

var _host_ref: WeakRef
var _is_finishing: Callable
const Log := preload("res://scripts/diagnostic_log.gd")
const Video := preload("res://scripts/mpv_video_display.gd")
const ThumbnailCache := preload("res://scripts/thumbnail_cache.gd")
const MediaFiles := preload("res://scripts/media_files.gd")
const I18n := preload("res://scripts/i18n.gd")

var _queue_add_mode := false
var _queue_end_key := ""


func _init(host: Node3D, is_finishing: Callable) -> void:
	_host_ref = weakref(host)
	_is_finishing = is_finishing


func open_external(value: Dictionary) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	var uri := str(value.get("uri", ""))
	if not uri.begins_with("externalvideo://"):
		return
	host.library_menu.server_browser.cancel_queue_part_lookup()
	host.library_menu.dismiss()
	host.player_menu.dismiss()
	host.grab = {}
	host.stick_controls.suspend()
	host.player_menu = host.video_menu
	if host.video.open_library(uri, str(value.get("title", "Video"))):
		host.presentation_coordinator._show_player_menu()
	elif preload("res://scripts/platform_methods.gd").supports(
		host.video.platform, "external_playback_release"
	):
		host.video.platform.external_playback_release(uri)


func _on_library_chosen(uri: String, title: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host) or not MediaFiles.is_video(uri, title):
		return
	var selection: Dictionary = host.library_menu.server_browser.selection
	host.library_menu.server_browser.selection = {}
	if selection.get("uri", "") != uri:
		selection = {}
	if _queue_add_mode:
		var metadata := selection
		for item in host.library_menu.video_queue(selection):
			if item.uri == uri:
				metadata = item.get("metadata", {}).merged(selection, true)
				break
		host.playback_queue.custom = true
		host.playback_queue.append([{"uri": uri, "title": title, "metadata": metadata}])
		_save_queue()
		host.library_menu.status = "Added to playback queue"
		host.library_menu.refresh()
		return
	host.library_menu.server_browser.cancel_queue_part_lookup()
	host.library_menu.dismiss()
	if host.player_menu:
		host.player_menu.dismiss()
	host.grab = {}
	host.stick_controls.suspend()
	host.player_menu = host.video_menu
	host.playback_queue.anchor = uri
	if not host.playback_queue.custom:
		host.video_queue = host.library_menu.video_queue(selection)
	if host.playback_queue.find(uri).is_empty():
		host.playback_queue.append([{"uri": uri, "title": title}])
	var metadata := selection
	if not uri.begins_with("medialib://"):
		for row in host.library_menu.rows:
			if str(row.get("uri", "")) == uri:
				metadata = row.duplicate(true)
				break
	if metadata.get("uri", "") != uri:
		metadata = {}
	if not host.playback_queue.find(uri).is_empty():
		host.playback_queue.find(uri).metadata = metadata.duplicate(true)
	if host.playback_queue.shuffle:
		host.playback_queue.configure("queue_shuffle", true, uri)
	_save_queue()
	if host.video.open_library(uri, title, metadata):
		host.presentation_coordinator._show_player_menu()


func _adjacent_video(direction: int, wrap: bool = false, automatic: bool = false) -> Dictionary:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return {}
	if not host.video:
		return {}
	var part: Dictionary = host.video.adjacent_movie_part(direction)
	if not part.is_empty() or (host.video.has_movie_parts() and not automatic):
		return part
	return host.playback_queue.adjacent(host.video.queue_entry_uri(), direction, wrap)


func _navigate_video(direction: int) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	var item = _adjacent_video(direction)
	if item.is_empty():
		return
	host.grab = {}
	host.stick_controls.suspend()
	host.menu_touched_ms = Time.get_ticks_msec()
	_open_queue_item(host, item)


func _open_queue_item(host: Node3D, item: Dictionary, from_start: bool = false) -> void:
	var browser: RefCounted = host.library_menu.server_browser
	browser.cancel_queue_part_lookup()
	var current_uri: String = host.video.local_uri
	var current_session: int = host.video.media.session_id
	var metadata: Dictionary = item.get("metadata", {}).duplicate(true)
	metadata.erase("start_ms")
	var uri := str(item.uri)
	var title := str(item.title)
	var row := metadata.merged({"uri": uri, "title": title}, true)
	if (
		uri.begins_with("medialib://")
		and str(row.get("movie_uri", "")).is_empty()
		and host.video.history_enabled
	):
		row.movie_uri = host.video.recent_files.lookup(uri).get("movie_uri", "")
	var ready := func(resolved: Dictionary) -> void:
		if not is_instance_valid(host) or host.is_queued_for_deletion():
			return
		if host.video.local_uri != current_uri or host.video.media.session_id != current_session:
			return
		resolved = resolved.duplicate(true)
		resolved.erase("start_ms")
		var queued: Dictionary = host.playback_queue.find(uri)
		if not queued.is_empty() and resolved.has("parts"):
			resolved.queue_uri = uri
		host.video.open_library(
			str(resolved.get("uri", uri)), str(resolved.get("title", title)), resolved, from_start
		)
		var movie_uri := str(resolved.get("movie_uri", ""))
		if (
			not movie_uri.is_empty()
			and not queued.is_empty()
			and queued.metadata.get("movie_uri", "") != movie_uri
		):
			queued.metadata.movie_uri = movie_uri
			_save_queue()
		if host.player_menu and host.player_menu.visible:
			host.player_menu.refresh()
	if not browser.resolve_queue_parts(row, ready):
		ready.call(metadata)


func _queue_action(operation: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.playback_queue.anchor = host.video.queue_entry_uri()
	if operation == "queue_add":
		_queue_add_mode = true
		host.library_menu.queue_add_mode = true
		host.presentation_coordinator._show_library_menu()
		return
	if operation == "queue_done":
		_queue_add_mode = false
		host.library_menu.queue_add_mode = false
		host.presentation_coordinator._show_player_menu()
		host.video_menu._adjustment = ""
		host.video_menu.section = 0
		host.video_menu._quick_open = "queue"
		host.video_menu.refresh()
		return
	if operation == "queue_add_list":
		host.playback_queue.custom = true
		host.playback_queue.append(host.library_menu.video_queue())
	elif operation == "queue_clear":
		host.playback_queue.clear()
		host.playback_queue.custom = false
	else:
		var parts = operation.split("_")
		if parts.size() != 3 or not parts[2].is_valid_int():
			return
		var index = int(parts[2])
		if index < 0 or index >= host.video_queue.size():
			return
		if parts[1] != "play":
			host.playback_queue.custom = true
		match parts[1]:
			"play":
				var item = host.video_queue[index]
				if host.playback_queue.shuffle:
					host.playback_queue.configure("queue_shuffle", true, str(item.uri))
				host.player_menu = host.video_menu
				_open_queue_item(host, item)
			"remove":
				host.playback_queue.remove(index)
			"up":
				host.playback_queue.move(index, -1)
			"down":
				host.playback_queue.move(index, 1)
	_save_queue()
	if host.video_menu and host.video_menu.visible:
		host.video_menu.refresh()


func _save_queue() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.settings.set_value("playback", "queue", host.playback_queue.saved_entries())
	host.settings.set_value("playback", "custom_queue", host.playback_queue.custom)
	host.settings.save(host.settings_path)


func _advance_queue(session_id: int, uri: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if (
		host.video.media.session_id != session_id
		or host.video.local_uri != uri
		or (not host.video.completed_presentation())
	):
		return
	if host.video.loop_enabled:
		return
	if host.library_menu.server_browser.queue_part_lookup_pending():
		return
	var item = _adjacent_video(1, host.playback_queue.loop, true)
	if item.is_empty():
		if host.video.skip_range.finished():
			host.video.skip_range.hold()
			return
		_on_menu_action("stop")
		return
	# An automatic next entry starts at zero; manual navigation retains its resume policy.
	_open_queue_item(host, item, true)


func _on_video_changed() -> void:
	var host := _host_ref.get_ref() as Node3D
	if (
		not is_instance_valid(host)
		or host.is_queued_for_deletion()
		or not host.is_inside_tree()
		or not _is_finishing.is_valid()
		or bool(_is_finishing.call())
	):
		return
	if host.video.media.state != "ended" and not host.video.skip_range.finished():
		_queue_end_key = ""
	elif not host.video.loop_enabled and host.video.completed_presentation():
		var key = (
			"%s/%s/%s"
			% [
				host.video.media.session_id,
				host.video.local_uri,
				host.video.media.last_pair.get("source_epoch", 0)
			]
		)
		if key != _queue_end_key:
			_queue_end_key = key
			host.playback_coordinator._advance_queue.call_deferred(
				host.video.media.session_id, host.video.local_uri
			)
	_update_thumbnail_protection()
	host.presentation_coordinator._update_background()
	host.update_status()
	if host.player_menu and host.player_menu.visible:
		if not host.library_menu.visible and host.presentation_coordinator._defer_video_controls():
			return
		host.player_menu.refresh_values()


func _on_video_thumbnail_ready(_uri: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if host.library_menu and host.library_menu.visible:
		host.library_menu.refresh()


func _update_thumbnail_protection() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if not host.video or host.thumbnail_history_sequence == host.video.recent_files.sequence:
		return
	host.thumbnail_history_sequence = host.video.recent_files.sequence
	ThumbnailCache.protect_keys(
		host.video.recent_files.list_recent().map(func(e): return str(e.uri))
	)


func _on_menu_action(operation: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if operation.begins_with("queue_"):
		_queue_action(operation)
		return
	if operation == "load_subtitle":
		host.presentation_coordinator._show_library_menu()
		host.library_menu.subtitle_picker.open(
			host.video.local_uri,
			host.video.display_name,
			host.video.subtitle_tracks(),
			host.video.media.session_id
		)
		return
	if operation == "forget_subtitle":
		host.video.forget_external_subtitle()
		return
	match operation:
		"silent":
			host.video.continue_silently()
		"window", "draw_window":
			if operation == "window" and host.video.window.on():
				host.video.window.end()
			else:
				host.video.window.begin(host.video, operation == "draw_window")
				if host.video.window.drawing():
					host.player_menu.dismiss()
			host.presentation_coordinator._update_background()
		"globe":
			host.video.request_globe()
			host.player_menu.dismiss()
		"frame_back", "frame_forward":
			host.video.step_frame(-1 if operation == "frame_back" else 1)
		"add_bookmark":
			if not host.video.add_bookmark():
				host.player_menu.bookmarks.notify(I18n.t("Bookmark save failed"))
		"here_intro", "here_outro":
			if host.video.skip_range.take_here(operation.replace("here", "skip")):
				host.video.skip_range.commit()
				host.video.changed.emit()
		"skip_intro", "skip_outro":
			host.video.seek_absolute(
				(
					host.video.skip_range.start_ms()
					if operation == "skip_intro"
					else host.video.skip_range.end_ms()
				)
			)
		"back", "forward", "mute", "audio_next":
			_on_menu_action(
				{
					"back": "seek_back",
					"forward": "seek_forward",
					"mute": "toggle_mute",
					"audio_next": "audio"
				}[operation]
			)
		"subtitle_next":
			host.video.cycle_subtitle_track()
		"mirror_video", "mirror_immersive":
			host.settings_controller.playback_option("mirror_h", host.video.mirror_axes.x == 0)
		"chroma":
			host.video.change_view("chroma", not host.video.chroma.wanted())
		"loop":
			host.video.loop_enabled = not host.video.loop_enabled
			host.video.changed.emit()
		"open_file":
			host.presentation_coordinator._show_library_menu()
		"play":
			host.video.toggle_play()
		"clone_voice":
			if host.video.toggle_clone_voice():
				host.settings.set_value(
					"audio", "prefer_clone_voice", host.video.prefer_clone_voice
				)
				host.settings.save(host.settings_path)
		"seek_back", "seek_forward":
			host.video.seek_relative(host.seek_step * (-1000 if operation == "seek_back" else 1000))
		"previous_video":
			_navigate_video(-1)
		"next_video":
			_navigate_video(1)
		"stop":
			host.library_menu.server_browser.cancel_queue_part_lookup()
			host.grab.clear()
			host.trigger_taps.clear()
			host.stick_controls.suspend()
			host.video.close_video()
			host.presentation_coordinator._show_library_menu()
		"stereo":
			host.video.toggle_stereo()
		"eyes":
			host.video.toggle_eye_order()
		"projection":
			host.video.cycle_projection()
		"projection_0", "projection_1", "projection_2", "projection_3":
			host.video.set_projection(int(operation.right(1)))
		"stereo_2d":
			host.video.set_stereo_layout(0)
		"stereo_auto":
			host.video.enable_auto_stereo()
		"lock_mode":
			host.video.toggle_mode_lock()
		"stereo_sbs":
			host.video.set_stereo_layout(1)
		"stereo_tb":
			host.video.set_stereo_layout(2)
		"stereo_half_sbs":
			host.video.set_stereo_layout(3)
		"stereo_half_tb":
			host.video.set_stereo_layout(4)
		"fov_180", "fov_190", "fov_200", "fov_220":
			host.video.set_fisheye_fov(int(operation.right(3)))
		"recenter":
			host.input_source.recenter()
		"screen_curve":
			host.video.cycle_screen_curve()
			host.presentation_coordinator._save_screen()
		"calibration":
			host.video.play_calibration_clip()
		"audio":
			host.video.cycle_audio_track()
		"toggle_mute":
			if host.video.set_muted(not host.video.muted):
				host.settings.set_value("audio", "muted", host.video.muted)
				host.settings.set_value("audio", "volume", host.video.volume)
				host.settings.save(host.settings_path)
		"capabilities":
			host.request_capabilities()


func _on_menu_seek(position_ms: int) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.video.seek_absolute(position_ms)


func _on_player_setting(key: String, value: Variant) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if key in ["queue_shuffle", "queue_loop"]:
		if not value is bool:
			return
		host.playback_queue.configure(key, bool(value), host.video.queue_entry_uri())
		host.settings.set_value("playback", key, bool(value))
		host.settings.save(host.settings_path)
		return
	if host.settings_controller.playback_option(key, value):
		host.player_menu.refresh()
		return
	match key:
		"stereo_focus_mode", "stereo_focus":
			host.video.set_stereo_focus(key, value)
		"subtitle_below_screen":
			if host.video.set_subtitle_below_screen(bool(value)):
				host.settings.set_value("subtitles", "below_screen", bool(value))
				host.settings.save(host.settings_path)
		"dual_subtitles":
			host.video.dual_subtitles.set_enabled(bool(value))
		"subtitle_depth_mode", "subtitle_distance", "subtitle_position", "subtitle_direction", "subtitle_follow_view", "hdr_to_sdr":
			host.settings_controller._on_setting_changed(key, value)
		"viewing_eye":
			host.video.set_viewing_eye(int(value))
		"subtitle_size", "subtitle_flat_position", "subtitle_palette", "subtitle_transparency":
			host.settings_controller._on_playback_adjustment(key, value)
			host.settings_controller._save_playback_adjustments()
		"show_fps":
			host.settings_controller._on_setting_changed(key, value)
		"screen_curve":
			host.video.set_screen_curve(float(value))
			host.presentation_coordinator._save_screen()
			host.video.changed.emit()
		"audio_track":
			if host.video.select_audio_track(int(value)):
				host.settings.set_value(
					"audio", "prefer_clone_voice", host.video.prefer_clone_voice
				)
				host.settings.save(host.settings_path)


func _on_bookmark_request(operation: String, marker_id: String, scope: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if operation not in ["seek", "delete", "undo"]:
		return
	host.menu_touched_ms = Time.get_ticks_msec()
	var message: String = host.video.bookmark_action(operation, marker_id, scope)
	if not message.is_empty():
		host.player_menu.bookmarks.notify(I18n.t(message))
	else:
		host.player_menu.refresh_values()


func _audio_option_label(track: Dictionary) -> String:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return ""
	if track.get("external", false) and str(track.get("title", "")) == "Clone voice":
		return I18n.t("Dubbing")
	var title = str(track.get("title", "")).replace("\n", " ").replace("\r", " ").strip_edges()
	var language = str(track.get("language", "")).replace("_", "-").to_lower().split("-")[0]
	var names = {
		"en": "English",
		"eng": "English",
		"zh": "Chinese",
		"zho": "Chinese",
		"chi": "Chinese",
		"ja": "Japanese",
		"jpn": "Japanese",
		"fr": "French",
		"fra": "French",
		"fre": "French",
		"de": "German",
		"deu": "German",
		"ger": "German",
		"es": "Spanish",
		"spa": "Spanish",
		"ko": "Korean",
		"kor": "Korean",
		"ru": "Russian",
		"rus": "Russian"
	}
	var language_label = (
		I18n.t(str(names.get(language, language))) if language not in ["", "und"] else ""
	)
	if title.is_empty():
		title = I18n.t("Track %d") % int(track.get("id", 0))
	return title + (" · " + language_label if not language_label.is_empty() else "")


func _audio_track_name(details: Dictionary) -> String:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return ""
	var current = str(details.get("audio_track_id", ""))
	for track in details.get("audio_tracks", []):
		if track is Dictionary and str(track.get("id", "")) == current:
			return _audio_option_label(track)
	return current if not current.is_empty() else "Auto"


func _menu_error() -> String:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return ""
	var error: String = (
		host.video.picker_error
		if not host.video.picker_error.is_empty()
		else host.video.media.error
	)
	if error.is_empty():
		error = host.display.error_code
	match error:
		"PERMISSION_LOST", "LOCAL_DOCUMENT_PERMISSION_LOST":
			error = "File access lost. Select the video again (PERMISSION_LOST)."
		"MISSING", "LOCAL_DOCUMENT_MISSING":
			error = "Video no longer exists. Select another file (MISSING)."
		"TIMEOUT", "LOCAL_DOCUMENT_TIMEOUT":
			error = "File access timed out. Try opening again."
		"UNREADABLE":
			error = "Unable to read the video. Select another file."
	return I18n.t(preload("res://scripts/playback_errors.gd").summary(error))
