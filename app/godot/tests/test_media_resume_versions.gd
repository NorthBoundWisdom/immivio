extends SceneTree
const Browser := preload("res://scripts/media_server_browser.gd")
const Menu := preload("res://scripts/library_menu.gd")


func _initialize() -> void:
	preload("res://tests/support/test_result.gd").prepare(self)
	call_deferred("_run")


func _run() -> void:
	var menu := Menu.new()
	root.add_child(menu)
	var platform := preload("res://tests/test_media_servers.gd").Platform.new()
	menu.attach_platform(platform)
	menu.catalog = preload("res://scripts/recent_files.gd").new()
	var legacy := "medialib://srv/scene/movie"
	var first := legacy + "?source=source%2FA"
	var second := legacy + "?source=source%2FB"
	for uri in [legacy, first, second, "medialib://other/scene/movie?source=foreign"]:
		assert(menu.catalog.opened(uri, uri, false))
		menu.catalog.progress(uri, 12000, 120000, false)
	var browser: RefCounted = menu.server_browser
	browser.server = {"id": "srv", "provider": "emby"}
	var resumes: Array = browser._local_resume()
	assert(resumes.size() == 3)
	for item in resumes:
		assert(item.id == "movie", "A source query must never become part of scene_id")
	var version: Dictionary = resumes.filter(func(item): return item.uri == first)[0]
	assert(version.source_id == "source/A")
	var unique: Array = []
	browser._append_unique(unique, resumes)
	assert(
		unique.size() == 3,
		"Versions retain separate identities before the existing one-row home limit"
	)
	browser.choose({"scene": version})
	assert(platform.requests[platform.next].scene_id == "movie")
	assert(platform.requests[platform.next].source_id == "source/A")
	var versions := [
		{
			"id": "movie",
			"uri": first,
			"source_id": "source/A",
			"title": "Version A",
			"version_name": "A"
		},
		{
			"id": "movie",
			"uri": second,
			"source_id": "source/B",
			"title": "Version B",
			"version_name": "B"
		}
	]
	platform.answer(
		platform.next,
		{
			"detail":
			{"id": "movie", "uri": legacy, "title": "Movie", "position_ms": 0, "versions": versions}
		}
	)
	var action: Dictionary = browser.rows().filter(func(row): return row.has("play_scene"))[0]
	assert(
		action.play_scene.uri == first, "Details from a version resume must preselect that version"
	)
	browser.choose(action)
	assert(browser.selection.uri == first and browser.selection.start_ms == -1)
	browser.server.provider = "fnos"
	var remote := {
		"id": "movie",
		"uri": legacy,
		"title": "Movie",
		"position_ms": 42000,
		"server_position": true
	}
	browser.home_data = {"resume": [remote]}
	assert(
		browser._resume_entries()[0].position_ms == 42000,
		"FN Media resumes at the server's cross-device progress"
	)
	for ms in [42000, 0]:
		remote.position_ms = ms
		browser.choose({"scene": remote})
		platform.answer(platform.next, {"detail": remote})
		browser.choose(browser.rows().filter(func(row): return row.has("play_scene"))[0])
		assert(
			browser.selection.start_ms == ms,
			"Server progress, including a reset, overrides stale local history"
		)
	browser.home_data = {"resume": []}
	assert(
		browser._resume_entries().is_empty(),
		"Clearing the server history does not resurrect a local position"
	)
	browser.home_data = {}
	assert(
		not browser._resume_entries().is_empty(),
		"Unavailable server history still allows local resume"
	)
	var episode := {
		"id": "ep3",
		"series_id": "show",
		"uri": "medialib://srv/scene/ep3",
		"title": "S02E03 · Show",
		"position_ms": 65000
	}
	var following := episode.merged(
		{"id": "ep4", "uri": "medialib://srv/scene/ep4", "position_ms": 0}, true
	)
	var other := following.merged(
		{"id": "ep7", "series_id": "other", "uri": "medialib://srv/scene/ep7"}, true
	)
	browser.library_id = "old-library"
	browser.open_home()
	assert(platform.requests[platform.next].library_id.is_empty())
	platform.answer(
		platform.next,
		{
			"capabilities": {"home_layout": "libraries"},
			"resume": [episode, remote],
			"next_up": [following, other],
			"libraries": [{"id": "tv", "title": "TV"}]
		}
	)
	assert(browser.view == "libraries")
	var home_rows: Array = browser.rows()
	assert(home_rows.size() == 4 and home_rows[3].library.id == "tv")
	assert(home_rows[0].title.contains("S02E03") and home_rows[0].detail.contains("1:05"))
	assert(home_rows[1].scene.id == "movie" and home_rows[2].scene.id == "ep7")
	browser.choose(home_rows[0])
	assert(browser.selection.uri == episode.uri and browser.selection.start_ms == 65000)
	browser.choose(home_rows[2])
	assert(browser.selection.uri == other.uri and browser.selection.start_ms == 0)
	for operation in ["filter", "search"]:
		browser.query = {
			"mode": "folders", "parent_id": "season", "parent_type": "Season", "series_id": "series"
		}
		if operation == "filter":
			browser.choose({"category": "genres", "facet": {"id": "Comedy", "name": "Comedy"}})
		else:
			browser.keyboard = "search"
			browser.text = "film"
			browser.action(Browser.ACTION + 26)
		for field in ["mode", "parent_id", "parent_type", "series_id"]:
			assert(not browser.query.has(field), "Leaving a season clears its navigation context")
	browser.server.provider = "emby"
	# A removed version renders its actual source-unavailable status through I18n.t.
	menu.section = Menu.Section.MEDIA_SERVER
	menu.visible = true
	browser.choose({"scene": version})
	platform.answer(
		platform.next, {"detail": {"id": "movie", "uri": legacy, "title": "Movie", "versions": []}}
	)
	assert(menu.status == "Original stream unavailable")
	var i18n := preload("res://scripts/i18n.gd")
	var translations := {"zh": "原始媒体流不可用", "zh_Hant": "無法使用原始串流", "ja": "元のストリームを利用できません"}
	for language in translations:
		i18n.use(language)
		menu.refresh()
		assert(
			menu.text_snapshot().contains(translations[language]),
			"The displayed status is translated in " + language
		)
		assert(not menu.text_snapshot().contains("Original stream unavailable"))
	i18n.use("en")
	var second_part := {
		"id": "disc2",
		"uri": "medialib://srv/scene/disc2",
		"title": "Film Disc 2",
		"movie_uri": legacy,
		"part_number": 2,
		"position_ms": 17000
	}
	var first_part := {"id": "movie", "uri": legacy, "title": "Film Disc 1", "part_number": 1}
	var movie := first_part.merged({"title": "Film", "parts": [first_part, second_part]}, true)
	browser.view = "home"
	browser.entries = [{"uri": "medialib://srv/scene/unrelated", "title": "Another film"}]
	browser.choose({"scene": second_part, "resume": true})
	var requests: Array = browser.pending.keys().filter(
		func(id): return browser.pending[id].get("part_playback", false)
	)
	assert(requests.size() == 1 and platform.requests[requests[0]].scene_id == "movie")
	platform.answer(requests[0], {"detail": movie})
	assert(browser.view == "home", "The background lookup leaves the current library view intact")
	assert(browser.selection.uri == second_part.uri and browser.selection.start_ms == 17000)
	assert(browser.selection.part_index == 1 and browser.selection.parts[0].uri == legacy)
	assert(browser.selection.parts.size() == 2, "Only the selected movie's parts are grouped")
	menu.section = Menu.Section.RECENT
	menu.set_playback_browser(true)
	var before := platform.next
	menu.test_choose({"uri": second_part.uri, "title": "Another cut", "position_ms": 19000})
	assert(
		platform.next == before,
		"A known part can reopen after switching without waiting on the server"
	)
	assert(browser.selection.uri == second_part.uri and browser.selection.part_index == 1)
	assert(browser.selection.start_ms == 19000)
	# A pre-upgrade Jellyfin recent contains neither the original filename nor the multipart marker.
	browser.server = {"id": "jf", "provider": "jellyfin"}
	var old_entry := {
		"uri": "medialib://jf/scene/movie", "title": "Feature film", "position_ms": 8123
	}
	menu.test_choose(old_entry)
	assert(
		(
			platform.requests[platform.next].part_playback
			and platform.requests[platform.next].server_id == "jf"
		)
	)
	assert(
		platform.requests[platform.next].scene_id == "movie",
		"A different server may reuse the same item ID"
	)
	var jf_first := {"id": "movie", "uri": old_entry.uri, "title": "CD1", "part_number": 1}
	var jf_second := {
		"id": "disc2", "uri": "medialib://jf/scene/disc2", "title": "CD2", "part_number": 2
	}
	var jf_movie := jf_first.merged(
		{"title": old_entry.title, "parts": [jf_first, jf_second]}, true
	)
	platform.answer(platform.next, {"detail": jf_movie})
	assert(browser.selection.uri == old_entry.uri and browser.selection.start_ms == 8123)
	assert(
		browser.selection.parts[1].uri == jf_second.uri, "Legacy entries recover the server's parts"
	)
	browser.cancel()
	menu.free()
	platform.free()
	preload("res://tests/support/test_result.gd").finish(self, 0)
