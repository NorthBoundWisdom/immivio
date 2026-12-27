extends RefCounted

const NAMES := ["Standard", "Enhanced", "High", "×1.33", "×1.5"]
const SCALES := [1.0, 1.1, 1.25, 4.0 / 3.0, 1.5]
## -1 follows the device tier: Standard on low-end GPUs, Enhanced elsewhere.
const AUTO := -1
const DEFAULT := AUTO
const TIER_DEFAULT := 1
const MSAA := [
	Viewport.MSAA_DISABLED, Viewport.MSAA_2X, Viewport.MSAA_4X, Viewport.MSAA_4X, Viewport.MSAA_4X
]
const FLAT_MSAA := MSAA
const SHARPNESS := [0.0, 0.2, 0.4, 0.6]
const SHARPNESS_NAMES := ["Off", "Low", "Medium", "High"]
const DEFAULT_SHARPNESS := 0.0
## Video output width: -1 follows the device tier, 0 keeps the source size.
const AUTO_OUTPUT := -1
## XR2 Gen1 class GPUs (Quest 2/Pro, PICO Neo3/4) lack the bandwidth to resample 8K60
## RGBA per eye pixel; 4K output and no sharpening keep their frame rate.
const LOW_END_OUTPUT_WIDTH := 4096


static func load_quality(settings: ConfigFile) -> int:
	if settings.has_section_key("video", "display_quality"):
		return clampi(int(settings.get_value("video", "display_quality")), AUTO, SCALES.size() - 1)
	if settings.has_section_key("video", "render_scale"):
		var scale := float(settings.get_value("video", "render_scale"))
		return 0 if scale <= 1.0 else (1 if scale < 1.2 else 2)
	return DEFAULT


static func resolve(choice: int, low_end: bool) -> int:
	return (
		(0 if low_end else TIER_DEFAULT) if choice == AUTO else clampi(choice, 0, SCALES.size() - 1)
	)


static func render_scale(choice: int, low_end: bool) -> float:
	return SCALES[resolve(choice, low_end)]


## Adreno 6xx and older (XR2 Gen1 / XR2+) are low end; 7xx (XR2 Gen2) and unknown GPUs are not.
static func is_low_end_gpu(adapter: String) -> bool:
	var found := RegEx.create_from_string("(?i)adreno\\D*(\\d{3})").search(adapter)
	return found != null and int(found.get_string(1)) < 700


static func default_sharpness(low_end: bool) -> float:
	return 0.0 if low_end else DEFAULT_SHARPNESS


static func load_sharpness(settings: ConfigFile, low_end: bool = false) -> float:
	var fallback := default_sharpness(low_end)
	var value := float(settings.get_value("video", "sharpness", fallback))
	return clampf(value, 0.0, 0.6) if is_finite(value) else fallback


static func load_output_choice(settings: ConfigFile) -> int:
	var value := int(settings.get_value("video", "output_width", AUTO_OUTPUT))
	return value if value == AUTO_OUTPUT or value in [0, 5760, 4096] else AUTO_OUTPUT


static func output_width(choice: int, low_end: bool) -> int:
	if choice != AUTO_OUTPUT:
		return choice
	return LOW_END_OUTPUT_WIDTH if low_end else 0


const SUPERSAMPLING_NAMES := ["Off", "Normal", "Quality"]
const DEFAULT_SUPERSAMPLING := 1


static func default_supersampling(low_end: bool) -> int:
	return 0 if low_end else DEFAULT_SUPERSAMPLING


static func load_supersampling(settings: ConfigFile, low_end: bool = false) -> int:
	return clampi(
		int(settings.get_value("video", "supersampling", default_supersampling(low_end))),
		0,
		SUPERSAMPLING_NAMES.size() - 1
	)


static func eye_buffer_base(xr: XRInterface = XRServer.primary_interface) -> Vector2i:
	if xr == null or not xr.is_initialized() or not ("render_target_size_multiplier" in xr):
		return Vector2i.ZERO
	var scale := float(xr.render_target_size_multiplier)
	var size := xr.get_render_target_size()
	if not is_finite(scale) or scale <= 0.0 or size.x <= 0.0 or size.y <= 0.0:
		return Vector2i.ZERO
	return Vector2i(roundi(size.x / scale), roundi(size.y / scale))


static func scale_label(choice: int, base: Vector2i, low_end: bool) -> String:
	var label: String = (
		preload("res://scripts/i18n.gd").t("Auto")
		if choice == AUTO
		else preload("res://scripts/i18n.gd").t(NAMES[choice])
	)
	if base.x > 0 and base.y > 0:
		var factor := render_scale(choice, low_end)
		label += " · %d × %d" % [roundi(base.x * factor), roundi(base.y * factor)]
	return label
