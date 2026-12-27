extends RefCounted
## Shared validation for disk preferences and UI input.
const STEPS := [1, 2, 5, 10, 15, 20, 30, 60]
const VOLUME_MIN := 0.0
const VOLUME_MAX := 130.0
const VOLUME_DEFAULT := 100.0
const VOLUME_STEP := 5.0


static func speed(value: Variant) -> float:
	return (
		clampf(float(value), 0.25, 3.0)
		if (value is float or value is int) and is_finite(float(value))
		else 1.0
	)


static func volume(value: Variant) -> float:
	return (
		clampf(float(value), VOLUME_MIN, VOLUME_MAX)
		if (value is float or value is int) and is_finite(float(value))
		else VOLUME_DEFAULT
	)


static func seek_step(value: Variant) -> int:
	return (
		int(value)
		if (
			(value is int or value is float)
			and is_finite(float(value))
			and float(value) == int(value)
			and int(value) in STEPS
		)
		else 10
	)


static func transparency(value: Variant) -> float:
	return (
		clampf(float(value), 0.0, 80.0)
		if (value is float or value is int) and is_finite(float(value))
		else 0.0
	)
