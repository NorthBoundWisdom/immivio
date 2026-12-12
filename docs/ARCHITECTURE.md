# Immivio architecture

Immivio is a Godot/OpenXR interface over an Android media-library plugin, libmpv playback and shared GPU rendering. It is independently maintained from the original project's 0.6.0 baseline.

## Retained internal names

The Android package namespace `org.vrpassthroughplayer.plugin`, Godot addon
`quest_player`, plugin class `QuestPlayerPlugin` and Godot singleton `QuestPlayer`
retain their upstream names.
They are shared by Quest, PICO and generic OpenXR targets; these names do not
limit platform support. Keeping them avoids changing JNI symbols, reflection
strings, plugin metadata and component checks solely for cosmetic consistency.
The application ID remains `com.northboundwisdom.immivio` so updates preserve
installation identity and user data.

## Application and input

`app/godot/scripts/main.gd` assembles the scene and connects lifecycle/events. It owns `input_coordinator`, `playback_coordinator`, `settings_controller` and `presentation_coordinator`, plus a replaceable `input_source` (`input_source.gd`). The source exposes ray/menu/focus/controller/head-tracking queries and recentering; its production implementation reads XR/controllers and its test implementations supply deterministic values. Tests instantiate the normal main scene and replace this object instead of subclassing scene-private input methods. Input, playback/queue, preferences and XR presentation coordinators own their respective behavior/state. The main scene retains narrow adapters for existing integrations; controllers access it through weak references. `player_settings_migration.gd` owns the idempotent cleanup of retired effect preferences; ordinary audio, subtitles, queues and native stereo locks are preserved. Controller rays/triggers and supported hand gestures select controls. Grip placement, reclining mode, follow behavior and recentering retain their existing contracts. Lists and captured sliders suppress playback shortcuts until the stick returns to center.

The native menu texture contains the hit reticle, while `pointer_ray.gd` draws the world-space beam in the main scene through the main XR projection, without per-eye pointer viewports or composition layers. The UI uses an `XrUiSurfacePresenter` with generation-scoped frames and Android Surface GPU copies; ordinary GLES viewport textures retain Godot ownership. Beam edges use pixel-aware coverage and longitudinal fading. The playback browser is a compact switcher anchored above the control bar; closing playback restores the full library and Settings.

Deterministic host tests observe frozen control/pointer/popup snapshots and use explicit `test_*` commands for actions, input and frame stepping. Snapshots retain value data and node/texture identities without exposing live nodes/resources. The generated private-access inventory and CI boundary are documented in [TESTING.md](TESTING.md#private-member-test-boundary).

`mpv_video_debug.gd` owns debug commands, pixel readback and open/seek/frame telemetry. `mpv_video_display.gd` loads it dynamically only when `OS.is_debug_build()` is true; its child-node lifetime owns the platform signal connections. Playback remains in the display script and uses neutral diagnostics gates when the module is absent.

Video diagnostics receive `presentation_coordinator.diagnostic_ui_snapshot` as an explicit callable; the player menu owns its public progress snapshot. Playback coordination receives the main scene's `is_finishing_app` callable. Menu paint-state keys and disabled-field layering are explicit public interfaces/callables, so these paths do not reflect on private member names.

`xr_menu_compositor.gd` owns the Android-Surface menu presenter, its acknowledged presentation queue and curved mapping. Native layers are selected by runtime support; frame rate does not switch off native UI composition. Unsupported layers use the scene fallback. Menu pose and ray targets use the same presented layout.

PICO runtime space-reset notifications preserve existing menu/media placement: these notifications also occur automatically and do not expose user intent. Explicit in-app recenter still places content in front of the current gaze. Other runtimes retain deferred system recenter after tracked scene frames. Focus recovery alone never requests placement changes. PICO exports disable Meta's `XR_FB_passthrough` override (`openxr/extensions/meta/passthrough.pico=false`) so passthrough uses PICO's native `XR_ENV_BLEND_MODE_ALPHA_BLEND` path, and `xr_display.gd` updates `applied_passthrough` before syncing the compositor video backdrop.

Opening or explicitly recentering the file browser places its stable layout envelope centre on the current head gaze at the configured library distance. Upright/reclining mode controls panel orientation. The navigation/footer offset is accounted for once during placement; subsequent head movement leaves the window fixed unless the user enables Follow.

## Playback

`MpvVideoBridge.kt` coordinates MPV sessions, audio focus and frame delivery. `PlaybackHost` holds decoder lifetime alongside per-session playback parameters (`speed`, `hdrToSdr`, sync offsets, `volume`, `muted`, `audioTrackId`) so they survive processing revisions and pre-handle startup; `MpvAudioControl.kt` validates `0–130%` gain and suppresses redundant audio-focus refreshes during gain/mute adjustments. `PlaybackSourceResources` owns FD/network/subtitle resources, and `PlaybackDisplayLeases` holds consumer GL leases under the session lock. `native/mpv/src/mpv_source.cpp` owns decoding/render transactions, source epochs, seeks and EOF, configures `volume-max=130`, and applies track vs. gain/mute updates independently so slider drags do not re-select `aid`. `native/render-bridge` manages GPU resources and fences; source buffers cannot be reused before the last consumer releases ownership.

The Godot singleton opens playback with `open_mpv_video(uri, startMs, stereo, vulkan, topBottom, exactSeek)` and revises it with `revise_mpv_video(id, stereo, positionMs, topBottom, exactSeek)`. The native bridge uses a fixed 320×320 opaque mask; this does not change decoded/color dimensions or the user-selected output-width cap. Filename-identified packed alpha stays in the source frame and is interpreted by the Godot shader. Per-file mode schema 3 reads schema-1/2 records while removing the retired `profile` and inference fields. A missing or obsolete `profile` never invalidates otherwise valid geometry, stereo, subtitle, track, encoding or timing preferences. Migration writes the alternate checksummed bank and becomes clean after a successful reload; newer unsupported schemas remain protected from overwrite.

For unmarked packed stereo, `stereo_detection.gd` compares corresponding eye-image details in a bounded number of transient 192×108 GPU samples. Capture uses the existing pinned-frame/thumbnail ownership path; CPU matching runs on a worker and never persists or uploads the sampled images. Two consistent informative samples may select SBS/TB, while black or ambiguous frames leave the layout unchanged. Per-file `layout_auto` distinguishes new automatic choices from manual preferences; legacy saved modes remain manual until the user selects Auto detect. Request tokens reject results after a file switch or manual format change. Image evidence identifies packing, not VR projection or lens field of view.

The player provides playback-clock estimates rather than verified source-image PTS. The RGBA path uses the public libmpv render API. Existing SBS/TB, projection, eye alignment, subtitles, playback speed and precomputed mask data remain media/rendering features.

Per-video track intent is stored in the existing checksummed mode store. Track metadata guards against ID reuse; stale-session reports cannot restore another source's choices. Global sound preferences (`[audio] volume` clamped to `0–130%`, default `100%`, and `[audio] muted`) are validated by `playback_preferences.gd` / `player_settings_migration.gd`, applied on session open and track changes, and coalesced/flushed on release, toggle or suspend/close. Timing corrections and playback queues remain independent of track selection.

RGBA frame descriptors use [contract version 2](FRAME_CONTRACT.md), with source identity, presentation revision and same-fence color/mask completion. Saved-mode compatibility is handled by settings migration, separately from transport validation.

`video_layers.gd` owns the video-only compositor provider and keeps layer geometry
in step with the media surface. Capability-gated `open_mpv_video_surface` opens a
decoder Surface; `VideoSurfaceLease` retains it until native close acknowledges
release. It reports separate timeline/format state and does not fabricate an
RGBA ticket. Compatible RGBA frames and fisheye use a bounded image swapchain,
with pixel work only on a new video frame. Effects or unsupported capabilities
return to shader rendering. XR pause frees picture allocations while retaining
the decoder Surface; session loss invalidates handles. Provider teardown stops
the app XR interface before unregistering/freeing it.

The display requests the saved refresh rate (72 Hz by default) at session start
and on resume. Enabling frame-rate matching uses the saved rate as an upper
limit and lets `playback_performance.gd` choose a cadence for the source.
Power hysteresis applies in both modes. MSAA is fixed at startup and new-install
sharpening defaults to off. Opt-in autofocus reuses a small viewport and worker
with one bounded, asynchronous Android PBO readback.

## Libraries

`library_menu` renders and handles library interactions. `library_about.gd` contains About/credits rows and license resolution; `library_license_reader.gd` owns the existing license wrapping and row format while the account panel retains view/navigation state. Its `sources` (`library_source_controller.gd`) owns typed local-volume/access/navigation state, SMB saved/discovered servers and browsing state, DLNA servers/container navigation, and asynchronous request correlation. Menu, network aggregation, thumbnails and file actions read the controller directly; no `source_*` forwarding properties remain. Server-editor drafts stay with the menu. `library_source_rows.gd` builds source/reader/settings rows and applies the existing filtering, metadata, sorting and recent-page slicing without taking ownership of browsing state. `playback_popups.gd` contains popup composition, subtitle rows and rendering, mode tiles and adjustment views; `player_menu.gd` retains toolbar, inline progress-row volume controls (`0–130%` slider with `100%` unity mark, mute toggle and `100%` reset), capture, action and cache ownership. All spatial menus share the Obsidian Glass & Mint Aurora design tokens on `ray_menu.gd` and the SDF spatial-glass `menu_surface.gdshader` (studio curvature sheen, directional upper-bevel rim light and SDF-masked ambient glow).

The Android plugin owns local grants, SMB, DLNA, media-server adapters. Credentials remain in application-private storage. DLNA subtitle refresh matches server-scoped object IDs and uses a complete directory listing to confirm removal when item metadata is incomplete.

USB storage uses Android's system-mounted volumes. Android 11+ may fall back to a verified public mount path when permission allows reading. Immivio has no raw USB mass-storage or filesystem driver; "Stop app access" closes Immivio's readers only.

## Native source and test layout

`native/CMakeLists.txt` builds the media-delete library, render bridge, MPV bridge and OpenXR video layers. Each module under `native/` owns its CMake target; implementation headers remain beside their module. Render bridge headers describe internal GL resources and remain beside its implementation; they are not a public test API. Reusable MPV helpers live under `native/mpv/include/immivio/mpv/` and are consumed as `<immivio/mpv/...>` through the `Immivio::MpvHeaders` target. Upstream libmpv headers remain under `native/mpv/include/mpv/` with their original notices.

`tests/native/` owns native regression executables and their verification scripts. The host CMake graph builds JSON and seek trace tests without JNI, Android SDK libraries or a prepared libmpv binary. Android builds use the same helper target and build four production shared libraries: media, mpv, render bridge and video layers. Production cross-directory dependencies use target include directories and linked targets. The Android GLES fixture compiles the video-layer implementation directly with bounded fake OpenXR/JNI entry points; it does not establish headset compositor acceptance.
