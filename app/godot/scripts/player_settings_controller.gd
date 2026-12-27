extends RefCounted
## Owns preference migration, persistence and setting dispatch.

var _host_ref: WeakRef
const Log := preload("res://scripts/diagnostic_log.gd")
const Geometry := preload("res://scripts/video_geometry.gd")
const Quality := preload("res://scripts/display_quality.gd")
const I18n := preload("res://scripts/i18n.gd")
const Background := preload("res://scripts/app_background.gd")
const PlatformMethods := preload("res://scripts/platform_methods.gd")

const Languages := preload("res://scripts/track_language.gd")
const Speed := preload("res://scripts/speed_hold.gd")
const Depth := preload("res://scripts/playback_menu_depth.gd")
const STYLE_FIELDS := [
	"subtitle_style",
	"subtitle_tint",
	"subtitle_eye",
	"subtitle_backdrop",
	"subtitle_pop_out",
	"subtitle_line"
]
var screen_lock := preload("res://scripts/screen_edit_lock.gd").new()
var space_guard := preload("res://scripts/space_lock_menu.gd").new()
var context := "video_flat"
var binding_hand := "right_hand"
var chord := false
var settings := ConfigFile.new()
var settings_path := "user://player_settings.cfg"


func _init(host: Node3D) -> void:
	_host_ref = weakref(host)


func load_preferences() -> void:
	var loaded := settings.load(settings_path)
	if loaded != OK:
		# Seed the fresh default now so any later settings save preserves it.
		settings.set_value(
			"controls", "pinch_hand", preload("res://scripts/hand_preferences.gd").DEFAULT
		)
	if preload("res://scripts/player_settings_migration.gd").apply(settings, loaded == OK):
		settings.save(settings_path)


func restore_playback() -> void:
	var host := _host_ref.get_ref() as Node3D
	var video: Node3D = host.video
	screen_lock = host.screen_layout.edit_lock
	screen_lock.settings = settings
	host.input_coordinator.controls.load_settings(settings)
	host.input_coordinator.immersive.alignment_hand = (
		host.input_coordinator.controls.bindings.alignment_hand()
	)
	host.input_coordinator.immersive.stereo_axis = settings.get_value(
		"controls", "alignment_axis", "stereo_horizontal"
	)
	video.window.restore(settings)
	video.network_cache_mib = clampi(
		settings.get_value("video", "network_cache_mib", 256), 64, 1024
	)
	video.space_lock.radius = settings.get_value("video", "lock_distance", 1.0)
	for key in STYLE_FIELDS:
		video.set(key, settings.get_value("subtitles", key, video.get(key)))
	_restore_detection(video)
	video.language_order = Languages.resolve(
		Languages.preferences(settings), I18n.choice, OS.get_locale()
	)


func _restore_detection(video: Node3D) -> void:
	for key in ["match_filename", "match_frames", "match_ratio"]:
		video._stereo_detection.set(
			key, settings.get_value("video", key, key != "match_ratio") == true
		)


func _restore_seek_settings() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.video.seek_mode = host.video.SeekPolicy.DEFAULT
	host.video.bookmark_seek_mode = host.video.SeekPolicy.GLOBAL


func _library_settings() -> Dictionary:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return {}
	var refresh_rates: Array = host.display.available_refresh_rates()
	return {
		"languages": Languages.preferences(settings),
		"network_cache_mib": host.video.network_cache_mib,
		"match_filename": host.video._stereo_detection.match_filename,
		"match_frames": host.video._stereo_detection.match_frames,
		"match_ratio": host.video._stereo_detection.match_ratio,
		"playback_menu_depth": Depth.load_mode(settings),
		"hold_speed": Speed.load_rate(settings),
		"context": context,
		"binding_hand": binding_hand,
		"chord": chord,
		"alignment_hand": host.input_coordinator.immersive.alignment_hand,
		"alignment_axis": host.input_coordinator.immersive.stereo_axis,
		"control_rows":
		(
			host.input_coordinator.controls.rows(context, binding_hand, chord)
			if host.library_menu and host.library_menu.tab == host.library_menu.CONTROLS_TAB
			else []
		),
		"external_rows":
		(
			host.input_coordinator.controls.external_rows()
			if host.library_menu and host.library_menu.tab == host.library_menu.CONTROLS_TAB
			else []
		),
		"capture_slot": host.input_coordinator.capture_slot,
		"seek_step": host.seek_step,
		"hdr_to_sdr": host.video.hdr_to_sdr,
		"subtitle_transparency": host.video.subtitle_transparency,
		"subtitle_depth_mode": host.video.subtitle_depth_mode,
		"subtitle_follow_view": host.video.subtitle_follow_view,
		"output_width": Quality.load_output_choice(host.settings),
		"show_fps": host.fps_overlay != null and host.fps_overlay.visible,
		"display_quality": host.display_quality,
		"eye_base": Quality.eye_buffer_base(host.display.xr),
		"low_end": host.low_end_gpu,
		"supersampling": host.video_layers.supersampling,
		"refresh_rate":
		host.display.closest_refresh_rate(refresh_rates, host.display.preferred_refresh_rate),
		"refresh_rates": refresh_rates,
		"match_video_rate": host.display.match_video_rate,
		"display_quality_pending":
		not is_equal_approx(
			host.display.render_scale, Quality.render_scale(host.display_quality, host.low_end_gpu)
		),
		"sharpness": Quality.load_sharpness(host.settings, host.low_end_gpu),
		"history": host.video.history_enabled,
		"pinch_hand": host.pinch_hand,
		"volume_controls_available": host.input_coordinator.volume_controls_available(),
		"volume_controls": host.input_coordinator.volume_controls,
		"diagnostic_previous":
		(
			PlatformMethods.supports(host.video.platform, "diagnostic_previous_available")
			and host.video.platform.diagnostic_previous_available()
		),
		"reuse_last_mode": host.video.reuse_last_mode,
		"browse_memory": bool(host.settings.get_value("library", "browse_memory", true)),
		"controls_opacity": float(host.settings.get_value("ui", "controls_opacity", 0.86)),
		"window_height": host.presentation_coordinator.window_height * 100.0,
		"reclining_mode": host.reclining_mode,
		"subtitle_distance": host.video.subtitle_distance,
		"subtitle_position": host.video.subtitle_position,
		"subtitle_direction": host.video.subtitle_direction,
		"background": host.background.choice if host.background else Background.DEFAULT_CHOICE,
		"background_yaw": host.background.yaw if host.background else 0.0,
		"background_brightness": host.background.brightness if host.background else 1.0,
		"background_loading": host.background.loading if host.background else false,
		"background_error": host.background.error if host.background else "",
		"version": str(ProjectSettings.get_setting("application/config/version", ""))
	}


func _on_setting_changed(key: String, value: Variant) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	var controls: RefCounted = host.input_coordinator.controls
	if (
		key.begins_with("binding/")
		or key.begins_with("external/")
		or (
			key
			in [
				"context",
				"binding_hand",
				"chord",
				"alignment_hand",
				"alignment_axis",
				"reset_controls"
			]
		)
	):
		if key.begins_with("binding/"):
			var binding := {
				"hand": binding_hand,
				"input": key.get_slice("/", 2),
				"modifiers": controls.bindings.MODIFIERS if chord else []
			}
			if not controls.choose(context, binding, str(value), true).get("ok", false):
				host.library_menu.status = "Unsupported binding"
		elif key.begins_with("external/"):
			var slot := key.trim_prefix("external/")
			host.input_coordinator.capture_slot = slot if value == "capture" else ""
			if value == "clear":
				controls.external.clear(slot)
		elif key == "alignment_hand":
			controls.bindings.set_swapped("video_immersive/grip", value == "left_hand")
			host.input_coordinator.immersive.alignment_hand = controls.bindings.alignment_hand()
		elif key == "alignment_axis":
			host.input_coordinator.immersive.stereo_axis = value
			settings.set_value("controls", key, value)
		elif key == "reset_controls":
			controls.reset()
			host.input_coordinator.immersive.alignment_hand = controls.bindings.alignment_hand()
			host.input_coordinator.immersive.stereo_axis = "stereo_horizontal"
			settings.set_value("controls", "alignment_axis", "stereo_horizontal")
			host.input_coordinator.capture_slot = ""
		else:
			set(key, value)
		controls.save(settings)
		settings.save(settings_path)
		host.library_menu.refresh()
		return
	if (
		key
		in [
			"match_filename",
			"match_frames",
			"match_ratio",
			"network_cache_mib",
			"hold_speed",
			"playback_menu_depth",
			Languages.AUDIO,
			Languages.AUDIO_SECOND,
			Languages.SUBTITLE,
			Languages.SUBTITLE_SECOND
		]
	):
		if (
			key
			in [
				Languages.AUDIO,
				Languages.AUDIO_SECOND,
				Languages.SUBTITLE,
				Languages.SUBTITLE_SECOND
			]
		):
			Languages.store(settings, key, value)
			host.video.language_order = Languages.resolve(
				Languages.preferences(settings), I18n.choice, OS.get_locale()
			)
		elif key == "playback_menu_depth":
			settings.set_value("ui", key, value)
			if host.player_menu.visible:
				host.presentation_coordinator._place_menu(host.player_menu)
		else:
			settings.set_value("video", key, value)
			_restore_detection(host.video)
			if key == "network_cache_mib":
				host.video.network_cache_mib = int(value)
				host.video.apply_network_cache()
		settings.save(settings_path)
		host.library_menu.refresh()
		return
	match key:
		"seek_step":
			host.seek_step = preload("res://scripts/playback_preferences.gd").seek_step(value)
			host.settings.set_value("controls", "seek_step", host.seek_step)
			host.settings.save(host.settings_path)
		"hdr_to_sdr":
			if not value is bool:
				return
			host.video.set_hdr_to_sdr(value)
			host.settings.set_value("video", "hdr_to_sdr", value)
			host.settings.save(host.settings_path)
		"subtitle_depth_mode":
			if not value is int or value not in [0, 1, 2]:
				return
			host.video.subtitle_depth_mode = value
			host.settings.set_value("subtitles", "depth_mode", value)
			host.settings.save(host.settings_path)
		"subtitle_follow_view":
			if not value is bool:
				return
			host.video.subtitle_follow_view = value
			host.video.subtitle_follow.reset()
			host.settings.set_value("subtitles", "follow_view", value)
			host.settings.save(host.settings_path)
		"subtitle_transparency":
			host.video.subtitle_transparency = (
				preload("res://scripts/playback_preferences.gd").transparency(value)
			)
			host.settings.set_value("subtitles", "transparency", host.video.subtitle_transparency)
			host.settings.save(host.settings_path)
		"window_height":
			if not (value is int or value is float) or not is_finite(float(value)):
				return
			host.presentation_coordinator.set_window_height(float(value) / 100.0)
			host.settings.set_value(
				"ui", "window_height", host.presentation_coordinator.window_height
			)
			host.settings.save(host.settings_path)
		"save_diagnostic_log":
			if (
				value is bool
				and value
				and PlatformMethods.supports(host.video.platform, "save_diagnostic_log")
			):
				host.video.platform.save_diagnostic_log()
			else:
				host.library_menu.status = "Diagnostic log could not be saved"
		"pinch_hand":
			if (
				not value is String
				or value not in preload("res://scripts/hand_preferences.gd").CHOICES
			):
				return
			host.pinch_hand = value
			controls.bindings.pinch_hand = value
			for hand in host.hand_pointers:
				host.hand_pointers[hand].update({}, 0)
				host.input_coordinator._cancel_pointer(hand)
			host.settings.set_value("controls", "pinch_hand", value)
			host.settings.save(host.settings_path)
		"volume_controls":
			if not value is bool or not host.input_coordinator.volume_controls_available():
				return
			host.input_coordinator.set_volume_controls(value)
			host.settings.set_value("controls", "volume_controls", value)
			host.settings.save(host.settings_path)
		"controls_opacity":
			_on_playback_adjustment(key, value)
		"browse_memory":
			host.library_menu.browse_memory.configure(bool(value), host.video.history_enabled)
			host.library_menu._browse_restore = {}
			host.settings.set_value("library", "browse_memory", bool(value))
			host.settings.save(host.settings_path)
		"library_list_view":
			host.settings.set_value("library", "list_view", bool(value))
			host.settings.save(host.settings_path)
		"reclining_mode":
			host.presentation_coordinator._set_reclining_mode(bool(value))
			host.settings.set_value("ui", "reclining_mode", host.reclining_mode)
			host.settings.save(host.settings_path)
		"file_editing":
			host.library_menu.file_actions.set_enabled(bool(value))
			host.settings.set_value("library", "file_editing", bool(value))
			host.settings.save(host.settings_path)
		"library_orders":
			host.settings.set_value("library", "orders", value)
			host.settings.save(host.settings_path)
		"match_video_rate":
			if not value is bool:
				return
			host.display.set_refresh_matching(value)
			host.settings.set_value("display", "match_video_rate", value)
			host.settings.save(host.settings_path)
			host.library_menu.refresh()
		"refresh_rate":
			if (
				not (value is int or value is float)
				or not host.display.set_refresh_preference(float(value))
			):
				return
			host.settings.set_value("display", "refresh_rate", host.display.preferred_refresh_rate)
			host.settings.save(host.settings_path)
			host.library_menu.refresh()
		"display_quality":
			host.display_quality = clampi(int(value), Quality.AUTO, Quality.SCALES.size() - 1)
			# Apply at next startup: live OpenXR resizing fails to free GLES3 targets on Quest.
			host.settings.set_value("video", "display_quality", host.display_quality)
			host.settings.save(host.settings_path)
		"supersampling":
			host.video_layers.supersampling = clampi(int(value), 0, 2)
			host.settings.set_value("video", "supersampling", host.video_layers.supersampling)
			host.settings.save(host.settings_path)
		"sharpness":
			host.video.sharpness = float(value)
			host.settings.set_value("video", "sharpness", host.video.sharpness)
			host.settings.save(host.settings_path)
		"background":
			if host.background.select(str(value)):
				_save_background()
		"background_yaw":
			if value is bool:
				host.background.rotate_sky()
			else:
				host.background.set_yaw(float(value))
			_save_background()
		"background_brightness":
			if value is bool:
				host.background.cycle_brightness()
			else:
				host.background.set_brightness(float(value))
			_save_background()
		"show_fps":
			if host.fps_overlay:
				host.fps_overlay.set_shown(bool(value))
			host.settings.set_value("ui", "show_fps", bool(value))
			host.settings.save(host.settings_path)
			if host.player_menu and host.player_menu.visible:
				host.player_menu.refresh()
		"output_width":
			host.video.output_width_choice = int(value)
			host.settings.set_value("video", "output_width", int(value))
			host.settings.save(host.settings_path)
			if host.platform_plugin:
				host.platform_plugin.set_mpv_output_width(
					Quality.output_width(
						Quality.load_output_choice(host.settings), host.low_end_gpu
					)
				)
		"reuse_last_mode":
			if not value is bool:
				return
			host.video.reuse_last_mode = value
			host.settings.set_value("video", "reuse_last_mode", value)
			host.capture_last_video_mode()
			host.settings.save(host.settings_path)
		"history":
			host.library_menu.remember_browse()
			host.library_menu.browse_memory.configure(
				host.library_menu.browse_memory.enabled, bool(value)
			)
			host.video.history_enabled = bool(value)
			host.settings.set_value("library", "history", bool(value))
			host.settings.save(host.settings_path)
		"clear_history":
			host.library_menu.browse_memory.clear()
			host.video.clear_history()
		"language":
			host.settings.set_value("ui", "language", str(value))
			host.settings.save(host.settings_path)
			I18n.use(str(value))
			host.video.language_order = Languages.resolve(
				Languages.preferences(settings), I18n.choice, OS.get_locale()
			)
			if PlatformMethods.supports(host.platform_plugin, "set_ui_language"):
				host.platform_plugin.set_ui_language(I18n.choice)
			for menu in [host.library_menu, host.player_menu]:
				if menu.visible:
					menu.refresh()
		"subtitle_distance":
			host.video.subtitle_distance = float(value)
			host.settings.set_value("subtitles", "distance", host.video.subtitle_distance)
			host.settings.save(host.settings_path)
		"subtitle_direction":
			host.video.subtitle_direction = int(value)
			host.settings.set_value("subtitles", "direction", host.video.subtitle_direction)
			host.settings.save(host.settings_path)
		"subtitle_position":
			host.video.subtitle_position = float(value)
			host.settings.set_value("subtitles", "elevation_degrees", host.video.subtitle_position)
			host.settings.save(host.settings_path)
	Log.record("setting_changed", {"key": key, "value": value})


func _on_mode_lock_changed(lock: Dictionary, media_kind: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.settings.set_value(media_kind, "mode_lock", lock)
	host.settings.save(host.settings_path)


func _save_background() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.settings.set_value("appearance", "background", host.background.choice)
	host.settings.set_value("appearance", "background_yaw", host.background.yaw)
	host.settings.set_value("appearance", "background_brightness", host.background.brightness)
	host.settings.save(host.settings_path)


func _on_playback_adjustment(key: String, value: Variant) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if key == "window_height":
		return  # Keep the slider stationary during its preview; commit on release.
	if key == "controls_opacity":
		host.video_menu.controls_opacity = clampf(float(value), 0, 1)
		host.settings.set_value("ui", "controls_opacity", host.video_menu.controls_opacity)
		host.settings.save(host.settings_path)
		if host.video_menu.visible:
			host.video_menu.refresh()
		return
	if blocked(key):
		return
	if (
		(
			key
			in [
				"gain_step",
				"quiet_boost",
				"view_zoom",
				"subtitle_pop_out",
				"skip_intro",
				"skip_outro",
				"lock_distance",
				"video_aspect_factor"
			]
		)
		or key.begins_with("crop_")
		or key.begins_with("chroma_")
	):
		playback_option(key, value, false)
		return
	if host.screen_layout.adjust(key, value):
		return
	if key in ["subtitle_delay_ms", "secondary_delay_ms", "audio_delay_ms"]:
		host.video.set_sync_delay(key, float(value))
		return
	if key == "stereo_focus":
		host.video.set_stereo_focus(key, value, false)
		return
	if key in ["stereo_horizontal", "stereo_vertical", "stereo_size"]:
		host.video.set_stereo_alignment(key, float(value))
		return
	elif key == "stereo_reset":
		host.video.reset_stereo_alignment()
		return
	elif key == "screen_distance":
		if host.video.geometry != Geometry.Geometry.FLAT or not is_finite(float(value)):
			return
		host.presentation_coordinator._push_screen(
			(
				clampf(float(value), host.video.DISTANCE_LIMITS.x, host.video.DISTANCE_LIMITS.y)
				- host.video.panel.global_position.distance_to(host.eye())
			)
		)
		return
	elif key == "screen_scale":
		if host.video.geometry != Geometry.Geometry.FLAT or not is_finite(float(value)):
			return
		host.video.set_screen_scale(float(value) / 100.0)
		return
	elif key == "flat_quarter_turn":
		host.video.rotate_flat_picture(int(value))
		return
	elif key == "screen_rotation":
		host.video.set_screen_rotation(float(value))
		return
	elif key == "playback_speed":
		if host.video.set_playback_speed(float(value)):
			host.settings.set_value("playback", "speed", host.video.playback_speed)
			host.settings.save(host.settings_path)
		return
	elif key == "volume":
		if (value is int or value is float) and is_finite(float(value)):
			host.video.set_volume(float(value))
		return
	elif key == "subtitle_encoding":
		host.video.set_subtitle_encoding(value)
		return
	elif key == "subtitle_transparency":
		host.video.subtitle_transparency = (
			preload("res://scripts/playback_preferences.gd").transparency(value)
		)
	elif key == "subtitle_palette":
		host.video.subtitle_palette = host.video.CaptionPalette.index(value)
		host.video.subtitle_style = ""
		settings.set_value("subtitles", "subtitle_style", "")
	elif key == "subtitle_size":
		if not is_finite(float(value)):
			return
		host.video.subtitle_size = clampf(float(value) / 100.0, 0.5, 2.0)
	elif key == "subtitle_flat_position":
		if not is_finite(float(value)):
			return
		host.video.subtitle_flat_position = clampf(float(value) / 100.0, 0.0, 1.0)
	elif key == "subtitle_distance":
		host.video.subtitle_distance = float(value)
	elif key == "subtitle_position":
		host.video.subtitle_position = float(value)
	elif key == "grade_default":
		host.video.default_color_grade = host.video.color_grade.snapshot()
		host.settings.set_value("video", "color_grade", host.video.default_color_grade)
		host.settings.save(host.settings_path)
		return
	elif key == "grade_clear_file":
		host.video.commit_color_grade(true)
		return
	elif key == "grade_preset":
		host.video.color_grade.select(str(value))
	elif key == "grade_reset":
		host.video.color_grade.reset_custom()
	elif key == "grade_reset_fields":
		if not value is Array or not host.video.color_grade.reset_fields(value):
			return
	else:
		if not host.video.ColorGrade.DEFAULTS.has(key):
			return
		host.video.color_grade.adjust(key, value)
	if key.begins_with("grade_") or host.video.ColorGrade.DEFAULTS.has(key):
		host.video.preview_color_grade()


func _save_playback_adjustments() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.video.commit_sync()
	host.video.commit_stereo_view()
	host.video.commit_stereo_focus()
	host.video.commit_color_grade()
	host.screen_layout.save()
	host.settings.set_value("audio", "volume", host.video.volume)
	host.settings.set_value("audio", "muted", host.video.muted)
	host.settings.set_value("subtitles", "transparency", host.video.subtitle_transparency)
	host.settings.set_value("subtitles", "palette", host.video.subtitle_palette)
	host.settings.set_value("subtitles", "size", host.video.subtitle_size)
	host.settings.set_value("subtitles", "flat_position", host.video.subtitle_flat_position)
	host.settings.set_value("subtitles", "distance", host.video.subtitle_distance)
	host.settings.set_value("subtitles", "elevation_degrees", host.video.subtitle_position)
	host.settings.set_value("subtitles", "direction", host.video.subtitle_direction)
	host.settings.save(host.settings_path)


func blocked(key: String) -> bool:
	var host := _host_ref.get_ref() as Node3D
	var edit_key := (
		"video_trim"
		if key.begins_with("crop_")
		else ("screen_rotation" if key == "flat_quarter_turn" else key)
	)
	return (
		screen_lock.guard(edit_key, "", host.video.geometry)
		or space_guard.blocked(host.video.view_mode(), key)
	)


func playback_option(key: String, value: Variant, commit := true) -> bool:
	var host := _host_ref.get_ref() as Node3D
	var video: Node3D = host.video
	if blocked(key):
		return true
	if key in STYLE_FIELDS:
		video.set(key, value)
		if key == "subtitle_tint":
			video._release_bitmap()
		if commit:
			settings.set_value("subtitles", key, value)
	elif key == "toolbar":
		host.player_menu.toolbar.restore(value)
		host.player_menu.toolbar.save(settings)
	elif key == "edit_locked":
		screen_lock.set_locked(value)
	elif key == "viewing_lock":
		host.input_coordinator.hand_lock.sync_context(video.media.session_id, true)
		host.input_coordinator.hand_lock.set_locked(value)
	elif key in ["skip_range", "skip_intro", "skip_outro"]:
		if key == "skip_range":
			video.skip_range.set_enabled(value)
		else:
			video.skip_range.set_length(key, value)
		if commit:
			video.skip_range.commit()
	elif key == "gain_step" or key == "quiet_boost":
		video.set_file_audio(
			int(value) if key == "gain_step" else video.gain_step,
			bool(value) if key == "quiet_boost" else video.quiet_boost,
			commit
		)
	elif key == "view_zoom":
		video.set_immersive_adjustment(key, value)
		if commit:
			video.commit_immersive_adjustments()
	elif video.change_view(key, value, commit):
		if key == "lock_distance" and commit:
			settings.set_value("video", key, video.space_lock.radius)
		else:
			return true
	else:
		return false
	if commit:
		settings.save(settings_path)
		video.changed.emit()
	return true
