extends Node
## Compile common UI resources offscreen before their first interactive use.
## Synthetic state only: no media, thumbnails, account data or pixel readback.
const Menu := preload("res://scripts/player_menu.gd")
const Library := preload("res://scripts/library_menu.gd")
const Icons := preload("res://scripts/menu_icons.gd")
const STATE := {
	"has_video": true,
	"title": "Immivio",
	"source_uri": "warmup://synthetic",
	"geometry": 0,
	"stereo": true,
	"ai_enabled": false,
	"duration_ms": 60000,
	"position_ms": 30000,
	"audio_available": true,
	"playing": true
}
const PAGES := [
	"bar",
	"playback",
	"sync",
	"queue",
	"info",
	"color0",
	"color1",
	"color2",
	"color3",
	"color4",
	"stereo",
	"mode",
	"subtitles",
	"stereo_left",
	"playback_mono",
	"sync_mono",
	"queue_mono",
	"color0_mono",
	"color1_mono",
	"color2_mono",
	"ipd_mono",
	"subtitle_immersive",
	"queue_populated",
	"bookmarks",
	"playback_alpha",
	"stereo_tb",
	"info_available",
	"quick_speed"
]
var playback_menu: Node3D

const SESSION_STATE := {
	"follow": false, "passthrough_visible": true, "passthrough": false, "alpha": false
}
const LIBRARY_TABS := [
	Library.GENERAL_TAB,
	Library.DISPLAY_TAB,
	Library.PLAYBACK_TAB,
	Library.APPEARANCE_TAB,
	Library.ABOUT_TAB
]


# Dedicated offscreen data, never the user's history, accounts or media.
class NavigationCatalog:
	extends RefCounted
	var populated := false

	func list_recent() -> Array:
		return (
			[
				{
					"uri": "warmup://navigation/video.mp4",
					"title": "Immivio · 示例 / サンプル",
					"position_ms": 60000,
					"kind": "video"
				},
				{
					"uri": "warmup://navigation/second.mp4",
					"title": "Immivio video",
					"position_ms": 0,
					"kind": "video"
				}
			]
			if populated
			else []
		)


var navigation_pages_rendered := 0
var navigation_sections_rendered: Array[int] = []
var navigation_complete := false

var complete := false
var pages_rendered := 0
var max_build_us := 0
var library_pages_rendered := 0


func prepare_library(menu: Node3D, tab: int) -> void:
	menu.section = Library.Section.SETTINGS
	menu.tab = tab
	menu._cache_usage = Vector2i.ZERO
	menu.refresh()


## Only use with an isolated offscreen Library; no _load_section/request calls.
func prepare_navigation(
	menu: Node3D, section_id: int, populated: bool, list_mode: bool = false
) -> void:
	menu.network.mode = ""
	menu.section = section_id
	menu.tab = Library.GENERAL_TAB if section_id == Library.Section.SETTINGS else 0
	menu.scroll = 0
	menu.list_view = list_mode
	menu.status = ""
	menu._cache_usage = Vector2i.ZERO
	var catalog := NavigationCatalog.new()
	catalog.populated = populated
	menu.catalog = catalog
	menu.sources.local_stack = []
	menu.sources.local_entries = (
		[
			{
				"id": "warmup-volume",
				"title": menu.I18n.t("Internal storage"),
				"container": true,
				"volume": true
			},
			{
				"id": "warmup-usb",
				"title": "USB",
				"container": true,
				"volume": true,
				"removable": true
			}
		]
		if populated
		else []
	)
	menu.sources.smb_server = ""
	menu.sources.smb_servers = (
		[{"id": "warmup-smb", "name": "SMB", "host": "warmup.invalid"}] if populated else []
	)
	menu.sources.dlna_server = ""
	menu.sources.dlna_servers = [{"id": "warmup-dlna", "name": "DLNA"}] if populated else []
	menu.server_browser.view = "servers"
	menu.server_browser.busy = false
	menu.server_browser.servers = []
	if populated:
		for provider in ["emby", "jellyfin", "plex", "xbvr", "fnos"]:
			menu.server_browser.servers.append(
				{"id": "warmup-" + provider, "name": provider.capitalize(), "provider": provider}
			)
	menu.refresh()


func _ready() -> void:
	_run.call_deferred()


func prepare(menu: Node3D, page: String) -> void:
	menu._reset_navigation()
	var name := page.trim_suffix("_mono")
	menu.section = 0
	menu._adjustment = ""
	menu._grade_page = int(name.trim_prefix("color")) if name.begins_with("color") else 0
	menu._mode_open = name == "mode"
	menu._subtitle_open = name in ["subtitles", "subtitle_immersive"]
	var popup_names := {
		"info": "info",
		"info_available": "info",
		"stereo": "ipd",
		"stereo_left": "ipd",
		"stereo_tb": "ipd",
		"ipd": "ipd",
		"sync": "sync",
		"queue": "queue",
		"queue_populated": "queue"
	}
	menu._quick_open = (
		"color"
		if name.begins_with("color")
		else ("speed" if name == "quick_speed" else popup_names.get(name, ""))
	)
	menu._state = STATE.duplicate(true)
	menu._state["stereo"] = not page.ends_with("_mono")
	menu._state["packed_file"] = name == "playback_alpha"
	menu._state["packed_alpha"] = name == "playback_alpha"
	menu._state["alpha_enabled"] = name == "playback_alpha"
	menu._state["top_bottom"] = name == "stereo_tb"
	menu._state["capabilities_available"] = name == "info_available"
	menu._state["viewing_eye"] = 1 if name == "stereo_left" else 0
	menu._state["geometry"] = 1 if name in ["subtitle_immersive", "playback_alpha"] else 0
	if name == "queue_populated":
		menu._state["queue_items"] = [{"uri": "warmup://synthetic", "title": "Immivio synthetic"}]
	if name in ["audio", "subtitle_immersive", "subtitles"]:
		menu._state["audio_options"] = [{"id": 1, "value": 1, "label": "Synthetic audio"}]
		menu._state["subtitle_options"] = [
			{"id": 1, "codec": "subrip", "title": "Synthetic subtitle"}
		]
		menu._state["audio_available"] = true
		menu._state["audio_track_id"] = 1
		menu._state["text_subtitle_tracks"] = 1
	if name == "bookmarks":
		menu._state["bookmark_scope"] = "warmup://synthetic"
		menu._state["bookmarks"] = [{"id": "synthetic", "position_ms": 10000}]
		menu.bookmarks.opened = true
		menu.bookmarks.scope = "warmup://synthetic"
	menu._draw()


func _run() -> void:
	var target := SubViewport.new()
	target.size = Vector2i(256, 192)
	target.own_world_3d = true
	target.transparent_bg = true
	target.msaa_3d = Viewport.MSAA_DISABLED
	target.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(target)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 1.8
	camera.position.z = 1
	camera.near = .01
	camera.far = 3
	target.add_child(camera)
	camera.current = true
	# Navigation is available immediately. Warm the four entry surfaces first.
	var library := Library.new()
	library.browse_memory.path = "user://ui_warmup/no_store.cfg"
	library.browse_memory.enabled = false
	library.browse_memory.persist = false
	target.add_child(library)
	library.session_controls_provider = func(): return SESSION_STATE
	library.set_process(false)
	library.position = Vector3.ZERO
	library.visible = true
	for section_id in Library.NAV_ORDER:
		for variant in ["empty", "loading", "populated", "list"]:
			var started := Time.get_ticks_usec()
			prepare_navigation(
				library, section_id, variant in ["populated", "list"], variant == "list"
			)
			if variant == "loading":
				library.status = "Loading…"
				library.server_browser.busy = section_id == Library.Section.MEDIA_SERVER
				library.refresh()
			max_build_us = maxi(max_build_us, Time.get_ticks_usec() - started)
			await RenderingServer.frame_post_draw
			await RenderingServer.frame_post_draw
			navigation_pages_rendered += 1
		navigation_sections_rendered.append(section_id)
	navigation_complete = true
	for tab in LIBRARY_TABS:
		var started := Time.get_ticks_usec()
		prepare_library(library, tab)
		library._hover = {"warmup": library.TEMP_PASSTHROUGH}
		library._update_highlights()
		max_build_us = maxi(max_build_us, Time.get_ticks_usec() - started)
		await RenderingServer.frame_post_draw
		await RenderingServer.frame_post_draw
		library_pages_rendered += 1
	library.free()
	# Spread SVG decoding/texture uploads across startup frames.
	var count := 0
	for key in Icons.PATHS:
		Icons.texture(key)
		count += 1
		if count % 4 == 0:
			await get_tree().process_frame
	var menu := Menu.new()
	target.add_child(menu)
	menu.session_controls_provider = func(): return SESSION_STATE
	menu.set_process(false)
	menu.position = Vector3.ZERO
	menu.visible = true
	for page in PAGES:
		var started := Time.get_ticks_usec()
		prepare(menu, page)
		menu._hover = {"warmup": menu.TEMP_PASSTHROUGH}
		menu._update_highlights()
		max_build_us = maxi(max_build_us, Time.get_ticks_usec() - started)
		# Rendering, rather than creating hidden nodes, warms shader/font variants.
		await RenderingServer.frame_post_draw
		await RenderingServer.frame_post_draw
		pages_rendered += 1
	if is_instance_valid(playback_menu):
		playback_menu.adopt_prepared_layouts(menu)
	target.queue_free()
	complete = true


func snapshot() -> Dictionary:
	return {
		"complete": complete,
		"pages_rendered": pages_rendered,
		"max_build_us": max_build_us,
		"library_pages_rendered": library_pages_rendered,
		"navigation_pages_rendered": navigation_pages_rendered,
		"navigation_sections_rendered": navigation_sections_rendered.duplicate(),
		"navigation_complete": navigation_complete,
		"synthetic_only": true,
		"cpu_readback": false
	}
