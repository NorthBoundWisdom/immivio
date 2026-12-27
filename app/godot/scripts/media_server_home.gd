extends RefCounted
## Pure home presentation for Emby, Jellyfin and fnOS. Merge home_latest into
## home only for the active server and generation. A failed row leaves others usable.
const I18n := preload("res://scripts/i18n.gd")
const HERO_SLIDES := 8
const HERO_ROTATE_MS := 8000
var home_data := {}
var hero_index := 0
var next_rotation := 0


func update(data: Dictionary, now_ms := 0) -> void:
	home_data = data.duplicate(true)
	hero_index = 0
	next_rotation = now_ms + HERO_ROTATE_MS


func latest() -> Array:
	var result := []
	var sections: Variant = home_data.get("latest", [])
	if not sections is Array:
		return result
	for section in sections:
		if (
			not section is Dictionary
			or not section.get("library") is Dictionary
			or not section.get("items") is Array
		):
			continue
		var items: Array = section.items.filter(
			func(item):
				return (
					item is Dictionary
					and not str(item.get("id", "")).is_empty()
					and item.get("type") != "CollectionFolder"
				)
		)
		if not items.is_empty():
			result.append({"library": section.library, "items": items})
	return result


func rows() -> Array:
	var result := []
	for pair in [
		["libraries", "Libraries"], ["resume", "Continue watching"], ["recent", "Recently added"]
	]:
		var items: Variant = home_data.get(pair[0], [])
		if items is Array and not items.is_empty():
			result.append({"key": pair[0], "label": I18n.t(pair[1]), "items": items})
	for group in latest():
		result.append(
			{
				"key": "latest:" + str(group.library.get("id", "")),
				"label": I18n.t("Latest") + " · " + str(group.library.get("title", "")),
				"library": group.library,
				"items": group.items
			}
		)
	return result.duplicate(true)


static func _has_backdrop(item: Dictionary) -> bool:
	return item.get("image_variants") is Dictionary and item.image_variants.has("Backdrop")


## Round robin avoids letting one busy library fill the whole banner.
func slides() -> Array:
	var result := []
	var seen := {}
	var lists := []
	for section in latest():
		lists.append(section.items.filter(_has_backdrop))
	var index := 0
	while result.size() < HERO_SLIDES and lists.any(func(items): return items.size() > index):
		for items in lists:
			if index >= items.size() or seen.has(items[index].id):
				continue
			seen[items[index].id] = true
			result.append(items[index])
			if result.size() == HERO_SLIDES:
				break
		index += 1
	return result


static func backdrop(item: Dictionary, failed: Array = []) -> Dictionary:
	var variants: Dictionary = item.get("image_variants", {})
	for type in ["Backdrop", "Thumb", "Primary"]:
		if type not in failed and variants.get(type) is Dictionary:
			return {
				"id": item.id,
				"has_cover": true,
				"cover_image":
				variants[type].merged({"max_width": 512 if type == "Primary" else 1024}, true)
			}
	return {}


func featured(now_ms: int, direction := 0, paused := false) -> Dictionary:
	var items := slides()
	if items.is_empty():
		return {}
	if direction != 0 or (not paused and now_ms >= next_rotation):
		hero_index = posmod(hero_index + (direction if direction != 0 else 1), items.size())
		next_rotation = now_ms + HERO_ROTATE_MS
	var item: Dictionary = items[hero_index]
	return {
		"item": item.duplicate(true),
		"picture": backdrop(item),
		"index": hero_index,
		"count": items.size()
	}
