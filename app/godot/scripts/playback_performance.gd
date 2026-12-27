extends RefCounted
## Refresh matching and performance hysteresis have no device IO here.
const REFRESH_SETTLE_MS := 1500
const POWER_SETTLE_MS := 3000
var wanted_rate := -1.0
var rate_since := 0
var applied_rate := 0.0
var high := false
var low_since := -1
var protected_video := ""
var refresh_overloaded := false
var _load_since := -1
var _load_sample_at := -1
var _load_seen_menu := false


func check_refresh_load(
	video_key: String, target: float, actual: float, playing: bool, menu: bool, now: int
) -> bool:
	if video_key != protected_video:
		protected_video = video_key
		refresh_overloaded = false
		_load_since = -1
		_load_seen_menu = false
		_load_sample_at = -1
	if not playing or target < 119.5 or not is_finite(actual) or actual <= 0:
		_load_since = -1
		_load_seen_menu = false
		return refresh_overloaded
	if _load_sample_at >= 0 and now - _load_sample_at < 1000:
		return refresh_overloaded
	_load_sample_at = now
	if actual >= target * 0.8:
		_load_since = -1
		_load_seen_menu = false
	else:
		_load_seen_menu = _load_seen_menu or menu
		if _load_since < 0:
			_load_since = now
		elif now - _load_since >= (10000 if _load_seen_menu else 5000):
			refresh_overloaded = true
	return refresh_overloaded


static func video_rate(fps: float, available: Array, cap: float) -> float:
	if not is_finite(fps) or fps < 10 or fps > 130:
		return 0.0
	var rates: Array = available.filter(
		func(r): return (r is int or r is float) and is_finite(float(r)) and float(r) >= 71.5
	)
	rates.sort()
	if rates.is_empty():
		return 0.0
	var top := float(rates.back())
	rates = rates.filter(func(r): return float(r) <= cap + 0.5)
	for rate in rates:
		var repeats := roundf(float(rate) / fps)
		if repeats >= 1 and absf(float(rate) - repeats * fps) <= float(rate) * 0.005:
			return float(rate)
	return float(rates[-1]) if not rates.is_empty() and (cap > 90.5 or cap >= top - 0.5) else 0.0


func tick(demand: bool, rate: float, now_ms: int) -> Dictionary:
	var changes := {}
	if demand:
		low_since = -1
		if not high:
			high = true
			changes["high"] = true
	elif high:
		if low_since < 0:
			low_since = now_ms
		elif now_ms - low_since >= POWER_SETTLE_MS:
			high = false
			low_since = -1
			changes["high"] = false
	if not is_equal_approx(rate, wanted_rate):
		wanted_rate = rate
		rate_since = now_ms
	elif now_ms - rate_since >= REFRESH_SETTLE_MS and not is_equal_approx(rate, applied_rate):
		applied_rate = rate
		changes["rate"] = rate
	return changes
