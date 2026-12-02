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
	browser.cancel()
	menu.free()
	platform.free()
	preload("res://tests/support/test_result.gd").finish(self, 0)
