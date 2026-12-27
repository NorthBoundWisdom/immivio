extends RefCounted
## One instance per viewing session. Controllers and the deliberate unlock action stay available.
enum Source { NONE, BARE, CONTROLLER, UNKNOWN }
const HANDS := ["left_hand", "right_hand"]
var locked := false
var viewing := false
var session_id := 0
var release_guards := {}


func sync_context(session: int, in_view: bool) -> void:
	if session != session_id or session <= 0:
		session_id = session
		locked = false
		release_guards.clear()
	viewing = session > 0 and in_view


func effective() -> bool:
	return viewing and locked


func set_locked(value: bool) -> void:
	if viewing or not value:
		locked = value


func blocked(hand: String, source: Source = Source.BARE) -> bool:
	return effective() and hand in HANDS and source in [Source.BARE, Source.UNKNOWN]


## Consume a pinch held across unlock until the first open-hand sample.
func consume(hand: String, source: Source, pressed: bool) -> bool:
	if source == Source.CONTROLLER:
		release_guards.erase(hand)
		return false
	var guarded := release_guards.has(hand)
	if not pressed:
		release_guards.erase(hand)
	elif blocked(hand, source):
		release_guards[hand] = true
	return guarded or blocked(hand, source)


static func classify(
	optical: bool,
	controller_skeleton: bool,
	meta: bool,
	hand_profile: bool,
	physical_pose: bool,
	previous_hand: bool
) -> Source:
	if controller_skeleton:
		return Source.CONTROLLER
	if optical or meta:
		return Source.BARE
	if physical_pose and not hand_profile:
		return Source.CONTROLLER
	if previous_hand:
		return Source.UNKNOWN
	if physical_pose:
		return Source.CONTROLLER
	return Source.NONE
