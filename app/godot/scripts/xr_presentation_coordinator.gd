extends RefCounted
## Owns XR placement, following, recentering and menu presentation.

var _host_ref: WeakRef
const Log := preload("res://scripts/diagnostic_log.gd")
const I18n := preload("res://scripts/i18n.gd")
const Geometry := preload("res://scripts/video_geometry.gd")
const LibraryMenu := preload("res://scripts/library_menu.gd")
const PlayerMenu := preload("res://scripts/player_menu.gd")
const MediaSurface := preload("res://scripts/media_surface.gd")
const ViewFollow := preload("res://scripts/view_follow.gd")

var _head_placed := false
var _system_recenter_pending := false
var _system_recenter_last_notification_ms := -500
const SYSTEM_RECENTER_REPEAT_MS := 500
var _runtime_is_pico := OS.has_feature("pico")
var library_distance := 1.4
const WINDOW_HEIGHT_DEFAULT := -0.12
const WINDOW_HEIGHT_LIMITS := Vector2(-0.6, 0.3)
var window_height := WINDOW_HEIGHT_DEFAULT
var view_follow := ViewFollow.new()
var temporary_passthrough := false
var reclining_mode := false
var _menu_touched_ms := 0
var _pending_video_controls_session := 0


func _init(host: Node3D) -> void:
	_host_ref = weakref(host)


func set_window_height(value: float) -> void:
	if not is_finite(value):
		return
	var next := clampf(value, WINDOW_HEIGHT_LIMITS.x, WINDOW_HEIGHT_LIMITS.y)
	var delta := next - window_height
	window_height = next
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host) or is_zero_approx(delta):
		return
	# Apply on slider release so the captured rail cannot move under the pointer.
	for menu in [host.library_menu, host.video_menu]:
		if not is_instance_valid(menu):
			continue
		menu.global_position += menu.global_basis.y.normalized() * delta
		_on_menu_placement_changed(menu)
	if is_instance_valid(host.menu_compositor):
		host.menu_compositor.refresh_placement()


func _window_pose(pose: Transform3D) -> Transform3D:
	pose.origin += pose.basis.y.normalized() * window_height
	return pose


func _on_system_recentered() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	var now := Time.get_ticks_msec()
	var repeated := now - _system_recenter_last_notification_ms < SYSTEM_RECENTER_REPEAT_MS
	_system_recenter_last_notification_ms = now
	# A held Home button can send repeated notifications. Keep one request and
	# one placement; never enter a temporary head-follow or repeated placement.
	if _system_recenter_pending or repeated:
		return
	Log.record("system_recentered", {"runtime": "pico" if _runtime_is_pico else "openxr"})
	host.library_grab.clear()
	host.grab.clear()
	host.stick_controls.suspend()
	_system_recenter_pending = true
	_apply_system_recenter(true)


func _apply_system_recenter(same_frame: bool = false) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if not _system_recenter_pending:
		return
	var head: Variant = _head_pose()
	if not host.input_source.input_focused() or head == null:
		return
	# Godot 4.7.2 publishes pose_recentered after updating the head tracker and
	# XRCamera3D. Apply in that same frame, before the new space is rendered.
	host.input_source.recenter()
	Log.record("system_recenter_applied", {"same_frame": same_frame})


func _turn_picture(yaw: float, pitch: float) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if host.view_follow.enabled and _head_pose() == null:
		return
	if is_zero_approx(yaw) and is_zero_approx(pitch):
		return
	if host.viewer().geometry != Geometry.Geometry.FLAT:
		host.viewer().turn_view(yaw, pitch)
		return
	var head: Variant = _head_pose()
	if host.view_follow.enabled and _flat_followable(host.viewer()) and head != null:
		var local: Transform3D = (
			head.affine_inverse() * (host.viewer().global_transform * host.viewer().flat_pose)
		)
		var offset = local.origin
		if offset.length() < 0.1:
			return
		var angles = host.ray_angles(offset) + Vector2(yaw, pitch)
		var direction = (
			(Basis(Vector3.UP, angles.x) * Basis(Vector3.RIGHT, clampf(angles.y, -1.5, 1.5)))
			* Vector3.FORWARD
		)
		local.basis = Basis(Quaternion(offset.normalized(), direction)) * local.basis
		local.origin = direction * offset.length()
		host.viewer().set_flat_world_pose(head * local)
		_capture_follow_screen(host.viewer(), head)
		return
	var eye = host.eye()
	var offset: Vector3 = host.viewer().panel.global_position - eye
	var distance = offset.length()
	if distance < 0.1:
		return
	var angles = host.ray_angles(offset) + Vector2(yaw, pitch)
	var facing = Basis(Vector3.UP, angles.x) * Basis(Vector3.RIGHT, clampf(angles.y, -1.3, 1.3))
	host.viewer().flat_pose = (
		host.viewer().global_transform.affine_inverse()
		* Transform3D(facing, eye + facing * Vector3(0, 0, -distance))
	)
	host.viewer()._apply_geometry()


func _push_screen(amount: float) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if host.view_follow.enabled and _head_pose() == null:
		return
	var eye = host.eye()
	var offset: Vector3 = host.viewer().panel.global_position - eye
	if offset.length() < 0.1:
		return
	host.viewer().set_screen_distance(offset.length() + amount)
	var pose = Transform3D(
		host.viewer().subtitle_transform().basis,
		eye + offset.normalized() * host.viewer().screen_distance
	)
	host.viewer().flat_pose = host.viewer().global_transform.affine_inverse() * pose
	host.viewer()._apply_geometry()
	_capture_follow_screen(host.viewer(), _head_pose())


func _save_screen() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.screen_layout.save()


func _reset_picture() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.viewer().reset_view()
	host.viewer().set_screen_scale(1.0)
	var offset: Vector3 = host.viewer().panel.global_position - host.eye()
	var distance: float = host.video.SCREEN_DISTANCE
	if host.viewer().geometry == Geometry.Geometry.FLAT and offset.length() >= 0.1:
		_push_screen(distance - offset.length())
	host.viewer().set_screen_distance(distance)
	_save_screen()


func _update_menu_pointer(hand: String, pressed: bool = false) -> bool:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return false
	var menu = host.input_source.active_menu()
	if not menu or hand not in ["left_hand", "right_hand", LibraryMenu.GAZE_POINTER]:
		return false
	var ray: Variant = host.input_source.ray(hand)
	var tracked = ray != null
	var origin: Vector3 = ray[0] if tracked else Vector3.ZERO
	var direction: Vector3 = ray[1] if tracked else Vector3.ZERO
	if (
		menu == host.library_menu
		and menu is LibraryMenu
		and host.player_menu
		and host.player_menu.visible
	):
		var controls: Node3D = host.player_menu
		var hit: Dictionary = controls.ray_hit(origin, direction) if tracked else {}
		if tracked and hit.is_empty():
			hit = controls.ray_panel_hit(origin, direction)
		var library_hit: Dictionary = menu.ray_panel_hit(origin, direction) if tracked else {}
		if (
			controls.has_pointer_capture()
			or (
				not menu.has_pointer_capture()
				and not hit.is_empty()
				and (library_hit.is_empty() or float(hit.distance) < float(library_hit.distance))
			)
		):
			menu.update_pointer(hand, origin, direction, false)
			menu = controls
		else:
			controls.update_pointer(hand, origin, direction, false)
	if pressed:
		_menu_touched_ms = Time.get_ticks_msec()
		var handled: bool = menu.press_pointer(hand, origin, direction, tracked)
		if menu != host.player_menu or not host.player_menu.allows_playback_sticks():
			host.stick_controls.suspend()
		return handled
	menu.update_pointer(hand, origin, direction, tracked)
	return true


func _canvas_menu_anchor_key() -> Array:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return []
	var viewer = host.viewer()
	# Content owns placement. Head pitch/roll/yaw must not rotate idle controls.
	# Immersive translation is handled separately; capture freezes the plane.
	var pose: Variant = (
		viewer.panel.global_transform
		if viewer.geometry == Geometry.Geometry.FLAT
		else viewer.immersive_menu_basis()
	)
	return [
		viewer.local_uri,
		viewer.geometry,
		pose,
		host.player_menu.section,
		host.reclining_mode,
		(
			host.menu_compositor.native_placement_available()
			if is_instance_valid(host.menu_compositor)
			else false
		)
	]


func _head_pose() -> Variant:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return null
	var camera: Camera3D = host.xr_camera
	if not is_instance_valid(camera) and host.video:
		camera = host.viewer().view_camera
	if not is_instance_valid(camera) or not camera.is_inside_tree():
		return null
	if not host.display.preview and not host.input_source.head_tracked():
		return null
	var pose = camera.global_transform
	if not pose.is_finite():
		return null
	return Transform3D(pose.basis.orthonormalized(), pose.origin)


func _menu_head_pose(head: Transform3D) -> Transform3D:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return Transform3D.IDENTITY
	return head if host.reclining_mode else host.upright_pose(head)


func _view_pose(distance: float, drop: float) -> Variant:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return null
	var head: Variant = _head_pose()
	if head == null:
		return null
	return _menu_head_pose(head) * Transform3D(Basis.IDENTITY, Vector3(0, -drop, -distance))


func _place_screen(recenter: bool = false) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	var head: Variant = _head_pose()
	if recenter:
		host.screen_layout.restore()
		host.video._apply_geometry()
	var pose: Variant = _view_pose(host.viewer().screen_distance, 0.0)
	if pose != null and host.video.geometry == 0:
		pose.origin += pose.basis.y * host.video._flat.size.y * (0.5 - host.video.screen_eye_level)
	if host.view_follow.enabled and _flat_followable(host.viewer()) and head != null:
		pose = _follow_screen_pose(host.viewer(), head, recenter)
	if pose != null:
		host.viewer().set_flat_world_pose(pose)
		if host.viewer().geometry == Geometry.Geometry.FLAT:
			host.viewer()._apply_geometry()


func _flat_followable(surface: Node3D) -> bool:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return false
	return surface != null and surface.geometry == Geometry.Geometry.FLAT


func _surface_key(surface: Node3D) -> StringName:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return StringName()
	return &"video"


func _menu_key(menu: Node3D) -> StringName:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return StringName()
	return StringName("menu_%d" % menu.get_instance_id())


func _follow_screen_pose(surface: Node3D, head: Transform3D, recenter: bool = false) -> Transform3D:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return Transform3D.IDENTITY
	var key = _surface_key(surface)
	var saved: Variant = null if recenter else host.view_follow.pose(key, head)
	if saved != null:
		return saved
	var rise: float = (
		surface._flat.size.y * (0.5 - surface.screen_eye_level) if surface == host.video else 0.0
	)
	var pose = head * Transform3D(Basis.IDENTITY, Vector3(0, rise, -surface.screen_distance))
	host.view_follow.capture(key, head, pose)
	return pose


func _capture_follow_screen(surface: Node3D, head: Variant) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if head != null and host.view_follow.enabled and _flat_followable(surface):
		host.view_follow.capture(
			_surface_key(surface), head, surface.global_transform * surface.flat_pose
		)


func _update_view_follow() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if _system_recenter_pending:
		return
	if not host.view_follow.enabled:
		return
	var head: Variant = _head_pose()
	if head == null:
		return
	var menu_head = _menu_head_pose(head)
	for menu in [host.library_menu, host.video_menu]:
		if not menu or not menu.visible:
			continue
		if menu == host.library_menu and menu.playback_browser and host.video_menu.visible:
			continue
		# Immersive controls belong to the reset/content sphere, even in follow mode.
		if menu == host.player_menu and host.viewer().geometry != Geometry.Geometry.FLAT:
			continue
		var key := _menu_key(menu)
		# Keep gaze targets stationary. Resume Follow from the menu's current position.
		if host.input_coordinator.volume_controls:
			host.view_follow.forget(key)
			continue
		var pose: Variant = host.view_follow.pose(key, menu_head)
		if pose == null:
			host.view_follow.capture(key, menu_head, menu.global_transform)
		else:
			menu.global_transform = pose
	var surface = host.viewer() if host.video else null
	if surface and _flat_followable(surface) and not surface.local_uri.is_empty():
		surface.set_flat_world_pose(_follow_screen_pose(surface, head))
	_sync_playback_browser()


func _sync_playback_browser() -> void:
	var host := _host_ref.get_ref() as Node3D
	if (
		is_instance_valid(host)
		and host.library_menu.visible
		and host.library_menu.playback_browser
		and host.video_menu.visible
	):
		host.library_menu.global_transform = PlayerMenu.switcher_pose(host.video_menu)


func _place_menu(menu: Node3D) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	# A temporary tracking loss must not relocate menus to a world-origin fallback.
	var head: Variant = _head_pose()
	if not host.display.preview and head == null:
		return
	# Without a visible control bar (e.g. before the first frame) the switcher opens ahead.
	if (
		menu == host.library_menu
		and menu is LibraryMenu
		and menu.playback_browser
		and host.video_menu.visible
	):
		var pose := PlayerMenu.switcher_pose(host.video_menu)
		menu.global_transform = pose
		if head != null:
			host.view_follow.capture(_menu_key(menu), _menu_head_pose(head), pose)
		return
	var ui_scale = PlayerMenu.PANEL_SCALE if menu is PlayerMenu else Vector3.ONE
	if (
		menu == host.player_menu
		and not host.viewer().local_uri.is_empty()
		and is_instance_valid(host.viewer().get("panel"))
		and host.viewer().panel.visible
	):
		host.player_menu.lift_panels = true
		host.player_menu.panel_lift = PlayerMenu.BAR_SEEK_Y
		host.player_menu.max_ray_metres = MediaSurface.DISTANCE_LIMITS.y + 1.0
		menu.zero_parallax = false
		var pose: Transform3D
		var eye = host.eye()
		if host.viewer().geometry == Geometry.Geometry.FLAT:
			if menu is PlayerMenu:
				# Lower the transport bar while keeping expanded panels centred.
				host.player_menu.panel_lift += PlayerMenu.EXTRA_DROP / ui_scale.y
			pose = host.viewer().subtitle_transform()
			var toward_eye = eye - pose.origin
			var facing = pose.basis.orthonormalized()
			if not host.reclining_mode:
				var horizontal = Vector3(toward_eye.x, 0, toward_eye.z)
				facing = host.upright_pose(head).basis if head != null else Basis.IDENTITY
				if horizontal.length_squared() > .0001:
					facing = Basis.looking_at(-horizontal.normalized(), Vector3.UP)
			if toward_eye.length() > 0.1:
				var normal = toward_eye.normalized()
				# Native overlays keep readable distance; scene fallback needs clearance.
				var canvas_normal = pose.basis.z.normalized()
				var clearance = (
					.025
					+ absf(canvas_normal.dot(facing.x)) * .9 * ui_scale.x
					+ absf(canvas_normal.dot(facing.y)) * 1.1 * ui_scale.y
				)
				var offset = clearance / maxf(.1, absf(canvas_normal.dot(normal)))
				if (
					is_instance_valid(host.menu_compositor)
					and host.menu_compositor.native_placement_available()
				):
					offset = maxf(.025, toward_eye.length() - 1.4)
				if menu is PlayerMenu:
					offset += (toward_eye.length() - offset) * (1.0 - PlayerMenu.DISTANCE_SCALE)
				pose.origin += normal * minf(offset, maxf(.025, toward_eye.length() - .4))
			pose.basis = facing
		else:
			# Use the reset/content gaze, including pitch, but never later head tilt.
			pose = Transform3D(host.viewer().immersive_menu_basis(), eye)
			var distance: float = PlayerMenu.IMMERSIVE_DISTANCE if menu is PlayerMenu else 1.4
			var drop: float = PlayerMenu.IMMERSIVE_DROP if menu is PlayerMenu else 0.28
			pose.origin += pose.basis * Vector3(0, -drop, -distance)
		pose.basis *= Basis.from_scale(ui_scale)
		var bar_offset: float = (
			-host.player_menu.panel_lift if host.player_menu.section == 0 else 0.0
		)
		menu.global_transform = _window_pose(
			pose * Transform3D(Basis.IDENTITY, Vector3(0, bar_offset, 0))
		)
		if menu == host.player_menu and host.video.geometry != 0 and head != null:
			var depth := preload("res://scripts/playback_menu_depth.gd")
			menu.zero_parallax = depth.zero_parallax(depth.load_mode(host.settings))
			menu.global_transform = depth.place(
				menu.global_transform, head, depth.load_mode(host.settings)
			)
		host.player_menu_anchor_key = _canvas_menu_anchor_key()
		host.player_menu_anchor_eye = eye
		if head != null:
			host.view_follow.capture(_menu_key(menu), _menu_head_pose(head), menu.global_transform)
		return
	var drop = (
		(0.45 if host.player_menu.section == 0 else 0.0)
		if menu == host.player_menu
		else (0.0 if menu == host.library_menu else 0.05)
	)
	if menu == host.player_menu:
		host.player_menu.lift_panels = true
		host.player_menu.panel_lift = 0.45
		host.player_menu.max_ray_metres = host.player_menu.MAX_RAY_METRES
	var distance = host.library_distance if menu == host.library_menu else 1.4
	var pose: Variant = _view_pose(distance, drop)
	if menu == host.library_menu and head != null:
		# Centre the complete browser on its viewing ring before the height offset.
		# Pitch/roll affect orientation in reclining mode, never placement radius.
		var centre: Vector2 = menu.capture_envelope().get_center()
		var horizontal: Basis = host.upright_pose(head).basis
		pose = Transform3D(_menu_head_pose(head).basis, head.origin - horizontal.z * distance)
		pose.origin -= pose.basis * Vector3(centre.x, centre.y, 0)
	if pose == null:
		menu.transform = _window_pose(
			Transform3D(Basis.from_scale(ui_scale), Vector3(0, 1.6 - drop, -1.55))
		)
	else:
		pose.basis *= Basis.from_scale(ui_scale)
		pose = _window_pose(pose)
		menu.global_transform = pose
		host.view_follow.capture(_menu_key(menu), _menu_head_pose(head), pose)


func _update_player_menu_anchor() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if _pending_video_controls_session > 0:
		if (
			host.video.media.session_id != _pending_video_controls_session
			or host.video.local_uri.is_empty()
			or host.library_menu.visible
		):
			_pending_video_controls_session = 0
		elif (
			_system_recenter_pending
			or (not host.display.preview and _head_pose() == null)
			or (
				host.video.media.accepts(_pending_video_controls_session)
				and (
					host.video.media.frame_counter == 0
					or host.video._waiting_first
					or not host.video.panel.visible
				)
			)
		):
			return
		else:
			_pending_video_controls_session = 0
			if host.video.panel.visible or host.video.media.state == "failed":
				_show_player_menu()
	if _system_recenter_pending:
		return
	# Explicit head-follow owns menu placement, including captured interactions.
	if host.view_follow.enabled and host.viewer().geometry == Geometry.Geometry.FLAT:
		return
	# Keep controls attached when projection/distance/content changes. Freeze
	# the plane during a captured slider drag so its target cannot move away.
	if (
		host.player_menu
		and host.player_menu.visible
		and not host.player_menu.has_pointer_capture()
		and not (host.library_menu.visible and host.library_menu.has_pointer_capture())
		and not host.viewer().local_uri.is_empty()
		and is_instance_valid(host.viewer().get("panel"))
		and host.viewer().panel.visible
	):
		if _canvas_menu_anchor_key() != host.player_menu_anchor_key:
			_place_menu(host.player_menu)
		elif host.viewer().geometry != Geometry.Geometry.FLAT:
			var eye = host.eye()
			host.player_menu.global_position += eye - host.player_menu_anchor_eye
			host.player_menu_anchor_eye = eye
	_sync_playback_browser()


func _toggle_player_menu() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if _pending_video_controls_session > 0:
		_pending_video_controls_session = 0
		_show_library_menu()
		return
	if (
		host.library_menu
		and host.library_menu.visible
		and host.library_menu.get("allow_user_dismiss") == false
	):
		return
	host.trigger_taps.clear()
	if host.player_menu and host.player_menu.visible:
		host.player_menu.dismiss()
	else:
		_show_player_menu()


## A newly opened file can resolve a different projection/aspect on its first
## frame. Keep the requested controls hidden until that layout owns placement.
func _defer_video_controls() -> bool:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host) or host.player_menu != host.video_menu:
		return false
	var video: Node3D = host.video
	if not is_instance_valid(video) or not video.waiting_for_first_frame() or video.panel.visible:
		return false
	if (
		video.local_uri.is_empty()
		or not video.media.accepts(video.media.session_id)
		or video.media.frame_counter > 0
	):
		return false
	# A layout revision of the same video must keep the active mode picker usable.
	if (
		host.player_menu._mode_open
		and str(host.player_menu._state.get("source_uri", "")) == video.local_uri
	):
		return false
	_pending_video_controls_session = video.media.session_id
	host.player_menu.dismiss()
	return true


func _show_player_menu(reanchor: bool = true) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	host.library_grab.clear()
	host.queue_add_mode = false
	if host.library_menu is LibraryMenu:
		host.library_menu.queue_add_mode = false
	host.trigger_taps.clear()
	if host.library_menu:
		host.library_menu.dismiss()
	if _defer_video_controls():
		return
	_pending_video_controls_session = 0
	if host.player_menu:
		_menu_touched_ms = Time.get_ticks_msec()
		if not host.player_menu.visible:
			host.player_menu.toggle()
			_place_menu(host.player_menu)
		elif reanchor:
			_place_menu(host.player_menu)


func _show_library_menu() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	_pending_video_controls_session = 0
	host.trigger_taps.clear()
	var playing: bool = not host.video.local_uri.is_empty()
	# Closing the video from the switcher turns it back into the full library in front.
	var leaves_switcher: bool = (
		host.library_menu is LibraryMenu
		and host.library_menu.visible
		and host.library_menu.playback_browser
		and not playing
	)
	if host.library_menu is LibraryMenu:
		host.library_menu.set_playback_browser(playing)
	if host.player_menu:
		if playing:
			host.player_menu._reset_navigation()
			if _defer_video_controls():
				# Browsing cancels an earlier request to reveal the video toolbar.
				_pending_video_controls_session = 0
			else:
				var was_visible: bool = host.player_menu.visible
				host.player_menu.visible = true
				host.player_menu.refresh()
				if not was_visible:
					_place_menu(host.player_menu)
		else:
			host.player_menu.dismiss()
	if host.library_menu and not host.library_menu.visible:
		host.library_menu.visible = true
		if host.library_menu is LibraryMenu:
			host.library_menu.sources.load_section()
		host.library_menu.refresh()
		_place_menu(host.library_menu)
	elif leaves_switcher:
		_place_menu(host.library_menu)


func canvas_controls_snapshot() -> Dictionary:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return {}
	var viewer = host.viewer()
	if not viewer or not is_instance_valid(viewer.get("panel")) or not host.player_menu:
		return {}
	var centre: Vector3 = viewer.panel.global_position
	var normal: Vector3 = viewer.subtitle_transform().basis.z
	var timeline: Vector3 = host.player_menu.to_global(Vector3(0, PlayerMenu.BAR_SEEK_Y, 0))
	var toward_eye = (host.eye() - timeline).normalized()
	var content_offset: Vector3 = (
		viewer.subtitle_transform().basis.orthonormalized().inverse() * (timeline - host.eye())
	)
	var view_normal: Vector3 = (
		viewer.view_camera.global_basis.z.normalized()
		if is_instance_valid(viewer.view_camera)
		else toward_eye
	)
	return {
		"grab_action": "grip_click",
		"controls_action": "trigger_click",
		"grab_hand": str(host.grab.get("hand", "")),
		"menu_visible": host.player_menu.visible,
		"canvas_origin": [centre.x, centre.y, centre.z],
		"canvas_normal": [normal.x, normal.y, normal.z],
		"timeline_centre": [timeline.x, timeline.y, timeline.z],
		"menu_section": host.player_menu.section,
		"menu_page": host.player_menu._adjustment,
		"library_visible": host.library_menu != null and host.library_menu.visible,
		"menu_normal":
		[
			host.player_menu.global_basis.z.x,
			host.player_menu.global_basis.z.y,
			host.player_menu.global_basis.z.z
		],
		"menu_facing_eye_dot": host.player_menu.global_basis.z.normalized().dot(toward_eye),
		"menu_facing_view_dot": host.player_menu.global_basis.z.normalized().dot(view_normal),
		"menu_world_up_dot": host.player_menu.global_basis.y.normalized().dot(Vector3.UP),
		"menu_scale":
		[host.player_menu.global_basis.x.length(), host.player_menu.global_basis.y.length()],
		"menu_facing_content_dot":
		host.player_menu.global_basis.z.normalized().dot(normal.normalized()),
		"canvas_normal_up_dot": viewer.panel.global_basis.z.normalized().dot(Vector3.UP),
		"timeline_content_offset": [content_offset.x, content_offset.y, content_offset.z],
		"ui_compositor":
		host.menu_compositor.snapshot() if is_instance_valid(host.menu_compositor) else {},
		"canvas_horizontal_up_dot": viewer.panel.global_basis.x.normalized().dot(Vector3.UP),
		"scope":
		"Application pose/input state; physical button presses are not independently certified"
	}


func _menu_state() -> Dictionary:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return {}
	if not host.video:
		return {}
	var details: Dictionary = host.video.media.playback.get("details", {})
	var stream: Dictionary = details.get("video_stream", {})
	var source_size := Vector2i(int(stream.get("width", 0)), int(stream.get("height", 0)))
	var output: Vector2i = host.video.output_size()
	if source_size.x <= 0 or source_size.y <= 0:
		source_size = Vector2i(
			int(host.video.media.format.get("width", 0)),
			int(host.video.media.format.get("height", 0))
		)
	var audio_options: Array = [{"value": -1, "label": "Auto"}]
	for track in details.get("audio_tracks", []):
		if track is Dictionary and int(track.get("id", 0)) > 0:
			var label = host.playback_coordinator._audio_option_label(track)
			var option = {"value": int(track.id), "label": label, "hint": label}
			if track.get("external", false) and str(track.get("title", "")) == "Clone voice":
				audio_options.insert(1, option)
			else:
				audio_options.append(option)
	audio_options.append({"value": 0, "label": "Off"})
	var subtitle_options: Array = host.video.subtitle_tracks()
	var primary_bitmap: bool = host.video.dual_subtitles.primary_is_bitmap()
	var result = {
		"has_video":
		(
			not host.video.local_uri.is_empty()
			and host.video.media.accepts(host.video.media.session_id)
		),
		"has_previous_video": not host.playback_coordinator._adjacent_video(-1).is_empty(),
		"has_next_video": not host.playback_coordinator._adjacent_video(1).is_empty(),
		"seek_step": host.seek_step,
		"playing": host.video.requested_play,
		"playback_state": host.video.media.state,
		"ai_enabled": false,
		"packed_file": host.video.packed_file,
		"alpha_available": host.video.alpha_available(),
		"packed_alpha": host.video.alpha_wanted(),
		"alpha_enabled": host.video.alpha_enabled,
		"packed_alpha_feedback": host.video.packed_alpha_feedback(),
		"loop": host.video.loop_enabled,
		"stereo": host.video.stereo_sbs,
		"swap_eyes": host.video.swap_eyes,
		"viewing_eye": host.video.viewing_eye,
		"stereo_horizontal": host.video.stereo_horizontal,
		"stereo_vertical": host.video.stereo_vertical,
		"top_bottom": host.video.stereo_sbs and host.video.top_bottom,
		"stereo_half": host.video.stereo_sbs and host.video.stereo_half,
		"fisheye_fov": host.video.fisheye_fov,
		"projection": ["Flat", "VR180", "Fisheye", "360"][host.video.geometry],
		"geometry": host.video.geometry,
		"mode_lock": host.video.mode_lock,
		"audio_available": details.get("audio_tracks", []).size() > 0,
		"audio_options": audio_options,
		"audio_track_id": host.video.audio_track_id,
		"volume": host.video.volume,
		"muted": host.video.muted,
		"subtitle_delay_ms": host.video.subtitle_delay_ms,
		"audio_delay_ms": host.video.audio_delay_ms,
		"external_subtitle": not host.video.external_subtitle_uri.is_empty(),
		"subtitle_loading": host.video._subtitle_loading or host.video._subtitle_pick > 0,
		"queue_items": host.video_queue,
		"queue_entry_uri": host.video.queue_entry_uri(),
		"queue_revision": host.playback_queue.revision,
		"queue_shuffle": host.playback_queue.shuffle,
		"queue_loop": host.playback_queue.loop,
		"audio_tracks": details.get("audio_tracks", []).size(),
		"audio_track": host.playback_coordinator._audio_track_name(details),
		"clone_voice": host.video.clone_voice_track() > 0,
		"clone_voice_active": host.video.clone_voice_active(),
		"screen_preset": host.video.screen_preset,
		"screen_eye_level": host.video.screen_eye_level,
		"screen_fixed": host.screen_layout.fixed(),
		"screen_curve": host.video.screen_curve,
		"screen_distance": host.video.screen_distance,
		"screen_scale": host.video.screen_scale * 100.0,
		"screen_rotation": host.video.screen_rotation,
		"playback_speed": host.video.playback_speed,
		"show_fps": host.fps_overlay != null and host.fps_overlay.visible,
		"stereo_focus": host.video.stereo_focus,
		"stereo_focus_mode": host.video.stereo_focus_mode,
		"subtitle_transparency": host.video.subtitle_transparency,
		"subtitle_depth_mode": host.video.subtitle_depth_mode,
		"subtitle_follow_view": host.video.subtitle_follow_view,
		"hdr_to_sdr": host.video.hdr_to_sdr,
		"subtitle_palette": host.video.subtitle_palette,
		"subtitle_size": host.video.subtitle_size * 100,
		"subtitle_flat_position": host.video.subtitle_flat_position * 100,
		"subtitle_distance": host.video.subtitle_distance,
		"color_grade": host.video.color_grade.snapshot(),
		"has_file_color_grade": host.video.has_file_color_grade(),
		"subtitle_position": host.video.subtitle_position,
		"subtitle_direction": host.video.subtitle_direction,
		"grade_values": host.video.color_grade.values(),
		"depth_error": str(host.video.media.playback.get("depth_error", "")),
		"text_subtitle_tracks":
		subtitle_options.filter(func(track): return track.codec != "hdmv_pgs_subtitle").size(),
		"subtitle_options": subtitle_options,
		"subtitle_encoding_row": host.video.subtitle_encoding_row(),
		"subtitle_track": host.video.subtitles.requested_track,
		"subtitle_below_screen": host.video.subtitle_below_screen,
		"primary_subtitle_id": host.video.dual_subtitles.primary_id(),
		"primary_bitmap": primary_bitmap,
		"dual_subtitles": host.video.dual_subtitles.enabled and not primary_bitmap,
		"dual_subtitles_available": host.video.dual_subtitles.supported(),
		"secondary_subtitle_track": host.video.dual_subtitles.state.requested_track,
		"secondary_subtitle_encoding_row": host.video.subtitle_encoding_row(true),
		"source_uri": host.video.local_uri,
		"title": host.video.display_name,
		"source_size":
		"%d x %d" % [source_size.x, source_size.y] if source_size.x > 0 else I18n.t("Unknown"),
		"output_size": "%d x %d" % [output.x, output.y] if output.x > 0 and output.y > 0 else "",
		"codec": details.get("codec", "Unknown codec"),
		"position_ms": host.video.control.display_position_ms(),
		"duration_ms": host.video.control.duration_ms,
		"xr_state": "Desktop preview" if host.display.preview else host.display.session_state,
		"capabilities_available": host.platform_plugin != null,
		"loading_message":
		host.playback_feedback.message if is_instance_valid(host.playback_feedback) else "",
		"error_detail": host.video.playback_error_detail,
		"error": host.playback_coordinator._menu_error()
	}
	result.merge(host.video.playback_options())
	result.secondary_sync = preload("res://scripts/platform_methods.gd").supports(
		host.video.platform, "set_mpv_sync_with_secondary"
	)
	result.edit_locked = host.settings_controller.screen_lock.locked()
	result.viewing_lock = host.input_coordinator.hand_lock.locked
	if host.player_menu and host.player_menu._quick_open == "info":
		result.network = host.video.network_stats()
	result.merge(host.video.bookmarks_snapshot())
	return result


func _toggle_display() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if not host.video.local_uri.is_empty():
		host.video.set_alpha(not host.video.alpha_wanted())
	else:
		host.background.select("dark" if host.background.choice == "passthrough" else "passthrough")
		host.settings_controller._save_background()
	host.save_report()


func _on_background_changed() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	_update_background(true)
	if (
		host.library_menu
		and host.library_menu.visible
		and host.library_menu.section == host.library_menu.Section.SETTINGS
		and host.library_menu.tab == host.library_menu.APPEARANCE_TAB
	):
		host.library_menu.refresh()


func _update_background(force_scenery: bool = false) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if not host.background or not host.display.environment:
		return
	var immersive: bool = (
		host.video
		and host.video.has_active_presentation()
		and host.video.geometry != Geometry.Geometry.FLAT
	)
	# Alpha temporarily overrides the saved scenery. An explicit passthrough choice
	# also applies behind immersive media, including the unused half of VR180.
	var wants_passthrough: bool = (
		_person_passthrough()
		or host.temporary_passthrough
		or (
			host.video
			and (host.video.window.on() or host.video.globe.active() or host.video.chroma.wanted())
		)
		or host.background.choice == "passthrough"
	)
	host.display.set_scenery(
		null if immersive or wants_passthrough else host.background.ready_sky(),
		host.background.yaw,
		force_scenery
	)
	var passthrough: bool = wants_passthrough and host.display.supports_passthrough()
	if (
		host.display.applied_passthrough != passthrough
		or host.display.requested_passthrough != passthrough
	):
		host.display.set_passthrough(passthrough)
	_refresh_session_controls()


func _connect_session_controls(menu: Node3D) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	menu.session_controls_provider = host.presentation_coordinator._session_controls_state
	menu.session_control_requested.connect(host.presentation_coordinator._on_session_control)
	menu.placement_changed.connect(
		host.presentation_coordinator._on_menu_placement_changed.bind(menu)
	)


func _on_menu_placement_changed(menu: Node3D) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	var head: Variant = _head_pose()
	if head != null:
		host.view_follow.capture(_menu_key(menu), _menu_head_pose(head), menu.global_transform)


func _set_reclining_mode(enabled: bool) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	if host.reclining_mode == enabled:
		return
	_update_view_follow()
	host.reclining_mode = enabled
	host.video.reclining_mode = enabled
	var head: Variant = _head_pose()
	if host.video.geometry == Geometry.Geometry.FLAT:
		if enabled and not host.video.local_uri.is_empty() and head != null:
			# Face the current gaze immediately, without enabling continuous follow.
			host.video.set_flat_world_pose(
				head * Transform3D(Basis.IDENTITY, Vector3(0, 0, -host.video.screen_distance))
			)
		else:
			host.video._apply_flat_pose()
		_capture_follow_screen(host.video, head)
	# The control bar first: the video switcher is anchored to it.
	for menu in [host.video_menu, host.library_menu]:
		if menu and menu.visible:
			_place_menu(menu)


func _person_passthrough() -> bool:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return false
	return (
		host.video != null
		and host.video.has_active_presentation()
		and (host.video.alpha_presentation_requested() or host.video.alpha_enabled)
	)


func _session_controls_state() -> Dictionary:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return {}
	return {
		"follow": host.view_follow.enabled,
		"volume_controls": host.input_coordinator.volume_controls,
		"passthrough_visible":
		(
			host.background != null
			and host.background.choice != "passthrough"
			and host.display.supports_passthrough()
		),
		"passthrough": host.display.applied_passthrough,
		"alpha": _person_passthrough()
	}


func _refresh_session_controls() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	for menu in [host.library_menu, host.video_menu]:
		if menu and menu.visible:
			menu.refresh_session_controls()


func _on_session_control(operation: String) -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	_menu_touched_ms = Time.get_ticks_msec()
	if operation == "temporary_passthrough":
		if (
			_person_passthrough()
			or not host.background
			or host.background.choice == "passthrough"
			or not host.display.supports_passthrough()
		):
			return
		var previous = host.temporary_passthrough
		host.temporary_passthrough = not previous
		_update_background()
		if host.temporary_passthrough and not host.display.applied_passthrough:
			host.temporary_passthrough = previous
			_update_background()
	elif operation == "follow":
		_update_view_follow()
		host.view_follow.set_enabled(not host.view_follow.enabled)
		host.library_grab.clear()
		host.grab.clear()
		host.stick_controls.suspend()
		var head: Variant = _head_pose()
		if host.view_follow.enabled and head != null:
			for menu in [host.library_menu, host.video_menu]:
				if menu and menu.visible:
					host.view_follow.capture(
						_menu_key(menu), _menu_head_pose(head), menu.global_transform
					)
			var surface = host.viewer()
			if _flat_followable(surface) and not surface.local_uri.is_empty():
				var local: Vector3 = (
					head.affine_inverse() * (surface.global_transform * surface.flat_pose).origin
				)
				if (
					local.z < -0.1
					and absf(local.x / local.z) < 1.0
					and absf(local.y / local.z) < 0.9
				):
					_capture_follow_screen(surface, head)
				else:
					_place_screen(true)
		Log.record("view_follow_changed", {"enabled": host.view_follow.enabled})
	_refresh_session_controls()


func recenter() -> void:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return
	_system_recenter_pending = false
	host.library_grab.clear()
	host.grab.clear()
	host.input_coordinator.immersive.suspend()
	if not host.viewer().local_uri.is_empty():
		_place_screen(true)
		if host.viewer().geometry != Geometry.Geometry.FLAT:
			host.viewer().reset_view()
			host.video.reset_immersive_adjustments()
	for menu in [host.player_menu, host.library_menu]:
		if menu and menu.visible:
			_place_menu(menu)
	if is_instance_valid(host.menu_compositor):
		host.menu_compositor.refresh_placement()
	Log.record("recenter_requested")


## Supplied explicitly to the video report writer, which need not inspect its parent.
func diagnostic_ui_snapshot() -> Dictionary:
	var host := _host_ref.get_ref() as Node3D
	if not is_instance_valid(host):
		return {}
	return {
		"player_menu_progress":
		host.player_menu.progress_snapshot() if is_instance_valid(host.player_menu) else {},
		"loading_feedback":
		host.playback_feedback.snapshot() if is_instance_valid(host.playback_feedback) else {},
		"canvas_controls": canvas_controls_snapshot(),
		"selected_features_ui": host.selected_features_probe_result.duplicate(true),
		"seek_policy_ui": host.seek_policy_probe_result.duplicate(true)
	}
