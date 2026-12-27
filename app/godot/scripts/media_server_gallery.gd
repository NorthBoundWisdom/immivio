extends RefCounted
## Pass the query to MediaServerBrowser.request("browse", query). Search across
## libraries must not inherit a selected folder or a previous library's filters.
const I18n := preload("res://scripts/i18n.gd")
const Naming := preload("res://scripts/media_naming.gd")


static func search_query(text: String, page := 1, library_id := "") -> Dictionary:
	var term := text.strip_edges().left(200)
	if term.is_empty():
		return {}
	return {
		"q": term,
		"page": maxi(1, page),
		"library_id": library_id,
		"all_libraries": library_id.is_empty()
	}


static func cards(items: Array, libraries: Array = []) -> Array:
	var titles: Dictionary = {}
	for library in libraries:
		if library is Dictionary and library.has("id"):
			titles[library.id] = str(library.get("title", ""))
	var seen: Dictionary = {}
	var result: Array = []
	for item in items:
		if not item is Dictionary or str(item.get("id", "")).is_empty():
			continue
		var key := JSON.stringify([item.id, item.get("source_id", "")])
		if seen.has(key):
			continue
		seen[key] = true
		var title := str(item.get("title", ""))
		var library := str(titles.get(item.get("library_id", ""), item.get("library_title", "")))
		var hint := Naming.from_metadata(str(item.get("basename", title)), item)
		result.append(
			{
				"item": item.duplicate(true),
				"title": title,
				"library": library,
				"layout": hint,
				"subtitle":
				" · ".join(
					[library, str(item.get("year", ""))].filter(
						func(part): return not part.is_empty()
					)
				)
			}
		)
	return result


static func search_page(
	query: Dictionary, response: Dictionary, libraries: Array = []
) -> Dictionary:
	var entries := cards(response.get("entries", []), libraries)
	var scope := (
		I18n.t("All libraries")
		if query.get("all_libraries", false)
		else str(query.get("library_id", ""))
	)
	return {
		"heading": scope + " · " + str(query.get("q", "")),
		"cards": entries,
		"total": int(response.get("total", entries.size())),
		"page": int(query.get("page", 1))
	}
