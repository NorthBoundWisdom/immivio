extends SceneTree
const Queue := preload("res://scripts/playback_queue.gd")
const Main := preload("res://scripts/main.gd")
const Menu := preload("res://scripts/player_menu.gd")
const Memory := preload("res://scripts/file_mode_memory.gd")
const HostTest := preload("res://tests/test_player_menu.gd")
const SubtitleState := preload("res://scripts/mpv_subtitle_state.gd")
var checks := 0
var failures: Array[String] = []
var directory := ProjectSettings.globalize_path("res://../../build/tests/godot/playback-tools")


class Host:
	extends HostTest.Host
	var reject_sync := false

	func set_mpv_sync(id: int, sub: int, audio: int) -> bool:
		calls.append(["sync", id, sub, audio])
		return not reject_sync

	func pick_local_subtitle() -> int:
		return 91

	func cancel_local_subtitle_pick(_id: int) -> void:
		pass

	func add_mpv_subtitle(id: int, uri: String) -> bool:
		calls.append(["add_subtitle", id, uri])
		return true


func check(ok: bool, message: String) -> void:
	checks += 1
	if not ok:
		failures.append(message)


func _initialize() -> void:
	if not preload("res://tests/support/test_result.gd").prepare(self):
		return
	_run.call_deferred()


func _run() -> void:
	DirAccess.make_dir_recursive_absolute(directory)
	var queue := Queue.new()
	var entries := [
		{"uri": "file:///a.mp4", "title": "A", "metadata": {"basename": "a.mp4"}},
		{"uri": "smb://b.mp4", "title": "B"},
		{"uri": "smb://c.mp4", "title": "C"}
	]
	queue.replace(entries)
	entries[0].metadata.basename = "changed"
	check(queue.items[0].metadata.basename == "a.mp4", "Queue owns a copy of source metadata")
	queue.append(
		[
			entries[0],
			{"uri": "bad://a"},
			{"uri": "cloud://retired-account/video.mp4"},
			{"uri": "file:///invalid.mp4", "metadata": 7}
		]
	)
	check(queue.items.size() == 3, "Queue deduplicates and rejects invalid entries")
	check(
		(
			queue.adjacent("file:///a.mp4", 1).uri == "smb://b.mp4"
			and queue.adjacent("smb://c.mp4", 1).is_empty()
		),
		"Sequential queue ends without implicit wrapping"
	)
	queue.configure("queue_shuffle", true, "file:///a.mp4")
	var traversal := queue._order.duplicate()
	queue.configure("queue_loop", true)
	check(queue._order == traversal, "Loop toggle preserves the shuffled traversal")
	check(
		queue.adjacent(traversal.back(), 1, queue.loop).uri == traversal.front(),
		"Loop wraps the final shuffled entry"
	)
	check(
		queue.adjacent(traversal.back(), 1).is_empty(),
		"Manual next retains its boundary when loop is on"
	)
	queue.configure("queue_loop", false)
	var single := Queue.new()
	single.replace([entries[0]])
	check(
		single.adjacent("file:///a.mp4", 1, true).uri == "file:///a.mp4",
		"A one-item queue can repeat"
	)
	single.clear()
	check(
		single.adjacent("file:///a.mp4", 1, true).is_empty(), "An empty repeating queue stays empty"
	)
	var seen := {}
	var uri := "file:///a.mp4"
	while not uri.is_empty():
		seen[uri] = true
		uri = str(queue.adjacent(uri, 1).get("uri", ""))
	check(
		seen.size() == 3,
		"Shuffle starts with the current video, visits each remaining entry and ends"
	)
	queue.configure("queue_shuffle", false)
	queue.move(2, -1)
	check(queue.items[1].uri == "smb://c.mp4", "Move changes sequence")
	queue.remove(1)
	queue.move(-1, 1)
	queue.remove(99)
	check(queue.items.size() == 2, "Remove and invalid edit boundaries are safe")
	queue.clear()
	check(queue.adjacent("file:///a.mp4", 1).is_empty(), "Cleared queue cannot advance")
	queue.anchor = "file:///still-playing.mp4"
	queue.append(entries)
	check(
		queue.adjacent(queue.anchor, 1).uri == "file:///a.mp4",
		"Newly added queue follows a current video outside the list"
	)
	var large: Array = []
	for i in 510:
		large.append({"uri": "file:///queue-%d.mp4" % i, "title": str(i)})
	queue.replace(large)
	check(queue.items.size() == Queue.LIMIT, "Queue limits excessive source lists to 500 entries")
	queue.replace(queue.items)
	check(
		queue.items.size() == Queue.LIMIT,
		"Replacing a queue from its own snapshot preserves entries"
	)
	var config := ConfigFile.new()
	config.set_value("ui", "language", "en")
	config.set_value("appearance", "background", "dark")
	config.set_value("playback", "queue_autoplay", false)
	config.set_value("playback", "queue_repeat", true)
	config.save(directory.path_join("settings.cfg"))
	var main := Main.new()
	main.settings_path = directory.path_join("settings.cfg")
	root.add_child(main)
	main.set_process(false)
	main.video.set_process(false)
	main.report_timer.stop()
	var host := Host.new()
	main.video.platform = host
	main.video.mode_memory = Memory.new(directory.path_join("modes"))
	main.video.open_local("file:///timing-a.mp4", "A")
	check(
		(
			main.video.set_sync_delay("subtitle_delay_ms", 750)
			and main.video.set_sync_delay("audio_delay_ms", -250)
		),
		"Both timing controls reach native adapter"
	)
	main.video.commit_sync()
	host.reject_sync = true
	check(
		not main.video.set_sync_delay("audio_delay_ms", 400) and main.video.audio_delay_ms == -250,
		"Rejected native timing request leaves current timing intact"
	)
	host.reject_sync = false
	check(
		(
			not main.video.set_sync_delay("subtitle_delay_ms", NAN)
			and not main.video.set_sync_delay("audio_delay_ms", 10001)
		),
		"Timing rejects invalid values"
	)
	main.video.open_local("file:///timing-b.mp4", "B")
	check(
		main.video.subtitle_delay_ms == 0 and main.video.audio_delay_ms == 0,
		"New video does not inherit another video's timing"
	)
	main.video.open_local("file:///timing-a.mp4", "A")
	check(
		main.video.subtitle_delay_ms == 750 and main.video.audio_delay_ms == -250,
		"Reopening video restores both timing offsets"
	)
	main.video.pick_external_subtitle()
	main.video._on_subtitle_selected(
		JSON.stringify({"state": "selected", "picker_request": 90, "uri": "content://wrong"})
	)
	check(
		main.video._pending_external_uri.is_empty(),
		"Stale picker selection cannot attach a subtitle"
	)
	main.video._on_subtitle_selected(
		JSON.stringify(
			{"state": "selected", "picker_request": 91, "uri": "content://subtitles/new.srt"}
		)
	)
	main.video.media.state = "paused"
	main.video.test_step(0)
	check(
		(
			main.video._subtitle_loading
			and host.calls.any(func(call): return call[0] == "add_subtitle")
		),
		"Manual document selection dispatches import for the current video"
	)
	main.video._on_subtitle_import(
		7, JSON.stringify({"state": "queued", "command": 5, "uri": "content://subtitles/new.srt"})
	)
	check(
		main.video.external_subtitle_uri.is_empty(),
		"Queued import is not saved before MPV confirms it"
	)
	main.video._on_state(
		7,
		JSON.stringify(
			{
				"state": "paused",
				"details": {"subtitle_import_command": 5, "subtitle_import_error": ""}
			}
		)
	)
	check(
		main.video.external_subtitle_uri == "content://subtitles/new.srt",
		"Successful MPV import saves the chosen subtitle per video"
	)
	main.video._subtitle_loading = true
	main.video._subtitle_import_command = 0
	main.video._subtitle_import_floor = 5
	main.video._subtitle_requested_uri = "content://subtitles/revised.srt"
	main.video._on_state(
		7,
		JSON.stringify(
			{
				"state": "paused",
				"details": {"subtitle_import_command": 6, "subtitle_import_error": ""}
			}
		)
	)
	check(
		(
			main.video.external_subtitle_uri == "content://subtitles/revised.srt"
			and not main.video._subtitle_loading
		),
		"Import confirmation survives a lost superseded-generation callback"
	)
	main.video._subtitle_loading = true
	main.video._on_subtitle_import(
		7,
		JSON.stringify({"state": "queued", "command": 7, "uri": "content://subtitles/broken.srt"})
	)
	main.video._on_state(
		7,
		JSON.stringify(
			{
				"state": "paused",
				"details":
				{"subtitle_import_command": 7, "subtitle_import_error": "Invalid subtitle"}
			}
		)
	)
	check(
		(
			main.video.external_subtitle_uri == "content://subtitles/revised.srt"
			and not main.video._subtitle_loading
			and main.video.media.state == "paused"
		),
		"Failed import keeps the previous association and playback session"
	)
	main.video.forget_external_subtitle()
	check(
		main.video.mode_memory.lookup(main.video.local_uri).external_subtitle_uri.is_empty(),
		"Forgetting subtitle clears its saved association"
	)
	var cue_state := SubtitleState.new()
	cue_state.select(-1)
	var pair := {"session_id": 7, "generation": 1, "source_epoch": 2, "mpv_source_handle": 9}
	for delay in [0.75, -0.25]:
		cue_state.clear(true)
		cue_state.set_delay(delay)
		var snapshot := {
			"session_id": 7,
			"sequence": 1,
			"generation": 1,
			"source_epoch": 2,
			"mpv_source_handle": 9,
			"track_id": "3",
			"timeline_valid": true,
			"age_ms": 20,
			"command_id": 4,
			"required_command_id": 4,
			"start_seconds": "1",
			"end_seconds": "2",
			"position_seconds": str(1.5 + delay),
			"subtitle_delay_seconds": str(delay),
			"text": "Synced"
		}
		check(
			cue_state.observe(snapshot, 7, pair) and cue_state.text == "Synced",
			"Cue clock accounts for positive and negative subtitle delay"
		)
		snapshot.sequence = 2
		snapshot.position_seconds = str(2.1 + delay)
		cue_state.observe(snapshot, 7, pair)
		check(cue_state.text.is_empty(), "Shifted cue expires at its adjusted end time")
	main.video_menu.test_activate(Menu.SYNC_SETTINGS)
	check(
		(
			main.video_menu.popup_snapshot().quick_open == "sync"
			and main.video_menu.choices.sliders.size() == 2
		),
		"Synchronization menu exposes separate timing sliders"
	)
	main.video_menu.test_activate(Menu.SUBTITLE_DELAY_RESET)
	check(
		main.video.subtitle_delay_ms == 0 and main.video.audio_delay_ms == -250,
		"Subtitle reset leaves audio offset intact"
	)
	main.video_queue = [
		{"uri": "file:///timing-a.mp4", "title": "A"}, {"uri": "file:///next.mp4", "title": "Next"}
	]
	main.video_menu.test_activate(Menu.QUEUE_SETTINGS)
	check(
		(
			main.video_menu.popup_snapshot().quick_open == "queue"
			and main.video_menu.queue_menu.actions.values().has("queue_play_1")
		),
		"Queue panel renders editable entries"
	)
	main.video.test_set_waiting_for_frame(false)
	main.video.media.state = "ended"
	main.video.media.last_pair = {
		"contract_version": 2,
		"session_id": 7,
		"slot_token": 1,
		"source_epoch": 2,
		"frame_id": 8,
		"pts_us": 9000000
	}
	main.video.media.playback = {
		"eof_source_resolved": true,
		"eof_pair_post_draw": false,
		"eof_presented_slot": 1,
		"eof_source_ticket": {"source_epoch": 2, "frame_id": 8, "pts_us": 9000000}
	}
	var before := host.calls.size()
	main._advance_queue(7, "file:///timing-a.mp4")
	check(host.calls.size() == before, "Auto-play waits until final frame has been drawn")
	main.video.media.playback.eof_pair_post_draw = true
	main.video.loop_enabled = true
	main._advance_queue(7, "file:///timing-a.mp4")
	check(
		main.video.local_uri == "file:///timing-a.mp4",
		"Single-video loop takes precedence over queue auto-play"
	)
	main.video.loop_enabled = false
	main._on_native_presence_changed(false, "proximity")
	main._advance_queue(6, "file:///timing-a.mp4")
	check(
		main.video.local_uri == "file:///timing-a.mp4",
		"Stale EOF callback cannot advance a new session"
	)
	main._advance_queue(7, "file:///timing-a.mp4")
	check(
		(
			not main.wearer_present
			and main.video.local_uri == "file:///next.mp4"
			and host.calls.filter(func(call): return call[0] == "open").back()[2] == 0
		),
		"Confirmed EOF opens the next video from zero despite reported absence and legacy autoplay settings"
	)
	main._on_native_presence_changed(true, "proximity")
	main._on_player_setting("queue_shuffle", true)
	main._on_player_setting("queue_loop", true)
	check(main.playback_queue.loop, "Queue loop setting reaches the active queue")
	var loop_saved := ConfigFile.new()
	loop_saved.load(main.settings_path)
	check(loop_saved.get_value("playback", "queue_loop", false), "Queue loop preference persists")
	main._on_player_setting("queue_loop", false)
	main._queue_action("queue_play_0")
	check(
		main.playback_queue._order.front() == main.video.local_uri,
		"Manual queue selection starts a complete shuffle traversal"
	)
	main._queue_action("queue_remove_0")
	check(main.video_queue.size() == 1, "Queue UI removal edits the live queue")
	main.playback_queue.custom = true
	main._save_queue()
	var restored := ConfigFile.new()
	restored.load(main.settings_path)
	check(
		(
			restored.get_value("playback", "queue").size() == 1
			and restored.get_value("playback", "custom_queue")
		),
		"Edited queue persists separately from playback session"
	)
	var buttons: Array = main.video_menu.controls_snapshot().filter(
		func(button): return button.enabled and button.node.visible
	)
	for i in buttons.size():
		for j in range(i + 1, buttons.size()):
			check(
				not buttons[i].rect.intersects(buttons[j].rect),
				"Queue controls have distinct ray targets"
			)
	main.video.open_local("file:///next.mp4", "Next")
	set_confirmed_eof(main)
	main._on_video_changed()
	main._on_video_changed()
	# The same completed single entry reopens at zero when repeat is enabled.
	main._on_player_setting("queue_loop", true)
	main._advance_queue(7, "file:///next.mp4")
	check(
		(
			main.video.local_uri == "file:///next.mp4"
			and host.calls.filter(func(call): return call[0] == "open").back()[2] == 0
		),
		"A completed one-item queue repeats from zero"
	)
	main._on_player_setting("queue_loop", false)
	set_confirmed_eof(main)
	main._queue_end_key = ""
	main._on_video_changed()
	await process_frame
	check(
		(
			main.video.local_uri.is_empty()
			and main.library_menu.visible
			and not main.video_menu.visible
		),
		"Final queue EOF closes playback and returns to files without repeating"
	)
	var closed := host.calls.filter(func(call): return call[0] == "close").size()
	main._advance_queue(7, "file:///next.mp4")
	check(
		host.calls.filter(func(call): return call[0] == "close").size() == closed,
		"Repeated EOF callback cannot close another session"
	)
	test_movie_parts(main, host)
	main.queue_free()
	await process_frame
	for failure in failures:
		push_error(failure)
	print("Playback tools checks: %d, failures: %d" % [checks, failures.size()])
	preload("res://tests/support/test_result.gd").finish(self, 0 if failures.is_empty() else 1)


func set_confirmed_eof(main: Node3D) -> void:
	main.video.test_set_waiting_for_frame(false)
	main.video.requested_play = true
	main.video.media.state = "ended"
	main.video.media.last_pair = {
		"contract_version": 2,
		"session_id": 7,
		"slot_token": 1,
		"source_epoch": 2,
		"frame_id": 8,
		"pts_us": 9000000
	}
	main.video.media.playback = {
		"eof_source_resolved": true,
		"eof_pair_post_draw": true,
		"eof_presented_slot": 1,
		"eof_source_ticket": {"source_epoch": 2, "frame_id": 8, "pts_us": 9000000}
	}


func test_movie_parts(main: Node3D, host: Host) -> void:
	var platform := preload("res://tests/test_media_servers.gd").Platform.new()
	var menu: Node3D = main.library_menu
	menu.attach_platform(platform)
	menu.section = menu.Section.MEDIA_SERVER
	var browser: RefCounted = menu.server_browser
	browser.server = {"id": "srv"}
	var first := {"id": "1", "uri": "medialib://srv/scene/1", "title": "Film", "position_ms": 9000}
	var second := {"id": "2", "uri": "medialib://srv/scene/2", "title": "CD2", "position_ms": 4000}
	var third := {"id": "3", "uri": "medialib://srv/scene/3", "title": "CD3"}
	var following := {"id": "4", "uri": "medialib://srv/scene/4", "title": "Other film"}
	first.part_number = 1
	second.part_number = 2
	third.part_number = 10
	browser.entries = [third, following]
	browser.choose({"scene": third})
	var detail := third.merged(
		{"parts": [first, second, third], "markers": [{"title": "Chapter", "position_ms": 1200}]}
	)
	platform.answer(platform.next, {"detail": detail})
	var rows: Array = browser.rows().filter(func(row): return row.has("play_scene"))
	check(rows.size() == 3, "The detail page offers each movie part")
	for i in rows.size():
		check(
			str(rows[i].title).begins_with("Part %d" % [1, 2, 10][i]),
			"Labels retain the disc number when numbers are missing"
		)
	main.playback_queue.custom = false
	menu.test_choose(browser.rows().filter(func(row): return row.has("marker"))[0])
	check(
		(
			main.video.local_uri == third.uri
			and host.calls.filter(func(call): return call[0] == "open").back()[2] == 1200
		),
		"Chapters still target the primary item after sorting the parts"
	)
	menu.test_choose(rows[1])
	check(
		main.video_queue.size() == 2 and main.video_queue[0].uri == second.uri,
		"Selected part occupies the original poster's queue position"
	)
	check(
		(
			main.video.local_uri == second.uri
			and host.calls.filter(func(call): return call[0] == "open").back()[2] == 4000
		),
		"Direct CD2 selection uses CD2's resume position"
	)
	set_confirmed_eof(main)
	main._advance_queue(7, second.uri)
	check(main.video.local_uri == third.uri, "Selecting CD2 continues directly to CD3")
	menu.test_choose(rows[0])
	check(main.video.local_uri == first.uri, "CD1 can be selected again")
	main._on_player_setting("queue_shuffle", true)
	for next in [second, third, following]:
		set_confirmed_eof(main)
		main._advance_queue(7, main.video.local_uri)
		check(
			(
				main.video.local_uri == next.uri
				and host.calls.filter(func(call): return call[0] == "open").back()[2] == 0
			),
			"Confirmed EOF opens %s from zero" % next.title
		)
	# Reopening from the queue can provide only the URI and title, even after playing a part.
	main._on_player_setting("queue_shuffle", false)
	main.playback_queue.custom = true
	var reopened_queue: Array[Dictionary] = [
		{"uri": first.uri, "title": first.title},
		{"uri": following.uri, "title": following.title},
	]
	main.video_queue = reopened_queue
	main._queue_action("queue_play_0")
	main._queue_action("queue_play_1")
	check(main.video.local_uri == following.uri, "Another film can interrupt the multipart movie")
	main._queue_action("queue_play_0")
	check(main.video.local_uri == first.uri, "CD1 reopens from the queue using its URI")
	set_confirmed_eof(main)
	main._advance_queue(7, first.uri)
	check(
		main.video.local_uri == second.uri,
		"After returning to CD1, EOF opens CD2 ahead of the queue"
	)
	check(
		main.playback_queue.saved_entries()[0].metadata.get("movie_uri") == third.uri,
		"The saved queue retains the primary movie identity for a later restart"
	)
	# An older saved queue has no movie identity or playback cache yet.
	var legacy := {"id": "legacy", "uri": "medialib://srv/scene/legacy", "title": "Older film"}
	var legacy_next := {"id": "legacy-2", "uri": "medialib://srv/scene/legacy-2", "title": "CD2"}
	var legacy_detail := legacy.merged({"parts": [legacy, legacy_next]})
	var restored_queue: Array[Dictionary] = [
		legacy, {"uri": "file:///interruption.mp4", "title": "Other video"}
	]
	main.video_queue = restored_queue
	browser.server.provider = "jellyfin"
	main._queue_action("queue_play_0")
	var old_request: int = platform.next
	check(
		platform.requests[old_request].get("scene_id") == legacy.id,
		"A legacy queue requests the server movie"
	)
	main._queue_action("queue_play_1")
	platform.answer(old_request, {"detail": legacy_detail})
	check(
		main.video.local_uri == "file:///interruption.mp4",
		"A late lookup cannot replace the new video"
	)
	main._queue_action("queue_play_0")
	browser.receive(platform.next, "null")
	check(
		not browser.queue_part_lookup_pending() and main.video.local_uri == legacy.uri,
		"An invalid parts reply opens the requested item and releases the queue"
	)
	main._queue_action("queue_play_0")
	platform.answer(platform.next, {"detail": legacy_detail})
	check(main.video.local_uri == legacy.uri, "The current lookup opens the requested first part")
	set_confirmed_eof(main)
	main._advance_queue(7, legacy.uri)
	check(
		main.video.local_uri == legacy_next.uri, "The restored queue continues its multipart movie"
	)
	# Background queue lookups stay independent of active library browsing and library opens.
	var slow := {"id": "slow", "uri": "medialib://srv/scene/slow", "title": "Slow film"}
	var slow_next := {"id": "slow-2", "uri": "medialib://srv/scene/slow-2", "title": "CD2"}
	var slow_detail := slow.merged({"parts": [slow, slow_next]})
	var concurrent_queue: Array[Dictionary] = [
		slow, {"uri": "file:///after.mp4", "title": "After video"}
	]
	main.video_queue = concurrent_queue
	browser.browse()
	var browse_id: int = platform.next
	main._queue_action("queue_play_0")
	var queue_lookup_id: int = platform.next
	check(
		browser.pending.has(browse_id) and not (browse_id in platform.cancelled),
		"Queue part lookups do not cancel an active library browse request"
	)
	browser.cancel()
	check(
		browser.queue_part_lookup_pending(),
		"Cancelling library browsing does not drop a pending queue part lookup"
	)
	platform.answer(queue_lookup_id, {"detail": slow_detail})
	check(
		main.video.local_uri == slow.uri,
		"Pending queue lookup still resolves after library browsing is cancelled"
	)
	# Choosing a video from the library cancels any pending queue lookup so EOF auto-advance works.
	var pending_item := {"id": "pend", "uri": "medialib://srv/scene/pend", "title": "Pending film"}
	var pending_queue: Array[Dictionary] = [
		pending_item, {"uri": "file:///after.mp4", "title": "After video"}
	]
	main.video_queue = pending_queue
	main._queue_action("queue_play_0")
	check(browser.queue_part_lookup_pending(), "Queue lookup is pending before library selection")
	main._on_library_chosen("file:///picked.mp4", "Picked")
	check(
		not browser.queue_part_lookup_pending(),
		"Opening a video from the library cancels any pending queue part lookup"
	)
	# Reopening a cached multipart item from the queue preserves local resume over server_position.
	var synced := {
		"id": "sync1",
		"uri": "medialib://srv/scene/sync1",
		"title": "Synced",
		"part_number": 1,
		"server_position": true,
		"position_ms": 5000
	}
	var synced_2 := {
		"id": "sync2", "uri": "medialib://srv/scene/sync2", "title": "CD2", "part_number": 2
	}
	browser._prepare_parts(synced.merged({"parts": [synced, synced_2]}, true))
	main.video.recent_files.opened(synced.uri, "Synced", true, synced.uri)
	main.video.recent_files.progress(synced.uri, 25000, 120000)
	var synced_queue: Array[Dictionary] = [{"uri": synced.uri, "title": "Synced"}]
	main.video_queue = synced_queue
	main._queue_action("queue_play_0")
	check(
		(
			main.video.local_uri == synced.uri
			and host.calls.filter(func(call): return call[0] == "open").back()[2] == 25000
		),
		"Queue playback uses local resume instead of a cached server_position"
	)
	main._queue_action("queue_add")
	menu.section = menu.Section.MEDIA_SERVER
	menu.test_choose(rows[1])
	check(
		menu.visible and not main.playback_queue.find(second.uri).is_empty(),
		"Adding a Jellyfin part keeps the browser open for the next selection"
	)
	menu.section = menu.Section.LOCAL
	menu.test_choose({"uri": "file:///more.mp4", "title": "Another video"})
	check(
		menu.visible and not main.playback_queue.find("file:///more.mp4").is_empty(),
		"Adding a local file also preserves the queue picker"
	)
	main._queue_action("queue_done")
	menu.attach_platform(null)
	platform.free()
