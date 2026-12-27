extends RefCounted


## Bound each group's visual span; chaining adjacent points cannot collapse the whole timeline.
static func groups(
	markers: Array, duration_ms: int, width: float, pitch: float = 0.05, center_x: float = 0.0
) -> Array:
	var result: Array = []
	if duration_ms <= 0:
		return result
	for marker in markers:
		var time := int(marker.position_ms)
		if time < 0 or time >= duration_ms:
			continue
		var x := center_x - width / 2 + width * float(time) / duration_ms
		if result.is_empty() or x - float(result.back().first_x) >= pitch:
			result.append({"first_x": x, "x": x, "markers": [marker]})
		else:
			result.back().markers.append(marker)
	return result


## Keep chapter ticks separate from editable, clustered bookmarks.
static func chapter_ticks(points: Array, duration_ms: int, width: float, center_x := 0.0) -> Array:
	var ticks: Array = []
	if duration_ms <= 0 or width <= 0:
		return ticks
	for point in points:
		var ms := int(point.position_ms)
		if ms <= 0 or ms >= duration_ms:
			continue
		ticks.append(
			{
				"id": point.id,
				"x": center_x + width * (float(ms) / duration_ms - 0.5),
				"position_ms": ms
			}
		)
	return ticks
