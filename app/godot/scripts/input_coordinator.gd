extends RefCounted
## Owns controller/hand routing and drag state; the host supplies scene objects.

var _host_ref: WeakRef
var immersive := preload("res://scripts/immersive_adjustments.gd").new()
var immersive_grips := {}
const Log := preload("res://scripts/diagnostic_log.gd")
const HandPointer := preload("res://scripts/hand_pointer.gd")
const Geometry := preload("res://scripts/video_geometry.gd")
const LibraryMenu := preload("res://scripts/library_menu.gd")
const PlatformMethods := preload("res://scripts/platform_methods.gd")
const GAZE_POINTER := preload("res://scripts/input_source.gd").GAZE_POINTER

var controls := preload("res://scripts/controls_page.gd").new()
var hand_lock := preload("res://scripts/viewing_hand_lock.gd").new()
var mouse := preload("res://scripts/mouse_pointer.gd").new()
var xr_mouse := preload("res://scripts/xr_mouse.gd").new()
var capture_slot := ""
var head_aim := false
var _bridge: Object
var _axis_down := {}
var _claimed := {}
var volume_controls := false

var _grab := {}
var _library_grab := {}
var _two_hand := {}
var presence := preload("res://scripts/controller_presence.gd").new()
var _await_pinch_release := false


func _init(host: Node3D) -> void:
	_host_ref = weakref(host)


func poll_external() -> void:
	var host := _host_ref.get_ref() as Node3D
	var bridge: Object = host.video.platform
	if _bridge != bridge:
		if (
			is_instance_valid(_bridge)
			and _bridge.has_signal("external_input")
			and _bridge.is_connected("external_input", receive_external)
		):
			_bridge.disconnect("external_input", receive_external)
		_bridge = bridge
		if (
			bridge
			and bridge.has_signal("external_input")
			and not PlatformMethods.supports(bridge, "external_input_poll")
		):
			bridge.connect("external_input", receive_external)
	if PlatformMethods.supports(bridge, "external_input_poll"):
		for i in 64:
			var record: String = bridge.external_input_poll()
			if record.is_empty():
				break
			receive_external(record)
	var now := Time.get_ticks_msec()
	if host.video.speed_hold.active():
		host.video.speed_hold.tick(
			host.video, controls.bindings.down.get(host.video.speed_hold.hand, {}), now
		)
	hand_lock.sync_context(
		host.video.media.session_id, not host.library_menu.visible and not host.player_menu.visible
	)
	if volume_controls or not host.input_source.input_focused():
		return
	_dispatch_external(controls.external.expire_wheels(now))
	var head: Variant = host.presentation_coordinator._head_pose()
	if head == null:
		return
	xr_mouse.poll(
		XRServer.get_tracker(xr_mouse.TRACKER) as XRPositionalTracker,
		(
			host.xr_camera.get_parent_node_3d().global_basis
			if host.xr_camera.get_parent_node_3d()
			else Basis.IDENTITY
		),
		head,
		mouse,
		_probe_input
	)
	var rays := {}
	for hand in ["left_hand", "right_hand"]:
		var ray: Variant = host.input_source.ray(hand)
		if ray != null:
			rays[hand] = ray
	if not rays.is_empty():
		mouse.release()
	var fallback: bool = rays.is_empty() and (not host.display.preview or mouse.owning)
	if head_aim and not fallback:
		_cancel_pointer(GAZE_POINTER)
	head_aim = fallback
	if head_aim:
		rays[GAZE_POINTER] = host.input_source.ray(GAZE_POINTER)
		if host.input_source.active_menu():
			host.presentation_coordinator._update_menu_pointer(GAZE_POINTER)
	var window: RefCounted = host.video.window
	if window.on():
		if host.video.waiting_for_first_frame():
			return
		if not window.valid_for(host.video):
			window.end()
			host.presentation_coordinator._update_background()
		else:
			if rays.has(window.draw_hand):
				window.drag(rays[window.draw_hand][0], rays[window.draw_hand][1])
			window.draw_guide(host, rays, head.origin)


func receive_external(payload: String) -> void:
	var data: Variant = JSON.parse_string(payload)
	if data is Dictionary:
		var kind := str(data.get("kind", ""))
		if kind.begins_with("mouse") and not xr_mouse.accepts(kind, false):
			return
		_probe_input(data)


func _probe_input(data: Dictionary) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not host.input_source.input_focused() or volume_controls:
		return
	var head: Variant = host.presentation_coordinator._head_pose()
	if head == null:
		head = host.xr_camera.global_transform
	var source := "android:%d" % int(data.get("keycode", -1)) if data.get("kind") == "key" else ""
	if data.get("kind") == "mouse" and int(data.get("buttons", 0)) > 0:
		source = "mouse:%d" % int(data.buttons)
	if not source.is_empty() and _capture_source(source):
		return
	_dispatch_external(controls.external.probe(data, mouse, head, Time.get_ticks_msec()), source)


func _capture_source(source: String) -> bool:
	var host := _host_ref.get_ref() as Node3D
	if (
		capture_slot.is_empty()
		or not host.library_menu.visible
		or host.library_menu.tab != host.library_menu.CONTROLS_TAB
	):
		capture_slot = ""
		return false
	if controls.external.assign(capture_slot, source):
		controls.save(host.settings)
		host.settings.save(host.settings_path)
		capture_slot = ""
		host.library_menu.refresh()
	return true


func _dispatch_external(changes: Array, source := "") -> void:
	var host := _host_ref.get_ref() as Node3D
	for change in changes:
		var hand: String = change.slot.get_slice("/", 0)
		var input: String = change.slot.get_slice("/", 1)
		if input.begins_with("stick_"):
			continue
		var media_action := controls.external.media_action(source)
		if not media_action.is_empty():
			if (
				change.pressed
				and (
					media_action in ["play", "stop"]
					or (media_action == "pause") == host.video.requested_play
				)
			):
				host._on_menu_action("stop" if media_action == "stop" else "play")
			continue
		if input in ["trigger_click", "grip_click"] and (mouse.owning or head_aim):
			hand = GAZE_POINTER
			head_aim = true
		if change.pressed:
			if not _bound_press(hand, input):
				_on_pointer_button(input, hand)
		elif not _bound_release(hand, input):
			_on_pointer_release(input, hand)


func _bound_release(hand: String, input: String) -> bool:
	controls.bindings.release(hand, input)
	var host := _host_ref.get_ref() as Node3D
	if host.video and host.video.get("speed_hold"):
		host.video.speed_hold.tick(
			host.video,
			controls.bindings.down.get(host.video.speed_hold.hand, {}),
			Time.get_ticks_msec()
		)
	return _claimed.erase(hand + "/" + input)


func _bound_press(hand: String, input: String) -> bool:
	var host := _host_ref.get_ref() as Node3D
	var bindings := controls.bindings
	if (
		hand not in bindings.HANDS
		or not host.video
		or host.video.local_uri.is_empty()
		or host.input_source.active_menu()
	):
		return false
	bindings.press(hand, input)
	var context := "video_flat" if host.video.geometry == 0 else "video_immersive"
	var id := bindings.resolve(hand, input, context)
	if id == "move_video" or (not id.is_empty() and not bindings.overrides.has(id)):
		return false
	if id.is_empty():
		for entry in bindings.definitions():
			if (
				bindings.overrides.has(entry.id)
				and bindings.applies(entry.scope, context)
				and bindings.bind(hand, input) in entry.defaults
			):
				_claimed[hand + "/" + input] = true
				return true
		return false
	_claimed[hand + "/" + input] = true
	run_binding(id, hand)
	return true


func run_binding(id: String, hand: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	var video: Node3D = host.video
	var direction := (
		-1
		if (
			id.ends_with("_down")
			or id.ends_with("_out")
			or id.ends_with("_previous")
			or id.ends_with("_left")
		)
		else 1
	)
	match id:
		"speed_hold":
			var now := Time.get_ticks_msec()
			if not video.speed_hold.active():
				var held: Array = video.speed_hold.held_inputs(
					controls.bindings.bindings(id), hand, controls.bindings.down[hand]
				)
				video.speed_hold.begin(
					video, hand, held, video.speed_hold.load_rate(host.settings), now
				)
			video.speed_hold.refresh(hand, now)
		"back10", "back20", "forward10", "forward20":
			video.seek_relative(host.seek_step * (-1000 if id.begins_with("back") else 1000))
		"volume_up", "volume_down":
			video.set_volume(video.volume + direction * 5)
			host._save_playback_adjustments()
		"file_volume_up", "file_volume_down":
			video.set_file_audio(video.gain_step + direction, video.quiet_boost)
		"stereo_size_up", "stereo_size_down":
			video.set_stereo_alignment("stereo_size", video.stereo_size + direction)
			video.commit_stereo_view()
		"zoom_in", "zoom_out":
			video.zoom_view(direction * 0.05)
			video.commit_immersive_adjustments()
		"flat_zoom_in", "flat_zoom_out":
			if not host.settings_controller.blocked("screen_scale"):
				video.set_screen_scale(video.screen_scale * exp(direction * 0.05))
				host.presentation_coordinator._save_screen()
		"library_video":
			host.presentation_coordinator._show_library_menu()
		"reset_video":
			host.presentation_coordinator._reset_picture()
		"projection_video":
			video.cycle_projection()
		"subtitles":
			host.presentation_coordinator._show_player_menu()
			host.player_menu._toggle_popup("subtitles")
		"turn_180_video":
			video.turn_view(PI, 0)
		"recenter_head":
			host.input_source.recenter()
		"follow_video":
			host.presentation_coordinator._on_session_control("follow")
		"grade_next", "grade_previous":
			var presets: Array = video.ColorGrade.PRESETS
			video.color_grade.select(
				presets[posmod(presets.find(video.color_grade.preset) + direction, presets.size())]
			)
			video.preview_color_grade()
			video.commit_color_grade()
		"rotate_left", "rotate_right":
			host._on_playback_adjustment("flat_quarter_turn", direction)
		_:
			host._on_menu_action(id)


func _bound_axis(hand: String, axis: Vector2) -> bool:
	var host := _host_ref.get_ref() as Node3D
	if (
		not host.video
		or not host.video.get("speed_hold")
		or host.video.local_uri.is_empty()
		or host.input_source.active_menu()
	):
		return false
	var bindings := controls.bindings
	var both: bool = (
		bindings.down[hand].has("grip_click") and bindings.down[hand].has("trigger_click")
	)
	var pushed: bool = host.video.speed_hold.pushed(hand, axis, both)
	if axis.length() < 0.45:
		_axis_down.erase(hand)
		return false
	var input := (
		("stick_up" if axis.y > 0 else "stick_down")
		if absf(axis.y) > absf(axis.x)
		else ("stick_right" if axis.x > 0 else "stick_left")
	)
	var context := "video_flat" if host.video.geometry == 0 else "video_immersive"
	var id := bindings.resolve(hand, input, context)
	if id == "speed_hold":
		if bindings.overrides.has(id) or pushed:
			run_binding(id, hand)
			return true
	elif not id.is_empty() and bindings.overrides.has(id):
		if _axis_down.get(hand) != input:
			run_binding(id, hand)
			_axis_down[hand] = input
		return true
	elif id.is_empty():
		for entry in bindings.definitions():
			if (
				bindings.overrides.has(entry.id)
				and bindings.applies(entry.scope, context)
				and bindings.bind(hand, input) in entry.defaults
			):
				return true
	return false


## Desktop and the explicit 2D diagnostic entry share the real 3D menu path.
## Pointer release/capture ownership stays the same as controller interaction.
func _preview_menu_input(event: InputEvent) -> bool:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host) or not host.display.preview or not event is InputEventMouse:
		return false
	var menu: Node3D = host.input_source.active_menu()
	for candidate in [host.library_menu, host.player_menu]:
		if (
			is_instance_valid(candidate)
			and candidate.visible
			and candidate.has_method("has_pointer_capture")
			and candidate.has_pointer_capture()
		):
			menu = candidate
			break
	if not menu or not is_instance_valid(host.xr_camera):
		return false
	var origin: Vector3 = host.xr_camera.project_ray_origin(event.position)
	var direction: Vector3 = host.xr_camera.project_ray_normal(event.position)
	if (
		menu == host.library_menu
		and host.player_menu
		and host.player_menu.visible
		and not menu.has_pointer_capture()
	):
		var controls: Dictionary = host.player_menu.ray_hit(origin, direction)
		if controls.is_empty():
			controls = host.player_menu.ray_panel_hit(origin, direction)
		var library: Dictionary = menu.ray_panel_hit(origin, direction)
		if (
			not controls.is_empty()
			and (library.is_empty() or float(controls.distance) < float(library.distance))
		):
			menu = host.player_menu
	for other in [host.library_menu, host.player_menu]:
		if is_instance_valid(other) and other != menu:
			other.update_pointer("desktop", origin, direction, false)
	if event is InputEventMouseMotion:
		menu.update_pointer("desktop", origin, direction, true)
	elif event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
		host.menu_touched_ms = Time.get_ticks_msec()
		if event.pressed:
			menu.press_pointer("desktop", origin, direction, true)
		else:
			menu.release_pointer("desktop", origin, direction, true)
	elif (
		event is InputEventMouseButton
		and event.pressed
		and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]
		and menu.has_method("stick_scroll")
	):
		menu.stick_scroll(1.0 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1.0, 0.12)
	else:
		return false
	host.get_viewport().set_input_as_handled()
	return true


func _unhandled_input(event: InputEvent) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if event is InputEventJoypadButton or event is InputEventJoypadMotion:
		if not _capture_source(controls.external.capture_source(event)):
			_dispatch_external(controls.external.feed(event))
		return
	if _preview_menu_input(event):
		return
	if host.input_source.active_menu() or not host.video or host.viewer().local_uri.is_empty():
		return
	if event is InputEventMouseMotion and event.button_mask & MOUSE_BUTTON_MASK_LEFT:
		host.presentation_coordinator._turn_picture(
			-event.relative.x * host.MOUSE_TURN, -event.relative.y * host.MOUSE_TURN
		)
	elif (
		event is InputEventMouseButton
		and event.pressed
		and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]
	):
		var forward = 1.0 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1.0
		if host.viewer().geometry != Geometry.Geometry.FLAT:
			host.viewer().zoom_view(0.05 * forward)
		else:
			host.presentation_coordinator._push_screen(0.1 * forward)
			host.presentation_coordinator._save_screen()


func volume_controls_available() -> bool:
	var host := _host_ref.get_ref() as Node3D
	return (
		is_instance_valid(host)
		and not host.display.preview
		and PlatformMethods.supports(host.platform_plugin, "set_volume_key_override")
	)


func set_volume_controls(enabled: bool) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host) or enabled == volume_controls:
		return
	volume_controls = enabled
	_sync_volume_key_override(host)
	if enabled:
		immersive_grips.clear()
		immersive.suspend()
		immersive.clear_feedback()
		_suspend_playback_sticks(host)
		_cancel_tracked_input(host)
		if host.input_visuals:
			host.input_visuals.update_visibility(false)
	else:
		_cancel_pointer(GAZE_POINTER)


func _sync_volume_key_override(host: Node3D) -> void:
	if volume_controls_available():
		host.platform_plugin.set_volume_key_override(
			volume_controls and host.input_source.input_focused()
		)


func _volume_key_input(host: Node3D, event: InputEventKey) -> bool:
	if not volume_controls or not host.input_source.input_focused():
		return false
	var key := event.physical_keycode if event.physical_keycode != KEY_NONE else event.keycode
	if key != KEY_VOLUMEUP and key != KEY_VOLUMEDOWN:
		return false
	if not event.pressed or not event.echo:
		var menu: Node3D = host.input_source.active_menu()
		if key == KEY_VOLUMEDOWN:
			if event.pressed:
				_cancel_pointer(GAZE_POINTER)
				if menu:
					menu.back()
		elif event.pressed:
			if host.input_source.ray(GAZE_POINTER) != null:
				if menu:
					host.presentation_coordinator._update_menu_pointer(GAZE_POINTER, true)
				elif host.viewer().local_uri.is_empty():
					host.presentation_coordinator._show_library_menu()
				else:
					host.presentation_coordinator._show_player_menu()
		else:
			_on_pointer_release("trigger_click", GAZE_POINTER)
	host.get_viewport().set_input_as_handled()
	return true


func _unhandled_key_input(event: InputEvent) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if event is InputEventKey and _volume_key_input(host, event):
		return
	if event is InputEventKey and not event.echo:
		var source := "key:%d" % controls.external.key_code(event)
		if event.pressed and _capture_source(source):
			return
		if (
			not (host.display.preview and host.input_source.active_menu())
			and not (OS.get_name() == "Android" and event.keycode == KEY_MEDIAPLAY)
		):
			var changes := controls.external.feed(event)
			if not changes.is_empty():
				_dispatch_external(changes, source)
				return
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_TAB:
			host.presentation_coordinator._toggle_player_menu()
			return
		var menu = host.input_source.active_menu()
		if menu:
			if OS.get_name() == "Android":
				return
			if event.keycode == KEY_ESCAPE:
				if menu.get("allow_user_dismiss") != false:
					menu.dismiss()
			elif menu == host.library_menu:
				match event.keycode:
					KEY_UP:
						host.library_menu.move_focus(-1)
					KEY_DOWN:
						host.library_menu.move_focus(1)
					KEY_ENTER:
						host.library_menu.activate_desktop()
			return
		match event.keycode:
			KEY_T:
				host.presentation_coordinator._toggle_display()
			KEY_R:
				host.input_source.recenter()
			KEY_D:
				host.request_capabilities()
			KEY_O:
				host.presentation_coordinator._show_library_menu()
			KEY_SPACE:
				host.video.toggle_play()
			KEY_S:
				host.video.toggle_stereo()
			KEY_P:
				host.video.cycle_projection()
			KEY_LEFT:
				host.video.seek_relative(-host.seek_step * 1000)
			KEY_RIGHT:
				host.video.seek_relative(host.seek_step * 1000)
			KEY_H:
				host.video.cycle_audio_track()
			KEY_C:
				host.video.cycle_subtitle_track()
			KEY_E:
				host.video.toggle_eye_order()
			KEY_V:
				host.video.play_calibration_clip()


func _on_controller_release(action: String, hand: String = "") -> void:
	if _bound_release(hand, action):
		return
	if action == "grip_click":
		immersive_grips.erase(hand)
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if (
		action == "grip_click"
		and host.video
		and host.video.has_method("commit_immersive_adjustments")
	):
		host.video.commit_immersive_adjustments()
	presence.touch(hand)
	if not host.input_source.controller_allowed(hand):
		return
	if host.input_visuals:
		host.input_visuals.controller_activity(hand)
	_on_pointer_release(action, hand)


func _on_pointer_release(action: String, hand: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if (
		action == "trigger_click"
		and host.video
		and host.video.get("window")
		and host.video.window.release(hand, host.presentation_coordinator._head_pose())
	):
		host.video.window.save(host.settings)
		host.settings.save(host.settings_path)
		host.video.window.draw_guide(host, {})
		host.video.changed.emit()
		return
	if action == "grip_click" and _library_grab.get("hand", "") == hand:
		if _library_grab.get("moved", false):
			host.settings.set_value("ui", "library_distance", host.library_distance)
			host.settings.save(host.settings_path)
		_library_grab.clear()
		return
	if action in ["trigger_click", "grip_click"] and host.input_source.ray(hand) == null:
		_cancel_pointer(hand)
		return
	if action == "trigger_click" and host.trigger_taps.has(hand):
		var tap: Dictionary = host.trigger_taps[hand]
		host.trigger_taps.erase(hand)
		if tap.uri == host.viewer().local_uri:
			if host.input_source.active_menu() or host.picture_pinch_allowed(hand):
				host.presentation_coordinator._toggle_player_menu()
		return
	if (
		not _grab.is_empty()
		and _grab.hand == hand
		and action == _grab.get("action", "trigger_click")
	):
		var grab = _grab
		if host.picture_center_guide:
			host.picture_center_guide.release(hand)
		_grab = {}
		host.viewer().set_corner_hover(-1)
		if grab.moved and host.viewer().geometry == Geometry.Geometry.FLAT:
			host.presentation_coordinator._save_screen()
		if action == "trigger_click" and not grab.moved:
			if host.player_menu.visible:
				host.player_menu.dismiss()
			elif not grab.get("hid_menu", false) and host.picture_pinch_allowed(hand):
				host.presentation_coordinator._show_player_menu()
		return
	var menu = host.input_source.active_menu()
	if host.player_menu and host.player_menu.visible and host.player_menu.has_pointer_capture():
		menu = host.player_menu
	if action != "trigger_click" or not menu or not menu.has_method("release_pointer"):
		return
	var ray: Variant = host.input_source.ray(hand)
	menu.release_pointer(
		hand,
		ray[0] if ray != null else Vector3.ZERO,
		ray[1] if ray != null else Vector3.ZERO,
		ray != null
	)


func _on_controller_button(action: String, hand: String = "") -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	presence.touch(hand)
	if not host.input_source.controller_allowed(hand):
		return
	if host.input_visuals:
		host.input_visuals.controller_activity(hand)
	if _bound_press(hand, action):
		return
	if action == "grip_click":
		immersive_grips[hand] = true
	_on_pointer_button(action, hand)


func _on_pointer_button(action: String, hand: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if host.video and host.video.get("globe") and host.video.globe.active():
		if action == "trigger_click":
			host.presentation_coordinator._update_menu_pointer(hand, true)
		elif action in ["by_button", "menu_button"]:
			host.video.globe.request_exit()
		return
	if host.video and host.video.get("window") and host.video.window.drawing():
		var draw_ray: Variant = host.input_source.ray(hand)
		if action == "trigger_click" and draw_ray != null:
			host.video.window.press(hand, draw_ray[0], draw_ray[1])
		elif action in ["by_button", "menu_button"]:
			host.video.window.cancel_draw()
			host.presentation_coordinator._update_background()
		return
	if (
		action == "trigger_click"
		and not host.picture_pinch_allowed(hand)
		and not host.input_source.active_menu()
	):
		return
	if action == "menu_button":
		host.presentation_coordinator._toggle_player_menu()
		return
	var menu = host.input_source.active_menu()
	if action == "grip_click":
		if menu == host.library_menu and menu is LibraryMenu:
			_begin_library_grab(hand)
			return
		if (
			not host.viewer().local_uri.is_empty()
			and host.input_source.ray(hand) != null
			and (
				menu == null
				or (
					menu == host.player_menu
					and (not menu.has_pointer_capture())
					and (
						host.viewer().geometry == Geometry.Geometry.FLAT
						or menu.allows_playback_sticks()
					)
				)
			)
		):
			host.trigger_taps.clear()
			if menu == host.player_menu:
				menu.dismiss()
			_begin_grab(hand, "grip_click")
		return
	if (
		action == "trigger_click"
		and (not _library_grab.is_empty() or _grab.get("action", "") == "grip_click")
	):
		return
	if menu:
		match action:
			"trigger_click":
				# An outside trigger tap dismisses controls without moving the picture.
				if (
					not host.presentation_coordinator._update_menu_pointer(hand, true)
					and menu == host.player_menu
				):
					var ray: Variant = host.input_source.ray(hand)
					# A slider owned by the other hand rejects this press; it is not a screen drag.
					if (
						ray != null
						and menu.ray_hit(ray[0], ray[1]).is_empty()
						and menu.ray_panel_hit(ray[0], ray[1]).is_empty()
					):
						_begin_picture_press(hand)
			"by_button":
				if menu.get("allow_user_dismiss") != false:
					menu.dismiss()
		return
	match action:
		"trigger_click":
			if host.viewer().local_uri.is_empty():
				host.presentation_coordinator._show_library_menu()
			else:
				_begin_picture_press(hand)
		"ax_button":
			host.presentation_coordinator._show_library_menu()
		"primary_click":
			if hand == "left_hand":
				host.video.cycle_projection()
			else:
				host.presentation_coordinator._reset_picture()


func _process_sticks(left: Vector2, right: Vector2, delta: float) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if volume_controls:
		var active: Node3D = host.input_source.active_menu()
		if active:
			host.presentation_coordinator._update_menu_pointer(GAZE_POINTER)
			_update_controls_visibility(active)
		return
	if host.input_visuals and host.input_source.input_focused():
		if left.length() >= 0.3:
			host.input_visuals.controller_activity("left_hand")
		if right.length() >= 0.3:
			host.input_visuals.controller_activity("right_hand")
	if host.input_source.input_focused():
		left = (left + controls.external.stick("left_hand")).limit_length()
		right = (right + controls.external.stick("right_hand")).limit_length()
		if _bound_axis("left_hand", left):
			left = Vector2.ZERO
		if _bound_axis("right_hand", right):
			right = Vector2.ZERO
	if _process_immersive(left, right, delta):
		return
	if not _library_grab.is_empty():
		_update_library_grab_stick(left, right, delta)
		host.presentation_coordinator._update_menu_pointer("left_hand")
		host.presentation_coordinator._update_menu_pointer("right_hand")
		_suspend_playback_sticks(host)
		return
	if _grab.get("action", "") == "grip_click":
		_suspend_playback_sticks(host)
		return
	var menu = host.input_source.active_menu()
	if menu:
		host.presentation_coordinator._update_menu_pointer("left_hand")
		host.presentation_coordinator._update_menu_pointer("right_hand")
	if not host.input_source.input_focused():
		_suspend_playback_sticks(host)
		return
	if menu and (menu != host.player_menu or not host.player_menu.allows_playback_sticks()):
		_suspend_playback_sticks(host)
		# Either stick scrolls a list, never selects or controls playback at the same time.
		if (
			menu.has_method("stick_scroll")
			and (menu != host.player_menu or not host.player_menu.has_pointer_capture())
		):
			menu.stick_scroll(left.y if absf(left.y) > absf(right.y) else right.y, delta)
		_update_controls_visibility(menu)
		return
	var scrub := false
	var busy := false
	if host.video:
		if not host.stick_controls.seek_hand.is_empty() and not host.video.stick_scrubbing:
			host.stick_controls.suspend()
		scrub = _grab.is_empty() and host.video.stick_scrub_available()
		busy = host.video.control.pending or host.video.control.in_flight > 0
	var actions = host.stick_controls.poll(
		left,
		right,
		host.video != null and (host.viewer().geometry != Geometry.Geometry.FLAT),
		delta,
		scrub,
		busy
	)
	if host.video:
		host.video.set_stick_scrubbing(not host.stick_controls.seek_hand.is_empty())
	if not _grab.is_empty():
		# Holding the picture: only zoom; other stick shortcuts wait for the stick to recenter.
		actions = actions.filter(func(action): return action.operation == "zoom")
	_apply_stick_actions(actions, delta)
	if menu == host.player_menu and menu != null:
		if not actions.is_empty():
			host.menu_touched_ms = Time.get_ticks_msec()
			host.player_menu.refresh_values()
		_update_controls_visibility(menu)


func _process_immersive(left: Vector2, right: Vector2, delta: float) -> bool:
	var host := _host_ref.get_ref() as Node3D
	if (
		not is_instance_valid(host)
		or not host.video
		or host.video.geometry == Geometry.Geometry.FLAT
		or host.video.local_uri.is_empty()
	):
		immersive.suspend()
		immersive.clear_feedback()
		return false
	var menu: Node3D = host.input_source.active_menu()
	if (
		not host.input_source.input_focused()
		or not _library_grab.is_empty()
		or (menu and (menu != host.player_menu or not menu.allows_playback_sticks()))
		or (not _grab.is_empty() and _grab.get("action") != "grip_click")
	):
		immersive.suspend()
		immersive.clear_feedback()
		if not host.input_source.input_focused():
			immersive_grips.clear()
		return false
	var held := false
	var changed := false
	for hand in ["left_hand", "right_hand"]:
		var pressed: bool = (
			immersive_grips.get(hand, false)
			and host.input_source.controller_allowed(hand)
			and host.input_source.ray(hand) != null
		)
		held = held or pressed
		var axis: Vector2 = left if hand == "left_hand" else right
		var action: Dictionary = immersive.poll(hand, axis, pressed)
		if action.is_empty():
			continue
		var key: String = action.key
		if host.settings_controller.space_guard.blocked(host.video.view_mode(), key, hand):
			immersive.show_feedback(
				key, float(host.video.get(key)), host.video.local_uri, Time.get_ticks_msec(), true
			)
			continue
		if key in ["stereo_horizontal", "stereo_size"]:
			var size_axis := key == "stereo_size"
			if is_nan(immersive.alignment_value):
				immersive.alignment_value = host.video.get(key)
			immersive.alignment_value = clampf(
				(
					immersive.alignment_value
					+ (
						float(action.amount)
						* (immersive.SIZE_SPEED if size_axis else immersive.ALIGNMENT_SPEED)
						* minf(delta, 0.1)
					)
				),
				-50 if size_axis else -10,
				50 if size_axis else 10
			)
			changed = host.video.set_stereo_alignment(key, immersive.alignment_value) or changed
		else:
			changed = (
				host.video.set_immersive_adjustment(
					key,
					(
						float(host.video.get(key))
						+ float(action.amount) * immersive.MOVE_SPEED * minf(delta, 0.1)
					)
				)
				or changed
			)
		if changed:
			immersive.show_feedback(key, float(host.video.get(key)), host.video.local_uri)
	if _two_hand.is_empty() and left.length() < 0.3 and right.length() < 0.3:
		host.video.commit_immersive_adjustments()
	if held:
		_suspend_playback_sticks(host)
	return held


func _suspend_playback_sticks(host: Node3D) -> void:
	host.stick_controls.suspend()
	if host.video:
		host.video.set_stick_scrubbing(false)


func _update_controls_visibility(menu: Node3D) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if menu != host.player_menu or menu == null or not menu.visible:
		return
	var now = Time.get_ticks_msec()
	if (
		menu.has_pointer_capture()
		or menu._hover.values().any(func(target): return int(target) != menu.NONE)
	):
		host.menu_touched_ms = now
		return
	# Keep popups, sliders and pending seeks visible; use media state, not the seek queue's state.
	if (
		menu.section != 0
		or menu._mode_open
		or not menu._quick_open.is_empty()
		or not menu._adjustment.is_empty()
	):
		return
	if (
		not menu.choices.opened.is_empty()
		or menu._subtitle_open
		or menu.bookmarks.opened
		or not host.video.requested_play
		or host.video.media.state != "playing"
		or host.video.control.pending
		or host.video.control.in_flight > 0
	):
		return
	if now - host.menu_touched_ms > host.CONTROLS_HIDE_MS:
		menu.dismiss()


func _stick(controller: XRController3D) -> Vector2:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return Vector2.ZERO
	return (
		controller.get_vector2("primary")
		if (
			controller
			and controller.get_is_active()
			and host.input_source.controller_allowed(str(controller.tracker))
		)
		else Vector2.ZERO
	)


func _hand_tracker(hand: String) -> XRHandTracker:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return null
	return (
		XRServer.get_tracker("/user/hand_tracker/" + ("left" if hand == "left_hand" else "right"))
		as XRHandTracker
	)


func _hand_action_tracker(hand: String) -> XRPositionalTracker:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return null
	return XRServer.get_tracker(hand) as XRPositionalTracker


func _meta_aim_tracker(hand: String) -> XRPositionalTracker:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return null
	return (
		XRServer.get_tracker("/user/fbhandaim/" + ("left" if hand == "left_hand" else "right"))
		as XRPositionalTracker
	)


func _update_hand_input(delta: float) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if volume_controls:
		return
	if host.input_visuals:
		host.input_visuals.update_visibility(
			host.input_source.input_focused() and host.input_source.head_tracked(),
			delta,
			host.video != null and not host.video.local_uri.is_empty(),
			(
				host.input_source.active_menu() != null
				or not _grab.is_empty()
				or not _library_grab.is_empty()
				or not host.trigger_taps.is_empty()
			)
		)
	var inputs = {}
	for hand in host.hand_pointers:
		presence.update(hand, delta)
	for hand in host.hand_pointers:
		var sample = {}
		if host.input_source.input_focused():
			var tracker = _hand_tracker(hand)
			if presence.blocks_hand_route(hand):
				sample = {}
			elif presence.suppresses_gestures(hand) or host.input_source.holding_controller(hand):
				var ray: Variant = host.input_source.controller_ray(hand)
				if ray != null:
					sample = {"source": "controller", "ray": ray}
			elif (
				HandPointer.is_optical(tracker)
				and host.xr_camera
				and host.xr_origin
				and host.input_source.head_tracked()
			):
				sample = HandPointer.sample(
					tracker,
					hand,
					host.xr_camera.global_transform,
					host.xr_origin.global_transform * XRServer.get_reference_frame(),
					XRServer.world_scale,
					_meta_aim_tracker(hand),
					_hand_action_tracker(hand),
					host.hand_pointers[hand].runtime_trusted
				)
			elif HandPointer.is_hand_profile(_hand_action_tracker(hand)):
				# Action aim/select is independent of the optional hand-joint stream.
				# Runtimes may also expose controllers through a hand interaction profile.
				if host.xr_origin:
					sample = HandPointer.runtime_sample(
						_hand_action_tracker(hand),
						host.xr_origin.global_transform * XRServer.get_reference_frame(),
						XRServer.world_scale,
						false
					)
			elif not HandPointer.is_optical(tracker):
				var ray: Variant = host.input_source.controller_ray(hand)
				if ray != null:
					sample = {"source": "controller", "ray": ray}
		var event: Dictionary = host.hand_pointers[hand].update(sample, delta)
		if event.cancelled:
			_cancel_pointer(hand)
		if event.menu and hand == "left_hand":
			_on_pointer_button("menu_button", hand)
		var pointer: RefCounted = host.hand_pointers[hand]
		inputs[hand] = event.merged(
			{"source": pointer.source, "tracked": pointer.ray != null, "down": pointer.down}
		)
		if host.hand_marks.has(hand):
			var mark: MeshInstance3D = host.hand_marks[hand]
			mark.visible = (
				pointer.source == "hand"
				and pointer.ray != null
				and not host.input_source.active_menu()
			)
			if mark.visible:
				mark.global_position = pointer.ray[0]
				mark.scale = Vector3.ONE * XRServer.world_scale * (0.65 if pointer.down else 1.0)
	_dispatch_hand_input(inputs, delta)


func _dispatch_hand_input(inputs: Dictionary, _delta: float = 1.0 / 72.0) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if volume_controls:
		return
	for hand in inputs.keys():
		if hand_lock.consume(
			hand,
			hand_lock.Source.BARE,
			inputs[hand].get("down", inputs[hand].get("pressed", false))
		):
			inputs = inputs.duplicate()
			inputs.erase(hand)
	if (
		(not host.video or not host.settings_controller.screen_lock.locked(host.video.geometry))
		and _handle_two_hand(host, inputs)
	):
		return
	for hand in inputs:
		if inputs[hand].get("pressed", false):
			_on_pointer_button("trigger_click", hand)
		if inputs[hand].get("released", false):
			_on_pointer_release("trigger_click", hand)


func _handle_two_hand(host: Node3D, inputs: Dictionary) -> bool:
	var points: Array[Vector3] = []
	var pressed := false
	for hand in ["left_hand", "right_hand"]:
		var sample: Dictionary = inputs.get(hand, {})
		var ray: Variant = host.hand_pointers[hand].ray if host.hand_pointers.has(hand) else null
		if sample.get("source") == "hand" and sample.get("down", false) and ray != null:
			points.append(ray[0])
			pressed = pressed or sample.get("pressed", false)
	if _await_pinch_release:
		_await_pinch_release = not points.is_empty()
		return true
	var eligible: bool = (
		points.size() == 2
		and host.input_source.input_focused()
		and not host.input_source.active_menu()
		and host.input_source.head_tracked()
		and is_instance_valid(host.video)
		and is_instance_valid(host.video.get("panel"))
		and (
			host.video.geometry == Geometry.Geometry.FLAT
			or is_instance_valid(host.video.view_camera)
		)
		and host.video.panel.visible
		and not host.video.local_uri.is_empty()
	)
	if (
		not _two_hand.is_empty()
		and (
			not eligible
			or _two_hand.uri != host.video.local_uri
			or _two_hand.geometry != host.video.geometry
		)
	):
		_finish_two_hand(host)
		_await_pinch_release = not points.is_empty()
		return true
	if not eligible:
		return false
	var flat: bool = host.video.geometry == Geometry.Geometry.FLAT
	var span := points[0].distance_to(points[1])
	var middle := (points[0] + points[1]) / 2.0
	if _two_hand.is_empty():
		if not pressed:
			return false
		for hand in inputs:
			_cancel_pointer(hand)
		if span < 0.08 * XRServer.world_scale:
			_await_pinch_release = true
			return true
		var axis: Vector3 = (
			(host.video.panel.global_position - host.eye()).normalized()
			if flat
			else -host.video.view_camera.global_basis.z.normalized()
		)
		_two_hand = {
			"span": span,
			"last_span": span,
			"middle": middle,
			"axis": axis,
			"geometry": host.video.geometry,
			"scale": host.video.screen_scale,
			"depth": 0.0,
			"uri": host.video.local_uri,
			"changed": false
		}
		return true
	var epsilon := 0.015 * XRServer.world_scale
	if flat and absf(span - float(_two_hand.last_span)) > epsilon:
		host.video.set_screen_scale(float(_two_hand.scale) * span / float(_two_hand.span))
		_two_hand.last_span = span
		_two_hand.changed = true
	var depth := (middle - Vector3(_two_hand.middle)).dot(_two_hand.axis)
	if absf(depth - float(_two_hand.depth)) > epsilon:
		var movement := depth - float(_two_hand.depth)
		if flat:
			host.presentation_coordinator._push_screen(movement)
		else:
			# Positive zoom translates the sphere forward along its local -Z.
			host.video.zoom_view(movement / XRServer.world_scale)
			immersive.show_feedback("view_zoom", host.video.view_zoom, host.video.local_uri)
		_two_hand.depth = depth
		_two_hand.changed = true
	return true


func _finish_two_hand(host: Node3D) -> void:
	if (
		not _two_hand.is_empty()
		and _two_hand.changed
		and is_instance_valid(host.video)
		and _two_hand.uri == host.video.local_uri
		and _two_hand.geometry == host.video.geometry
	):
		if host.video.geometry == Geometry.Geometry.FLAT:
			host.presentation_coordinator._save_screen()
		else:
			host.video.commit_immersive_adjustments()
	_two_hand.clear()


func _cancel_pointer(hand: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if _library_grab.get("hand", "") == hand:
		_library_grab.clear()
	host.trigger_taps.erase(hand)
	if not _grab.is_empty() and _grab.hand == hand:
		if _grab.moved and host.viewer().geometry == Geometry.Geometry.FLAT:
			host.presentation_coordinator._save_screen()
		_grab = {}
		host.viewer().set_corner_hover(-1)
	# Cancellation never becomes a tap, row selection, or fling.
	for menu in [host.library_menu, host.video_menu]:
		if is_instance_valid(menu) and menu.has_method("cancel_pointer"):
			menu.cancel_pointer(hand)


func _on_input_session_changed() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if volume_controls:
		_sync_volume_key_override(host)
		if not host.input_source.input_focused():
			_cancel_pointer(GAZE_POINTER)
		return
	if host.input_source.input_focused():
		return
	_cancel_tracked_input(host)


func _cancel_tracked_input(host: Node3D) -> void:
	controls.external.release_all()
	controls.bindings.reset_inputs()
	_claimed.clear()
	_axis_down.clear()
	mouse.reset()
	xr_mouse.reset()
	if host.video and host.video.get("speed_hold"):
		host.video.speed_hold.finish(host.video)
	_finish_two_hand(host)
	_await_pinch_release = false
	host.trigger_taps.clear()
	for hand in host.hand_pointers:
		host.hand_pointers[hand].update({}, 0)
		_cancel_pointer(hand)
		if host.hand_marks.has(hand):
			host.hand_marks[hand].visible = false


func _hand_input_report() -> Dictionary:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return {}
	var report = {}
	for hand in host.hand_pointers:
		var pointer: RefCounted = host.hand_pointers[hand]
		var action = _hand_action_tracker(hand)
		var joints = _hand_tracker(hand)
		report[hand] = {
			"source": pointer.source,
			"provider": pointer.provider,
			"tracked": pointer.ray != null,
			"pinching": pointer.down,
			"profile": str(action.get_tracker_profile()) if action else "",
			"action_aim_tracked": host.input_pose_tracked(action, "aim"),
			"action_grip_tracked": host.input_pose_tracked(action, "grip"),
			"joint_tracking": joints != null and joints.has_tracking_data,
			"joint_source": int(joints.hand_tracking_source) if joints else -1
		}
	return report


func _begin_library_grab(hand: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if not _library_grab.is_empty() or host.library_menu.has_pointer_capture():
		return
	var ray: Variant = host.input_source.ray(hand)
	if ray == null:
		return
	var point: Variant = host.library_menu._plane_point(ray[0], ray[1])
	if point == null or not Rect2(-1.1, -0.85, 2.05, 1.5).has_point(Vector2(point.x, point.y)):
		return
	var offset: Vector3 = host.library_menu.global_position - host.eye()
	if offset.length() < .1:
		return
	host.trigger_taps.clear()
	_suspend_playback_sticks(host)
	host.library_menu._fling = 0.0
	var ray_length: float = ray[0].distance_to(host.library_menu.to_global(point))
	var direction: Vector3 = (ray[0] + ray[1] * ray_length - host.eye()).normalized()
	_library_grab = {
		"hand": hand,
		"ray_length": ray_length,
		"start_direction": direction,
		"last_direction": direction,
		"dragged": false,
		"moved": false
	}


func _update_library_grab() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if _library_grab.is_empty():
		return
	var ray: Variant = host.input_source.ray(_library_grab.hand)
	if ray == null or not host.library_menu.visible:
		_library_grab.clear()
		return
	host.library_menu._stick_ms = Time.get_ticks_msec()
	var direction: Vector3 = (
		(ray[0] + ray[1] * float(_library_grab.ray_length) - host.eye()).normalized()
	)
	var head: Variant = host.presentation_coordinator._head_pose()
	var frame: Basis = (
		host.presentation_coordinator._menu_head_pose(head).basis
		if head != null and (host.view_follow.enabled or host.reclining_mode)
		else Basis.IDENTITY
	)
	var angles = host.ray_angles(frame.inverse() * direction)
	if not _library_grab.dragged:
		var turned = angles - host.ray_angles(frame.inverse() * _library_grab.start_direction)
		turned.x = wrapf(turned.x, -PI, PI)
		if not host.reclining_mode:
			turned.y = 0.0
		if turned.length() < host.GRAB_START:
			return
		_library_grab.dragged = true
	var previous = host.ray_angles(frame.inverse() * _library_grab.last_direction)
	_library_grab.last_direction = direction
	_library_grab.moved = true
	var pose = Transform3D(frame, host.eye()).affine_inverse() * host.library_menu.global_transform
	var offset = pose.origin
	var placement = (
		host.ray_angles(offset)
		+ Vector2(
			wrapf(angles.x - previous.x, -PI, PI),
			angles.y - previous.y if host.reclining_mode else 0.0
		)
	)
	if host.reclining_mode:
		var target = (
			(Basis(Vector3.UP, placement.x) * Basis(Vector3.RIGHT, clampf(placement.y, -1.5, 1.5)))
			* Vector3.FORWARD
		)
		pose.basis = Basis(Quaternion(offset.normalized(), target)) * pose.basis
		pose.origin = target * offset.length()
	else:
		pose.basis = Basis(Vector3.UP, placement.x)
		pose.origin = (
			pose.basis * Vector3(0, 0, -Vector2(offset.x, offset.z).length())
			+ Vector3.UP * offset.y
		)
	host.library_menu.global_transform = Transform3D(frame, host.eye()) * pose
	host.presentation_coordinator._on_menu_placement_changed(host.library_menu)


func _update_library_grab_stick(left: Vector2, right: Vector2, delta: float) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if (
		_library_grab.is_empty()
		or not host.library_menu.visible
		or host.input_source.ray(_library_grab.hand) == null
	):
		return
	var held = left if _library_grab.hand == "left_hand" else right
	if not is_finite(held.y) or absf(held.y) <= host.STICK_DEADZONE:
		return
	var amount = (
		signf(held.y)
		* (absf(held.y) - host.STICK_DEADZONE)
		/ (1.0 - host.STICK_DEADZONE)
		* delta
		* host.PUSH_SPEED
	)
	var distance = clampf(
		host.library_distance + amount,
		host.LIBRARY_DISTANCE_LIMITS.x,
		host.LIBRARY_DISTANCE_LIMITS.y
	)
	var offset = host.library_menu.global_position - host.eye()
	if host.reclining_mode:
		host.library_menu.global_position = host.eye() + offset.normalized() * distance
	else:
		var horizontal = Vector3(offset.x, 0, offset.z).normalized()
		host.library_menu.global_position = (
			host.eye() + horizontal * distance + Vector3.UP * offset.y
		)
	host.library_distance = distance
	_library_grab.moved = true
	host.presentation_coordinator._on_menu_placement_changed(host.library_menu)


func _begin_picture_press(hand: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if host.input_source.ray(hand) == null:
		return
	if host.hand_pointers.has(hand) and host.hand_pointers[hand].source == "hand":
		_begin_grab(hand, "trigger_click")
	else:
		host.trigger_taps[hand] = {"uri": host.viewer().local_uri}


func _update_flat_grab_stick(left: Vector2, right: Vector2, delta: float) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if (
		host.input_source.active_menu()
		or _grab.is_empty()
		or _grab.has("resize")
		or _grab.get("tap_only", false)
	):
		return
	var held = left if _grab.hand == "left_hand" else right
	if not is_finite(held.y) or absf(held.y) <= host.STICK_DEADZONE:
		return
	var amount = (
		signf(held.y) * (absf(held.y) - host.STICK_DEADZONE) / (1.0 - host.STICK_DEADZONE) * delta
	)
	_grab.moved = true
	if host.viewer().geometry != Geometry.Geometry.FLAT:
		host.viewer().zoom_view(-amount * host.ZOOM_SPEED)
	elif _grab.get("action", "") == "grip_click":
		host.presentation_coordinator._push_screen(amount * host.PUSH_SPEED)
	else:
		host.video.set_screen_scale(host.video.screen_scale * exp(amount * 0.8))


func _update_corner_hover() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if not host.video or not host.viewer().has_method("corner_at"):
		return
	var corner = -1
	if _grab.has("resize"):
		corner = int(_grab.resize.corner)
	elif (
		_grab.is_empty()
		and (not host.library_menu.visible)
		and (not host.viewer().local_uri.is_empty())
	):
		for hand in ["right_hand", "left_hand"]:
			var ray: Variant = host.input_source.ray(hand)
			if (
				ray != null
				and not (host.player_menu.visible and host.player_menu._hover.get(hand, -1) != -1)
			):
				corner = host.viewer().corner_at(ray[0], ray[1])
				if corner >= 0:
					break
	host.viewer().set_corner_hover(corner)


func _begin_grab(hand: String, action: String = "grip_click") -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if not host.picture_pinch_allowed(hand):
		return
	if not _grab.is_empty():
		return
	if (
		host.video
		and (
			host.settings_controller.screen_lock.guard("screen_move", hand, host.video.geometry)
			or (host.video.get("space_lock") and host.video.space_lock.enabled)
		)
	):
		if action == "trigger_click":
			host.trigger_taps[hand] = {"uri": host.video.local_uri}
		return
	if host.view_follow.enabled and host.presentation_coordinator._head_pose() == null:
		return
	var ray: Variant = host.input_source.ray(hand)
	if ray == null:
		if host.player_menu.visible:
			host.player_menu.dismiss()
		return
	var angles = host.ray_angles(ray[1])
	_grab = {
		"hand": hand,
		"action": action,
		"start": angles,
		"last": angles,
		"moved": false,
		"start_direction": ray[1],
		"last_direction": ray[1]
	}
	if action == "grip_click":
		_grab.ray_length = (
			maxf(.25, ray[0].distance_to(host.viewer().panel.global_position))
			if host.viewer().geometry == Geometry.Geometry.FLAT
			else 2.0
		)
		var direction: Vector3 = (
			(ray[0] + ray[1] * float(_grab.ray_length) - host.eye()).normalized()
		)
		_grab.start = host.ray_angles(direction)
		_grab.last = _grab.start
		_grab.start_direction = direction
		_grab.last_direction = direction
	var corner: int = host.viewer().corner_at(ray[0], ray[1])
	var point: Variant = host.viewer().screen_point(ray[0], ray[1]) if corner >= 0 else null
	if point != null and Vector2(point.x, point.y).length() > 0.05:
		_grab["resize"] = {
			"corner": corner,
			"start_length": Vector2(point.x, point.y).length(),
			"start_scale": host.viewer().screen_scale
		}
	# A deliberate screen press leaves the controls before sticks may affect playback.
	# Remember this on release so a tap does not immediately reopen the controls.
	if (
		host.viewer().geometry == Geometry.Geometry.FLAT
		and host.viewer().panel.visible
		and host.player_menu.visible
	):
		if point == null:
			point = host.viewer().screen_point(ray[0], ray[1])
		if (
			point != null
			and (
				corner >= 0
				or (
					absf(point.x) <= host.viewer()._flat.size.x / 2
					and absf(point.y) <= host.viewer()._flat.size.y / 2
				)
			)
		):
			_grab["hid_menu"] = true
			host.player_menu.dismiss()


func _update_grab() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if _grab.is_empty():
		return
	if host.view_follow.enabled and host.presentation_coordinator._head_pose() == null:
		_grab.clear()
		return
	if _grab.get("tap_only", false):
		return
	var ray: Variant = host.input_source.ray(_grab.hand)
	if (
		ray == null
		or not host.video
		or host.viewer().local_uri.is_empty()
		or host.library_menu.visible
	):
		_grab = {}
		return
	var direction: Vector3 = ray[1]
	if _grab.has("ray_length"):
		direction = (ray[0] + ray[1] * float(_grab.ray_length) - host.eye()).normalized()
	var angles = host.ray_angles(direction)
	var head: Variant = host.presentation_coordinator._head_pose()
	var local_drag: bool = (
		host.view_follow.enabled
		and host.presentation_coordinator._flat_followable(host.viewer())
		and head != null
	)
	if local_drag:
		angles = host.ray_angles(head.basis.inverse() * direction)
	if not _grab.moved:
		var start_angles: Vector2 = (
			host.ray_angles(head.basis.inverse() * _grab.start_direction)
			if local_drag
			else _grab.start
		)
		var turned: Vector2 = angles - start_angles
		turned.x = wrapf(turned.x, -PI, PI)
		if turned.length() < host.GRAB_START:
			return
		_grab.moved = true
	if _grab.has("resize"):
		# The corner follows the ray: the screen grows or shrinks about its centre.
		var point: Variant = host.viewer().screen_point(ray[0], ray[1])
		if point != null:
			host.viewer().set_screen_scale(
				(
					float(_grab.resize.start_scale)
					* Vector2(point.x, point.y).length()
					/ float(_grab.resize.start_length)
				)
			)
		return
	var last_angles: Vector2 = (
		host.ray_angles(head.basis.inverse() * _grab.last_direction) if local_drag else _grab.last
	)
	var step: Vector2 = angles - last_angles
	_grab.last = angles
	_grab.last_direction = direction
	host.presentation_coordinator._turn_picture(wrapf(step.x, -PI, PI), step.y)


func _apply_stick_actions(actions: Array[Dictionary], delta: float = 1.0 / 72.0) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	for action in actions:
		match action.operation:
			"zoom":
				host.video.zoom_view(float(action.amount) * host.ZOOM_SPEED * delta)
				if host.video.has_method("set_immersive_adjustment"):
					immersive.show_feedback("view_zoom", host.video.view_zoom, host.video.local_uri)
			"seek":
				host.video.seek_relative(int(action.direction) * host.seek_step * 1000)
			"seek_repeat":
				host.video.repeat_stick_seek(int(action.direction) * host.seek_step * 1000)
			"audio_track":
				host.video.cycle_audio_track(int(action.direction))
			"subtitle":
				host.video.cycle_subtitle_track(int(action.direction))
			"swap_eyes":
				host.video.toggle_eye_order()
