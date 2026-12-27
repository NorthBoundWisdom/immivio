extends RefCounted
## Presentation model for ChoiceFields. The settings owner flushes ConfigFile to disk.
const Bindings := preload("res://scripts/controller_bindings.gd")
const External := preload("res://scripts/external_input.gd")
const I18n := preload("res://scripts/i18n.gd")
const Hands := preload("res://scripts/hand_preferences.gd")
var bindings := Bindings.new()
var external := External.new()


func load_settings(settings: ConfigFile) -> void:
	bindings.restore(settings.get_value("controls", "bindings", {}))
	bindings.pinch_hand = Hands.normalize(
		settings.get_value("controls", "pinch_hand", bindings.pinch_hand)
	)
	external.restore(
		settings.get_value("controls", "external", {}),
		not settings.has_section_key("controls", "external_version")
	)


func save(settings: ConfigFile) -> void:
	settings.set_value("controls", "bindings", bindings.snapshot())
	settings.set_value("controls", "pinch_hand", bindings.pinch_hand)
	settings.set_value("controls", "external", external.snapshot())
	settings.set_value("controls", "external_version", 1)


func rows(context: String, hand: String, chord := false) -> Array:
	var result := []
	if context not in Bindings.SCOPES or hand not in Bindings.HANDS:
		return result
	for input in Bindings.BUTTONS + Bindings.AXES:
		var key := Bindings.bind(hand, input, Bindings.MODIFIERS if chord else [])
		var options := [{"value": "", "label": I18n.t("Unassigned")}]
		var selected := ""
		for item in bindings.definitions():
			if (
				Bindings.is_fixed(item.id)
				or not Bindings.applies(item.scope, context)
				or bindings.clean_binding(key, item.id).is_empty()
			):
				continue
			if key in bindings.bindings(item.id):
				selected = item.id
			options.append({"value": item.id, "label": I18n.t(item.title)})
		if options.size() > 1:
			result.append(
				{
					"key": "binding/" + hand + "/" + input,
					"label": Bindings.describe(key),
					"binding": key,
					"value": selected,
					"choices": options,
					"dropdown": true
				}
			)
	return result


func choose(context: String, key: Dictionary, action: String, force := false) -> Dictionary:
	if context not in Bindings.SCOPES:
		return {"ok": false}
	if action.is_empty():
		if bindings.clean_binding(key, "play").is_empty():
			return {"ok": false}
		bindings.vacate(key, context)
		return {"ok": true}
	return bindings.place(action, key, context, force)


func external_rows() -> Array:
	var result := []
	for slot in External.slots():
		result.append(
			{
				"key": slot,
				"label": External.slot_name(slot),
				"hand": slot.get_slice("/", 0),
				"value": external.summary(slot)
			}
		)
	return result


func capture(slot: String, event: InputEvent) -> bool:
	return external.assign(slot, external.capture_source(event))


func reset() -> void:
	bindings.restore_all()
	external.restore_all()
