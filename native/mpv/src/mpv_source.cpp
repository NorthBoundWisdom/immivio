#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <algorithm>
#include <android/log.h>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdlib>
#include <dlfcn.h>
#include <immivio/mpv/json_quote.h>
#include <immivio/mpv/pgs_bitmap.h>
#include <immivio/mpv/source_limits.h>
#include <immivio/mpv/subtitle_snapshot.h>
#include <immivio/mpv/subtitle_selection.h>
#include <jni.h>
#include <limits>
#include <memory>
#include <mpv/client.h>
#include <mpv/render_gl.h>
#include <mutex>
#include <stdexcept>
#include <string>
#include <sys/system_properties.h>
#include <thread>
#include <unordered_map>
#include <vector>
#ifndef NDEBUG
#include <immivio/mpv/seek_trace.h>
#endif

void quest_mpv_initialize_android(JNIEnv *, jobject);

namespace {
void require(bool ok, const char *action) {
  if (!ok)
    throw std::runtime_error(action);
}
void checked(int result, const char *action) {
  if (result < 0)
    throw std::runtime_error(std::string(action) + ": " + mpv_error_string(result));
}
std::string quote(const std::string &value) { return quest::json_quote(value); }
std::string property(mpv_handle *core, const char *key) {
  char *text = mpv_get_property_string(core, key);
  std::string value = text ? text : "";
  mpv_free(text);
  return value;
}
std::string seconds_property(mpv_handle *core, const char *key) {
  double value = 0;
  if (mpv_get_property(core, key, MPV_FORMAT_DOUBLE, &value) < 0 || !std::isfinite(value))
    return "";
  return std::to_string(value);
}
void set_decoder_rate(mpv_handle *core) {

  int64_t count = 0;
  double fps = 0.0;
  if (mpv_get_property(core, "track-list/count", MPV_FORMAT_INT64, &count) >= 0) {
    for (int64_t i = 0; i < count && i < 64; ++i) {
      const auto prefix = "track-list/" + std::to_string(i) + "/";
      if (property(core, (prefix + "type").c_str()) != "video")
        continue;
      int art = 0;
      if (mpv_get_property(core, (prefix + "albumart").c_str(), MPV_FORMAT_FLAG, &art) >= 0 && art)
        continue;
      double rate = 0;
      if (mpv_get_property(core, (prefix + "demux-fps").c_str(), MPV_FORMAT_DOUBLE, &rate) >= 0 &&
          std::isfinite(rate) && rate > fps)
        fps = rate;
    }
  }

  std::string options = "priority=0";
  if (fps >= 1 && fps <= 240)
    options += ",operating_rate=" + std::to_string(static_cast<int>(std::ceil(fps - 0.01)));

  checked(mpv_set_property_string(core, "file-local-options/vd-lavc-o", options.c_str()),
          "MediaCodec decoder hints");
}

std::string audio_position(mpv_handle *core) {
  double value = 0;
  if (mpv_get_property(core, "audio-pts", MPV_FORMAT_DOUBLE, &value) < 0 || !std::isfinite(value) ||
      std::abs(value) > static_cast<double>(std::numeric_limits<int64_t>::max() / 1000000))
    return "null";
  // Negative startup values are allowed by MPV's AO-delay-aware property.
  return std::to_string(static_cast<int64_t>(std::llround(value * 1000000)));
}
const mpv_node *member(const mpv_node &node, const char *key) {
  if (node.format != MPV_FORMAT_NODE_MAP)
    return nullptr;
  for (int i = 0; i < node.u.list->num; ++i)
    if (std::string(node.u.list->keys[i]) == key)
      return &node.u.list->values[i];
  return nullptr;
}
std::string node_text(const mpv_node &node, const char *key) {
  const auto *value = member(node, key);
  return value && value->format == MPV_FORMAT_STRING ? value->u.string : "";
}
struct OwnedNode {
  mpv_node value{};
  ~OwnedNode() { mpv_free_node_contents(&value); }
};
struct ActiveFlag {
  std::atomic<bool> &flag;
  explicit ActiveFlag(std::atomic<bool> &value) : flag(value) { flag.store(true); }
  ~ActiveFlag() { flag.store(false); }
};
// Metadata for a completed public libmpv render transaction.
// media_pts_us observes the playback clock; it is not a decoded-image
// timestamp.
enum RenderFlags : uint64_t {
  FRAME_HAS_IMAGE = 1u << 0,
  FRAME_CLOCK_VALID = 1u << 1,
  FRAME_RENDER_VALID = 1u << 4,
};
struct RenderFrame {
  uint64_t flags = 0, frame_id = 0, source_epoch = 0, render_sequence = 0;
  int64_t media_pts_us = 0;
  int32_t width = 0, height = 0;
  int32_t crop_x0 = 0, crop_y0 = 0, crop_x1 = 0, crop_y1 = 0;
  int32_t rotation_degrees = 0;
};
enum class Phase { free, rendering, ready, acquired, retiring };
struct Slot {
  GLuint color = 0, fbo = 0;
  GLsync fence = nullptr;
  Phase phase = Phase::free;
  uint64_t token = 0;
  bool allow_repeat = false;
  int out_width = 0,
      out_height = 0; // color size; smaller than the source when output is capped
  RenderFrame ticket{};
};

// MPV ordinary APIs belong exclusively to control_thread. Render APIs and all
// producer GL operations belong exclusively to render_thread. Neither a
// callback nor the render thread waits for a control-thread operation to
// return.
struct GlobalSurface {
  JavaVM *vm = nullptr;
  jobject object = nullptr;
  GlobalSurface(JNIEnv *env, jobject value) {
    checked(env->GetJavaVM(&vm), "Surface Java VM");
    object = env->NewGlobalRef(value);
    require(object, "Surface global reference failed");
  }
  ~GlobalSurface() {
    JNIEnv *env = nullptr;
    const bool attach =
        vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6) == JNI_EDETACHED;
    if (attach && vm->AttachCurrentThread(&env, nullptr) != JNI_OK)
      return;
    if (env && object)
      env->DeleteGlobalRef(object);
    if (attach)
      vm->DetachCurrentThread();
  }
};

uint64_t surface_release_counter() {
  using Counter = uint64_t (*)();
  static void *library = dlopen("libmpv.so", RTLD_NOW | RTLD_LOCAL);
  static auto count =
      library ? reinterpret_cast<Counter>(dlsym(library, "mpv_immivio_surface_released")) : nullptr;
  return count ? count() : 0;
}

struct Source final {
  const EGLDisplay display = eglGetCurrentDisplay();
  const EGLContext owner_context = eglGetCurrentContext();
  const std::thread::id owner_thread = std::this_thread::get_id();
  std::unique_ptr<GlobalSurface> layer_surface;

  uint64_t surface_base_frames = 0;
  std::atomic<bool> layer_ready{false};
  std::atomic<int> layer_rotation{0};
  const std::string path;
  const bool hardware, audio, exact_start;
  const int start_ms;
  const std::chrono::steady_clock::time_point created_at = std::chrono::steady_clock::now();
  std::atomic<int64_t> initialized_us{-1}, renderer_ready_us{-1}, load_submitted_us{-1},
      file_loaded_us{-1}, first_published_us{-1};
  int64_t startup_us() const {
    return std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() -
                                                                 created_at)
        .count();
  }
  // Extra audio tracks beside the video (location, title), e.g. a clone-voice
  // M4A. Added unselected once the file loads; a track that fails to open is
  // logged and skipped.
  const std::vector<std::pair<std::string, std::string>> audio_files;
  const std::vector<std::pair<std::string, std::string>> subtitle_files;
  std::atomic<bool> closing{false}, abandoned{false}, done{false}, render_ready{false};
  std::atomic<bool> render_failed{false}, render_pending{true}, force_redraw{false};
  std::atomic<bool> core_eof{false};
  std::atomic<bool> seek_in_progress{false}, render_in_progress{false};
  std::atomic<uint64_t> dimensions{0}, last_epoch{0}, epoch_floor{0};
  // Public libmpv exposes the playback clock, not an exact decoded-image PTS.
  // Standard tickets identify immutable render transactions and never claim
  // source PTS verification.
  std::atomic<int64_t> playback_pts_us{0};
  std::atomic<uint64_t> playback_epoch{1};
  std::atomic<bool> playback_seeking{false};
  std::atomic<uint64_t> rendered{0}, skipped{0}, published{0}, acquired{0}, released{0};
  std::atomic<uint64_t> render_call_count{0}, render_call_us{0}, render_call_max_us{0};
  std::atomic<bool> playback_paused{true};
  std::atomic<int> max_gpu_frames{2};
  std::atomic<uint64_t> gpu_pending_peak{0}, gpu_backpressure_skipped{0}, gpu_backpressure_waits{0};
  std::atomic<uint64_t> color_allocations{0}, color_texture_bytes{0};
  std::atomic<bool> reuse_ready_slots{true};
  std::atomic<uint64_t> seeks_started{0}, seeks_completed{0}, invalid_frames{0};
  // The last rejected ticket, so a source that never publishes can be
  // diagnosed.
  std::atomic<uint64_t> invalid_flags{0}, invalid_frame_id{0};
  std::atomic<int64_t> invalid_pts_us{0};
  std::atomic<int64_t> seek_requested_at_us{-1}, seek_event_at_us{-1}, seek_restart_at_us{-1},
      seek_render_at_us{-1};
  std::atomic<int64_t> seek_quiesced_at_us{-1}, seek_command_returned_at_us{-1},
      seek_frame_available_at_us{-1};
  std::atomic<int64_t> seek_render_started_at_us{-1}, seek_published_at_us{-1},
      seek_acquired_at_us{-1};
#ifndef NDEBUG
  std::atomic<bool> debug_seek_trace{false};
  std::atomic<bool> seek_trace_subscribed{false};
  int64_t debug_seek_tail_us = 250000;
  std::mutex seek_trace_mutex;
  quest::SeekTrace seek_trace;
#endif
  std::atomic<uint64_t> audio_commands_applied{0};
  // Cap presented frames (0 = every frame). Decimation uses
  // each frame's scheduled display time, before its full-size render.
  std::atomic<int> max_fps{0};
  std::atomic<bool> cadence_reset{true};
  std::atomic<uint64_t> cadence_skipped{0}, cadence_untimed{0};
  // Output width cap (0 = source size). MPV scales into the smaller color in
  // its single pass, cutting the per-frame RGBA write, the bridge copy and
  // Godot's sampling bandwidth.
  std::atomic<int> max_output_width{0};
  std::atomic<bool> hdr_to_sdr{false};
  bool applied_hdr_mapping = false;
  bool applied_hdr_color = false; // control thread
  std::atomic<bool> dolby_profile5{false};
  std::atomic<bool> dolby_color_ready{false};
  std::atomic<uint64_t> dolby_frames{0};
  std::atomic<bool> cadence_target_ns{false};
  uint64_t subtitle_requests = 0,
           desired_subtitle_command = 0; // commands_mutex
  uint64_t subtitle_command_applied = 0,
           subtitle_sequence = 0;          // control thread
  std::vector<int64_t> subtitle_track_ids; // commands_mutex
  int desired_subtitle_id = 0;
  std::vector<int64_t> text_subtitle_track_ids; // commands_mutex
  uint64_t desired_secondary_command = 0, secondary_command_applied = 0;
  int desired_secondary_id = 0;
  bool secondary_dirty = false;
  bool subtitle_dirty = false;
  int desired_subtitle_ms = 0, desired_audio_ms = 0;
  bool sync_dirty = false;
  uint64_t desired_sync_command = 0;
  std::string pending_subtitle_path, pending_subtitle_title;
  uint64_t pending_subtitle_command = 0, imported_subtitle_command = 0;
  std::string subtitle_import_error;
  quest::PgsImage pgs_image; // control thread only
  uint64_t pgs_version = 0, pgs_epoch = 0, pgs_command = 0;
  int pgs_track = 0;
  int pgs_change_id = 0; // control thread only
  bool pgs_copy_failed = false;
  std::vector<uint8_t> published_pgs_pixels; // status_mutex
  uint64_t published_pgs_version = 0;
  std::string subtitle_snapshot;            // status_mutex
  uint64_t published_subtitle_sequence = 0; // status_mutex
  int64_t published_subtitle_ns = 0;        // status_mutex
  std::mutex frames_mutex, commands_mutex, status_mutex, wait_mutex;
  std::condition_variable wake;
  // Slots allocate lazily and retain producer textures until consumers release
  // them.
  std::array<Slot, 7> slots;
  uint64_t token_sequence = 0,
           last_acquired_token = 0; // guarded by frames_mutex
  uint64_t last_acquired_id = 0, last_acquired_epoch = 0;
  RenderFrame final_ticket{}; // frames_mutex; resolved by a retained
                              // render after core EOF
  std::atomic<bool> awaiting_seek_event{false};
  std::atomic<bool> seek_retry_armed{false}, seek_render_failed{false};
  std::atomic<uint64_t> seek_frame_retries{0};
  bool desired_play = false, playing_dirty = false;
  double desired_speed = 1.0;
  bool speed_dirty = false; // commands_mutex; last request wins
#ifndef NDEBUG
  // One outstanding forward step, only for the bounded offline motion probe.
  bool debug_step_pending = false; // commands_mutex
  std::atomic<bool> debug_step_active{false};
  std::atomic<uint64_t> debug_steps_applied{0}, debug_step_images{0};
#endif
  int64_t pending_seek_ms = -1;
  bool pending_seek_exact = true; // commands_mutex; coalesced with the target
  std::atomic<bool> last_seek_exact{true};
  std::vector<int64_t> audio_track_ids; // commands_mutex; from actual MPV track-list
  int desired_audio_id = -1;
  double desired_volume = 100;
  bool desired_mute = false, audio_track_dirty = false, audio_gain_dirty = false;
  uint64_t snapshot_sequence = 0; // control thread only
  std::string state = "opening", details = "{}", error, render_error;
  double pixel_aspect = 1.0; // status_mutex; output coordinates remain packed source pixels
  std::string stereo_mode;   // status_mutex; MPV's demuxed stereo-in, never
                             // inferred from title
  std::thread control_thread, render_thread;

  Source(std::string file, bool hw, bool with_audio, int position,
         std::vector<std::pair<std::string, std::string>> extra_audio = {},
         std::vector<std::pair<std::string, std::string>> extra_subtitles = {},
         bool precise_start = true)
      : path(std::move(file)), hardware(hw), audio(with_audio), exact_start(precise_start),
        start_ms(position), audio_files(std::move(extra_audio)),
        subtitle_files(std::move(extra_subtitles)), last_seek_exact(precise_start) {
    require(display != EGL_NO_DISPLAY && owner_context != EGL_NO_CONTEXT,
            "MPV source must start in the Godot GLES owner context");
  }
  void start() {
    if (layer_surface)
      surface_base_frames = surface_release_counter();
    control_thread = std::thread([this] { control(); });
  }
  ~Source() {
    closing.store(true);
    abandoned.store(true);
    wake.notify_all();
    if (control_thread.joinable())
      control_thread.join();
  }
  void owner() const {
    require(eglGetCurrentDisplay() == display && eglGetCurrentContext() == owner_context &&
                std::this_thread::get_id() == owner_thread,
            "MPV lease requires its Godot owner thread/context");
  }
  static void callback(void *opaque) noexcept {
    auto *source = static_cast<Source *>(opaque);
    source->render_pending.store(true);
    source->wake.notify_one();
  }
  static void *resolve(void *library, const char *name) {
    void *symbol = reinterpret_cast<void *>(eglGetProcAddress(name));
    return symbol ? symbol : dlsym(library, name);
  }
  void set_state(std::string value, std::string failure = "") {
    std::lock_guard<std::mutex> lock(status_mutex);
    state = std::move(value);
    if (!failure.empty())
      error = std::move(failure);
  }
  void clear_pgs() {
    if (pgs_image.width > 0) {
      pgs_image = {};
      ++pgs_version;
    }
    pgs_track = 0;
    pgs_change_id = 0;
  }
  static void pgs_callback(void *opaque, const quest_mpv_pgs_frame *frame) noexcept {
    auto *source = static_cast<Source *>(opaque);
    try {
      const bool changed = source->pgs_change_id != frame->changed || frame->changed == 0 ||
                           source->pgs_image.width == 0 || source->pgs_track != frame->track_id ||
                           source->pgs_epoch != source->last_epoch.load() ||
                           source->pgs_command != source->subtitle_command_applied ||
                           source->pgs_image.canvas_width != frame->canvas_width ||
                           source->pgs_image.canvas_height != frame->canvas_height;
      if (frame->num_parts == 0)
        source->clear_pgs();
      else if (changed) {
        source->pgs_image = quest::compose_pgs(*frame);
        source->pgs_change_id = frame->changed;
        ++source->pgs_version;
      }
      source->pgs_track = frame->track_id;
      source->pgs_epoch = source->last_epoch.load();
      source->pgs_command = source->subtitle_command_applied;
    } catch (...) {
      source->clear_pgs();
      source->pgs_copy_failed = true;
    }
  }
  void update_pgs(mpv_handle *core, bool valid) {
    double pts = 0;
    const auto packed = dimensions.load();
    const auto codec = property(core, "current-tracks/sub/codec");
    if (!valid || !packed || codec != "hdmv_pgs_subtitle" ||
        mpv_get_property(core, "time-pos", MPV_FORMAT_DOUBLE, &pts) < 0 || !std::isfinite(pts) ||
        pts < 0) {
      clear_pgs();
      return;
    }
    const int width = static_cast<int>(packed >> 32),
              height = static_cast<int>(packed & 0xffffffffu);
    const double scale = std::min({1.0, 1920.0 / width, 1920.0 / height});
    const int cw = std::max(1, static_cast<int>(std::lround(width * scale)));
    const int ch = std::max(1, static_cast<int>(std::lround(height * scale)));
    pgs_copy_failed = false;
    if (mpv_quest_get_pgs(core, cw, ch, pts, pgs_callback, this) < 0 || pgs_copy_failed)
      clear_pgs();
  }

  void snapshot(mpv_handle *core) {

    // All property reads happen before taking the status lock.
    const auto codec = property(core, "video-codec"), hwdec = property(core, "hwdec-current");
    const auto position = property(core, "time-pos"), duration = property(core, "duration");
    if (!position.empty()) {
      const double seconds = std::strtod(position.c_str(), nullptr);
      if (std::isfinite(seconds) && seconds >= 0 && seconds < 2147483.647)
        playback_pts_us.store(static_cast<int64_t>(seconds * 1000000));
    }
    const auto seekable = property(core, "seekable"),
               partial = property(core, "partially-seekable");
    const auto file_size = property(core, "file-size");
    const auto matrix = property(core, "video-params/colormatrix"),
               range = property(core, "video-params/colorlevels");
    const auto transfer = property(core, "video-params/gamma"), paused = property(core, "pause");
    if (!paused.empty())
      playback_paused.store(paused == "yes");
    const auto audio_codec = property(core, "audio-codec"), ao = property(core, "current-ao");
    const auto audio_pts = audio_position(core), aid = property(core, "current-tracks/audio/id");
    const auto volume = property(core, "volume"), mute = property(core, "mute");
    const auto rate = property(core, "audio-params/samplerate"),
               channels = property(core, "audio-params/channel-count");
    const auto avsync = property(core, "avsync"), cache_pause = property(core, "paused-for-cache");
    const auto decoder_drops = property(core, "decoder-frame-drop-count");
    const auto vo_drops = property(core, "frame-drop-count");
    std::string tracks_json = "[";
    std::vector<int64_t> track_ids;
    std::string subtitles_json = "[";
    std::vector<int64_t> subtitle_ids, text_subtitle_ids;

    OwnedNode tracks;
    if (mpv_get_property(core, "track-list", MPV_FORMAT_NODE, &tracks.value) >= 0 &&
        tracks.value.format == MPV_FORMAT_NODE_ARRAY) {
      for (int i = 0; i < tracks.value.u.list->num; ++i) {
        const auto &track = tracks.value.u.list->values[i];
        const auto *id = member(track, "id");
        const auto type = node_text(track, "type");
        if ((type != "audio" && type != "sub") || !id || id->format != MPV_FORMAT_INT64 ||
            id->u.int64 <= 0)
          continue;
        auto &ids = type == "audio" ? track_ids : subtitle_ids;
        auto &list = type == "audio" ? tracks_json : subtitles_json;
        if (!ids.empty())
          list += ',';
        ids.push_back(id->u.int64);
        if (type == "sub" && quest::text_subtitle_codec(node_text(track, "codec")))
          text_subtitle_ids.push_back(id->u.int64);
        const auto *external = member(track, "external");
        list +=
            "{\"id\":" + std::to_string(id->u.int64) +
            ",\"title\":" + quote(node_text(track, "title")) +
            ",\"language\":" + quote(node_text(track, "lang")) +
            ",\"codec\":" + quote(node_text(track, "codec")) +
            (type == "sub" ? ",\"external_path\":" + quote(node_text(track, "external-filename"))
                           : "") +
            ",\"external\":" +
            (external && external->format == MPV_FORMAT_FLAG && external->u.flag ? "true"
                                                                                 : "false") +
            "}";
      }
    }
    tracks_json += ']';
    subtitles_json += ']';
    {
      std::lock_guard<std::mutex> lock(commands_mutex);
      audio_track_ids = std::move(track_ids);
      subtitle_track_ids = std::move(subtitle_ids);
      text_subtitle_track_ids = std::move(text_subtitle_ids);
    }

    const auto subtitle_id = property(core, "current-tracks/sub/id");
    const bool subtitle_timeline_valid = !awaiting_seek_event && !seek_in_progress.load() &&
                                         last_epoch.load() >= epoch_floor.load() &&
                                         (!layer_surface || layer_ready.load());
    const auto subtitle_text = subtitle_timeline_valid ? property(core, "sub-text") : "";
    const auto subtitle_start = seconds_property(core, "sub-start"),
               subtitle_end = seconds_property(core, "sub-end");
    const auto observed_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
                                 std::chrono::steady_clock::now().time_since_epoch())
                                 .count();
    const auto eof = property(core, "eof-reached");
    if (layer_surface && !layer_ready.load() && last_epoch.load() == 0 && epoch_floor.load() == 0 &&
        dimensions.load() > 0 && !position.empty()) {
      const double seconds = std::strtod(position.c_str(), nullptr);
      if (std::isfinite(seconds) && seconds >= 0) {
        last_epoch.store(1);
        layer_ready.store(true);
      }
    }

#ifndef NDEBUG
    if (debug_seek_trace) {
      const double clock_seconds = position.empty() ? -1.0 : std::strtod(position.c_str(), nullptr);
      const int64_t clock_position =
          std::isfinite(clock_seconds) && clock_seconds >= 0 && clock_seconds < 2147483.647
              ? static_cast<int64_t>(clock_seconds * 1000000)
              : -1;
      std::lock_guard<std::mutex> lock(seek_trace_mutex);
      seek_trace.clock(startup_us(), clock_position,
                       audio_pts == "null" ? -1 : std::strtoll(audio_pts.c_str(), nullptr, 10),
                       paused == "yes");
    }
#endif

    ++subtitle_sequence;
    auto subtitle_json =
        quest::subtitle_cue_json(subtitle_sequence, subtitle_command_applied, subtitle_id,
                                 seconds_property(core, "sub-delay"), subtitle_text, subtitle_start,
                                 subtitle_end, subtitle_timeline_valid);
    const auto secondary_json = quest::subtitle_cue_json(
        subtitle_sequence, secondary_command_applied, property(core, "secondary-sid"),
        seconds_property(core, "secondary-sub-delay"),
        subtitle_timeline_valid ? property(core, "secondary-sub-text") : "",
        seconds_property(core, "secondary-sub-start"), seconds_property(core, "secondary-sub-end"),
        subtitle_timeline_valid);
    update_pgs(core, subtitle_timeline_valid);
    const auto bitmap_json = "{\"version\":" + std::to_string(pgs_version) +
                             ",\"visible\":" + (pgs_image.width > 0 ? "true" : "false") +
                             ",\"x\":" + std::to_string(pgs_image.x) +
                             ",\"y\":" + std::to_string(pgs_image.y) +
                             ",\"width\":" + std::to_string(pgs_image.width) +
                             ",\"height\":" + std::to_string(pgs_image.height) +
                             ",\"canvas_width\":" + std::to_string(pgs_image.canvas_width) +
                             ",\"canvas_height\":" + std::to_string(pgs_image.canvas_height) + "}";
    subtitle_json.pop_back();
    subtitle_json += ",\"bitmap\":" + bitmap_json + ",\"secondary\":" + secondary_json +
                     ",\"position_seconds\":" + quote(seconds_property(core, "time-pos")) +
                     ",\"source_epoch\":" + std::to_string(last_epoch.load()) +
                     ",\"timeline_valid\":" + (subtitle_timeline_valid ? "true" : "false") +
                     ",\"observed_monotonic_ns\":" + std::to_string(observed_ns) +
                     ",\"clock_scope\":\"MPV_playback_observation_not_same_video_frame_"
                     "ticket\",\"rendered_into_video\":false}";
    core_eof.store(eof == "yes" && !awaiting_seek_event && last_epoch.load() >= epoch_floor.load());
    const auto json =
        "{\"video_stream\":{\"codec\":" + quote(property(core, "current-tracks/video/codec")) +
        ",\"width\":" + quote(property(core, "current-tracks/video/demux-w")) +
        ",\"height\":" + quote(property(core, "current-tracks/video/demux-h")) +
        ",\"fps\":" + quote(property(core, "current-tracks/video/demux-fps")) +
        "},\"hdr_to_sdr\":" + (hdr_to_sdr.load() ? "true" : "false") +
        ",\"codec\":" + quote(codec) + ",\"hwdec_current\":" + quote(hwdec) +
        ",\"dolby_vision_profile\":" +
        quote(property(core, "current-tracks/video/dolby-vision-profile")) +
        ",\"dolby_profile5\":" + (dolby_profile5.load() ? "true" : "false") +
        ",\"dolby_color_path\":" +
        quote(dolby_profile5.load() ? "libmpv_GPU_color_unverified" : "existing") +
        ",\"dolby_rendered_frames\":" + std::to_string(dolby_frames.load()) +
        ",\"position_seconds\":" + quote(position) + ",\"duration_seconds\":" + quote(duration) +
        ",\"seekable\":" + quote(seekable) + ",\"partially_seekable\":" + quote(partial) +
        ",\"file_size\":" + quote(file_size) + ",\"paused\":" + quote(paused) +
        ",\"color_matrix\":" + quote(matrix) + ",\"color_range\":" + quote(range) +
        ",\"container_fps\":" + quote(property(core, "current-tracks/video/demux-fps")) +
        ",\"color_transfer\":" + quote(transfer) + ",\"audio_codec\":" + quote(audio_codec) +
        ",\"audio_output\":" + quote(ao) + ",\"audio_pts_us\":" + audio_pts +
        ",\"audio_clock_available\":" + (audio_pts == "null" ? "false" : "true") +
        ",\"audio_track_id\":" + quote(aid) + ",\"audio_tracks\":" + tracks_json +
        ",\"subtitle_tracks\":" + subtitles_json + ",\"subtitle\":" + subtitle_json +
        ",\"subtitle_import_command\":" + std::to_string(imported_subtitle_command) +
        ",\"subtitle_import_error\":" + quote(subtitle_import_error) +
        ",\"subtitle_delay_seconds\":" + quote(seconds_property(core, "sub-delay")) +
        ",\"audio_delay_seconds\":" + quote(seconds_property(core, "audio-delay")) +
        ",\"playback_speed\":" + quote(property(core, "speed")) + ",\"volume\":" + quote(volume) +
        ",\"mute\":" + quote(mute) + ",\"audio_samplerate\":" + quote(rate) +
        ",\"audio_channels\":" + quote(channels) + ",\"avsync_seconds\":" + quote(avsync) +
        ",\"read_bytes_per_second\":" + quote(property(core, "cache-speed")) +
        ",\"paused_for_cache\":" + quote(cache_pause) +
        ",\"decoder_frame_drop_count\":" + quote(decoder_drops) +
        ",\"vo_frame_drop_count\":" + quote(vo_drops) +
        ",\"snapshot_sequence\":" + std::to_string(++snapshot_sequence) +
        ",\"observed_monotonic_ns\":" + std::to_string(observed_ns) +
        ",\"clock_observation_scope\":\"MPV_audio_pts_including_AO_delay;_not_"
        "same_render_source_ticket_or_Godot_presentation\",\"eof_reached\":" +
        quote(eof) + "}";
    // The snapshot writer owns pgs_version. JNI only reads the published version.
    const bool publish_bitmap = published_pgs_version != pgs_version;
    std::vector<uint8_t> pixels;
    if (publish_bitmap) {
      pixels = std::move(pgs_image.rgba);
      // Godot converts source_color to linear on upload. Unpremultiply in the
      // authored color space first to preserve antialiased colored edges.
      for (size_t i = 0; i < pixels.size(); i += 4) {
        const auto alpha = pixels[i + 3];
        if (alpha == 0 || alpha == 255)
          continue;
        for (size_t c = i; c < i + 3; ++c)
          pixels[c] = static_cast<uint8_t>(std::min(255, (pixels[c] * 255 + alpha / 2) / alpha));
      }
    }
    std::lock_guard<std::mutex> lock(status_mutex);
    details = json;
    if (publish_bitmap) {
      published_pgs_pixels.swap(pixels);
      published_pgs_version = pgs_version;
    }
    subtitle_snapshot = subtitle_json;
    published_subtitle_sequence = subtitle_sequence;
    published_subtitle_ns = observed_ns;
    if (!codec.empty() && state != "failed")
      state = eof == "yes" ? "ended" : (paused == "yes" ? "paused" : "playing");
  }
  void dolby_color_mode(mpv_handle *core) {
    if (layer_surface)
      return;
    const auto transfer = property(core, "video-params/gamma");
    const bool hdr = transfer == "pq" || transfer == "hlg";
    const bool full_color = dolby_profile5.load() || (hdr_to_sdr.load() && hdr);
    if (hdr_to_sdr.load() != applied_hdr_mapping) {
      checked(
          mpv_set_property_string(core, "tone-mapping", hdr_to_sdr.load() ? "mobius" : "bt.2390"),
          "HDR tone curve");
      checked(mpv_set_property_string(core, "tone-mapping-param", "0.6"), "HDR tone parameter");
      applied_hdr_mapping = hdr_to_sdr.load();
      force_redraw.store(true);
    }
    if (full_color == applied_hdr_color)
      return;
    // SDR retains the established fast path; Profile 5 retains its mandatory color path.
    checked(mpv_set_property_string(core, "gpu-dumb-mode", full_color ? "no" : "yes"),
            "HDR color mode");
    applied_hdr_color = full_color;
    dolby_color_ready.store(full_color);
    force_redraw.store(true);
    wake.notify_one();
  }
  void check_source_dimensions(int64_t width, int64_t height) {
    require(immivio::source_dimensions_supported(width, height),
            ("Video resolution " + std::to_string(width) + "x" + std::to_string(height) +
             " exceeds player GPU limits (8192 pixels per side; 35389440 pixels total)")
                .c_str());
  }
  bool format(mpv_handle *core) {
    int64_t width = 0, height = 0;
    const int w = mpv_get_property(core, "video-out-params/w", MPV_FORMAT_INT64, &width);
    const int h = mpv_get_property(core, "video-out-params/h", MPV_FORMAT_INT64, &height);
    // VIDEO_RECONFIG can announce a temporarily empty output while the
    // hardware decoder/filter chain starts. Retry on the control thread.
    if (w == MPV_ERROR_PROPERTY_UNAVAILABLE || h == MPV_ERROR_PROPERTY_UNAVAILABLE)
      return false;
    checked(w, "MPV output width");
    checked(h, "MPV output height");
    check_source_dimensions(width, height);
    // Profile 5 uses the upstream HDR color pipeline before publishing RGBA.
    if (property(core, "current-tracks/video/dolby-vision-profile") == "5")
      dolby_profile5.store(true);
    dolby_color_mode(core);
    const uint64_t size = (static_cast<uint64_t>(width) << 32) | static_cast<uint32_t>(height);
    double par = 1.0;
    if (mpv_get_property(core, "video-out-params/par", MPV_FORMAT_DOUBLE, &par) < 0 ||
        !std::isfinite(par) || par <= 0.0 || par > 16.0)
      par = 1.0;
    const auto stereo = property(core, "video-out-params/stereo-in");
    {
      std::lock_guard<std::mutex> lock(status_mutex);
      pixel_aspect = par;
      stereo_mode = stereo;
    }
    const auto previous = dimensions.load();
    require(layer_surface || previous == 0 || previous == size,
            "MPV midstream size change requires a new format generation");
    dimensions.store(size);
    if (layer_surface) {
      const auto rotation = property(core, "video-params/rotate");
      layer_rotation.store(rotation.empty() ? 0 : std::atoi(rotation.c_str()));
    }
    wake.notify_one();
    return true;
  }
  void control() noexcept {
    mpv_handle *core = nullptr;
    try {
      core = mpv_create();
      require(core != nullptr, "MPV source create failed");
      auto option = [&](const char *key, const char *value) {
        checked(mpv_set_option_string(core, key, value), key);
      };
      option("config", "no");
      {
        const int scripts = mpv_set_option_string(core, "load-scripts", "no");
        if (scripts != MPV_ERROR_OPTION_NOT_FOUND)
          checked(scripts, "Disable MPV scripts");
      }
      option("terminal", "no");
      option("vo", layer_surface ? "mediacodec_embed" : "libmpv");
      option("hwdec", hardware ? "mediacodec" : "no");
      if (layer_surface) {
        int64_t window = static_cast<int64_t>(reinterpret_cast<intptr_t>(layer_surface->object));
        checked(mpv_set_option(core, "wid", MPV_FORMAT_INT64, &window), "MPV decoder Surface");
        option("video-sync", "audio");
      }
      option("hwdec-codecs", "all");
      // Godot restores the per-eye display aspect. MPV must fill the packed
      // FBO; letterboxing here would change the eye rectangles before the VR
      // shader splits them.
      option("keepaspect", "no");
      option("audio-pitch-correction", "yes");
      option("audio", audio ? "auto" : "no");
      option("volume-max", "130");
      option("pause", "yes");
      option("idle", "yes");
      option("keep-open", "yes");
      // Initial/continued playback must use the same policy as subsequent
      // seeks. Explicit seek flags below still allow an independent bookmark
      // override.
      option("hr-seek", exact_start ? "yes" : "no");
      if (audio) {
        option("ao", "aaudio");
        option("aaudio-performance-mode", "low-latency");
      }
      // Network sources: a deep read-ahead absorbs Wi-Fi jitter for 8K
      // bitrates.
      option("cache", "auto");
      option("demuxer-max-bytes", "256MiB");
      option("demuxer-readahead-secs", "20");
      option("network-timeout", "30");
      option("user-agent", "Thru3D-Media-Player (Android; libmpv)");
      option("osd-level", "0");
      option("sub", "no");
      // External text sidecars are staged and decoded by the session owner.
      option("sub-auto", "no");
      option("sub-visibility", "no");
      option("secondary-sub-visibility", "no");
      option("secondary-sid", "no");
      option("framedrop", "decoder+vo");
      option("interpolation", "no");
      option("dither", "no");
      option("scale", "bilinear");
      option("cscale", "bilinear");
      option("dscale", "bilinear");
      // Non-Profile-5 sources: one direct OES -> RGBA8 pass instead of an 8K
      // RGBA16F intermediate plus a second 8K pass: -65% video-path bandwidth
      // on Quest 3 (ovrgpuprofiler). Cost: no chroma-location/linear-light
      // processing; R09 RGB mean 0.21/255, p99 5/255, max 40/255 at
      // high-contrast edges.
      option("gpu-dumb-mode", "yes");
#ifndef NDEBUG
      {
        char value[PROP_VALUE_MAX] = {};
        if (__system_property_get("debug.immivio.mpv.max_width", value) > 0)
          max_output_width.store(std::max(0, atoi(value)));
        if (__system_property_get("debug.immivio.mpv.pool", value) > 0)
          reuse_ready_slots.store(std::string(value) != "expand");
        if (__system_property_get("debug.immivio.mpv.gpu_frames", value) > 0)
          max_gpu_frames.store(std::max(0, atoi(value)));
        if (__system_property_get("debug.immivio.mpv.seek_trace", value) > 0)
          debug_seek_trace = std::string(value) == "1";
        if (__system_property_get("debug.immivio.mpv.seek_tail_ms", value) > 0)
          debug_seek_tail_us = static_cast<int64_t>(std::clamp(atoi(value), 250, 5000)) * 1000;
      }
      // Debug-only A/B of render options for GPU profiling, e.g.
      // adb shell setprop debug.immivio.mpv.opts
      // gpu-dumb-mode=yes,fbo-format=rgba8
      char overrides[PROP_VALUE_MAX] = {};
      if (__system_property_get("debug.immivio.mpv.opts", overrides) > 0) {
        std::string list = overrides;
        size_t start = 0;
        while (start < list.size()) {
          const auto end = std::min(list.find(',', start), list.size());
          const auto item = list.substr(start, end - start);
          const auto eq = item.find('=');
          if (eq != std::string::npos) {
            option(item.substr(0, eq).c_str(), item.substr(eq + 1).c_str());
            __android_log_print(ANDROID_LOG_WARN, "ImmivioMpv", "debug option %s", item.c_str());
          }
          start = end + 1;
        }
      }
#endif
      // Debug includes a message for every demuxer read/seek. Non-interleaved
      // high-bitrate MP4s can produce large bursts of these, all forwarded to
      // Android logcat on the control thread. Keep routine playback off that
      // synchronous logging path.
      const char *log_level = "warn";
#ifndef NDEBUG
      char requested_log_level[PROP_VALUE_MAX] = {};
      log_level = "info"; // Retain decoder selection/fallback evidence in Debug builds.
      if (__system_property_get("debug.immivio.mpv.log", requested_log_level) > 0) {
        const std::string requested = requested_log_level;
        if (requested == "no" || requested == "fatal" || requested == "error" ||
            requested == "warn" || requested == "info" || requested == "v" ||
            requested == "debug" || requested == "trace")
          log_level = requested_log_level;
      }
#endif
      checked(mpv_request_log_messages(core, log_level), "MPV source log subscription");
      checked(mpv_initialize(core), "MPV source initialize");
      initialized_us.store(startup_us());
      checked(mpv_hook_add(core, 90, "on_preloaded", 0), "MediaCodec rate hook");
      checked(mpv_observe_property(core, 41, "sub-text", MPV_FORMAT_STRING),
              "MPV subtitle text observation");
      checked(mpv_observe_property(core, 42, "secondary-sub-text", MPV_FORMAT_STRING),
              "MPV secondary subtitle text observation");
      if (layer_surface)
        render_ready.store(true);
      else
        render_thread = std::thread([this, core] { render(core); });
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
      while (!render_ready.load() && !render_failed.load() && !closing.load() &&
             std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
      require(render_ready.load() && !render_failed.load(),
              "MPV shared renderer failed to initialize");
      renderer_ready_us.store(startup_us());
      if (!closing.load()) {
        // From the beginning, start precisely even in speed mode: an edit list
        // can place the first keyframe before 0 (H.264 B-frame preroll). A
        // keyframe start shows that preroll frame with a negative PTS, which is
        // never published, and paused startup then waits forever. Later seeks
        // pass explicit flags, so this per-file option affects only the start.
        const std::string start =
            "start=" + std::to_string(start_ms / 1000.0) + (start_ms == 0 ? ",hr-seek=yes" : "");
        const char *load[] = {"loadfile", path.c_str(), "replace", "-1", start.c_str(), nullptr};
        checked(mpv_command(core, load), "MPV source loadfile");
        load_submitted_us.store(startup_us());
      }
      bool loaded = false;
      auto format_deadline = std::chrono::steady_clock::time_point::max();
      auto next_snapshot = std::chrono::steady_clock::now();
      int64_t retry_position_ms = -1;
      bool retry_exact = true;
      bool retried_active_seek = false;
      while (!closing.load() && !render_failed.load()) {
#ifndef NDEBUG
        if (debug_seek_trace) {
          bool restore = false;
          {
            std::lock_guard<std::mutex> lock(seek_trace_mutex);
            if (seek_trace.started >= 0 && seek_trace.finished < 0 &&
                startup_us() - seek_trace.started >= 12800000) {
              seek_trace.finished = startup_us();
              seek_trace.timed_out = true;
            }
            restore = seek_trace_subscribed.load() && seek_trace.finished >= 0 &&
                      startup_us() > seek_trace.finished + seek_trace.tail_us;
          }
          if (restore) {
            checked(mpv_request_log_messages(core, log_level),
                    "MPV restore numeric seek trace subscription");
            seek_trace_subscribed.store(false);
          }
        }
#endif

        if (loaded)
          dolby_color_mode(core);

        bool set_play = false, play = false, set_audio_track = false, set_audio_gain = false,
             muted = false, set_subtitle = false, seek_exact = true, set_speed = false;
        double speed = 1.0;
        bool set_sync = false, set_secondary = false;
        int secondary_id = 0;
        uint64_t secondary_command = 0;
        int subtitle_ms = 0, audio_ms = 0;
        uint64_t sync_command = 0, import_command = 0;
        std::string import_path, import_title;
#ifndef NDEBUG
        bool set_step = false;
#endif
        int subtitle_id = 0;
        uint64_t subtitle_command = 0;
        int audio_id = -1;
        double volume = 100;
        int64_t seek = -1;
        {
          std::lock_guard<std::mutex> lock(commands_mutex);
          if (loaded) {
            set_sync = sync_dirty;
            sync_dirty = false;
            subtitle_ms = desired_subtitle_ms;
            audio_ms = desired_audio_ms;
            sync_command = desired_sync_command;
            import_path.swap(pending_subtitle_path);
            import_title.swap(pending_subtitle_title);
            import_command = pending_subtitle_command;
            set_play = playing_dirty;
            play = desired_play;
            playing_dirty = false;
            set_speed = speed_dirty;
            speed = desired_speed;
            speed_dirty = false;
#ifndef NDEBUG
            set_step = debug_step_pending;
            debug_step_pending = false;
#endif
            seek = pending_seek_ms;
            seek_exact = pending_seek_exact;
            pending_seek_ms = -1;
            set_audio_track = audio_track_dirty;
            audio_track_dirty = false;
            set_audio_gain = audio_gain_dirty;
            audio_gain_dirty = false;
            audio_id = desired_audio_id;
            volume = desired_volume;
            muted = desired_mute;
            set_subtitle = subtitle_dirty;
            subtitle_dirty = false;
            subtitle_id = desired_subtitle_id;
            subtitle_command = desired_subtitle_command;
            set_secondary = secondary_dirty;
            secondary_dirty = false;
            secondary_id = desired_secondary_id;
            secondary_command = desired_secondary_command;
          }
        }
        if (set_play && !play) {
          checked(mpv_set_property_string(core, "pause", "yes"), "MPV source pause before audio");
          playback_paused.store(true);
        }
        if (set_speed)
          checked(mpv_set_property(core, "speed", MPV_FORMAT_DOUBLE, &speed), "MPV playback speed");
        if (set_audio_track) {
          const auto selected =
              audio_id < 0 ? "auto" : (audio_id == 0 ? "no" : std::to_string(audio_id));
          checked(mpv_set_property_string(core, "aid", selected.c_str()), "MPV audio track");
        }
        if (set_audio_gain) {
          checked(mpv_set_property(core, "volume", MPV_FORMAT_DOUBLE, &volume), "MPV volume");
          int mute = muted ? 1 : 0;
          checked(mpv_set_property(core, "mute", MPV_FORMAT_FLAG, &mute), "MPV mute");
        }
        if (set_audio_track || set_audio_gain)
          audio_commands_applied.fetch_add(1);
        if (set_sync) {
          double sub_seconds = subtitle_ms / 1000.0, audio_seconds = audio_ms / 1000.0;
          checked(mpv_set_property(core, "sub-delay", MPV_FORMAT_DOUBLE, &sub_seconds),
                  "MPV subtitle delay");
          checked(mpv_set_property(core, "secondary-sub-delay", MPV_FORMAT_DOUBLE, &sub_seconds),
                  "MPV secondary subtitle shared delay");
          secondary_command_applied = std::max(secondary_command_applied, sync_command);
          checked(mpv_set_property(core, "audio-delay", MPV_FORMAT_DOUBLE, &audio_seconds),
                  "MPV audio delay");
          subtitle_command_applied = std::max(subtitle_command_applied, sync_command);
        }
        quest::apply_subtitle_selection(
            set_secondary, secondary_id,
            set_subtitle && (import_path.empty() || subtitle_command > import_command), subtitle_id,
            [&] { return property(core, "secondary-sid"); },
            [&](int track) {
              const auto selected = track == 0 ? "no" : std::to_string(track);
              checked(mpv_set_property_string(core, "secondary-sid", selected.c_str()),
                      "MPV secondary subtitle track");
              secondary_command_applied = std::max(secondary_command_applied, secondary_command);
              next_snapshot = std::chrono::steady_clock::now();
            },
            [&] {
              if (import_path.empty())
                return;
              const char *add[] = {"sub-add", import_path.c_str(),
                                   (!set_subtitle || import_command > subtitle_command) ? "select"
                                                                                        : "auto",
                                   import_title.c_str(), nullptr};
              const int added = mpv_command(core, add);
              imported_subtitle_command = import_command;
              subtitle_import_error = added < 0 ? mpv_error_string(added) : "";
              subtitle_command_applied = std::max(subtitle_command_applied, import_command);
            },
            [&](int track) {
              const auto selected =
                  track < 0 ? "auto" : (track == 0 ? "no" : std::to_string(track));
              checked(mpv_set_property_string(core, "sid", selected.c_str()), "MPV subtitle track");
              subtitle_command_applied = std::max(subtitle_command_applied, subtitle_command);
              next_snapshot = std::chrono::steady_clock::now();
            });
        const auto restart = seek_restart_at_us.load();
        const bool missing_seek_frame =
            epoch_floor.load() > last_epoch.load() &&
            (seek_render_failed.load() || (restart >= 0 && startup_us() - restart >= 2000000));
        const bool retrying = seek < 0 && missing_seek_frame && seek_retry_armed.exchange(false);
        if (retrying) {
          seek = retry_position_ms;
          seek_exact = retry_exact;
          seek_frame_retries.fetch_add(1);
        }
        if (seek >= 0) {
          ActiveFlag seeking(seek_in_progress);
          retried_active_seek = retrying;
          seek_render_failed.store(false);
          if (!retrying) {
            retry_position_ms = seek;
            retry_exact = seek_exact;
            seek_retry_armed.store(!layer_surface && hardware);
          }
          seek_requested_at_us.store(startup_us());
          seek_event_at_us.store(-1);
          seek_restart_at_us.store(-1);
          seek_render_at_us.store(-1);
          seek_quiesced_at_us.store(-1);
          seek_command_returned_at_us.store(-1);
          seek_frame_available_at_us.store(-1);
          seek_render_started_at_us.store(-1);
          seek_published_at_us.store(-1);
          seek_acquired_at_us.store(-1);
#ifndef NDEBUG
          if (debug_seek_trace) {
            {
              std::lock_guard<std::mutex> lock(seek_trace_mutex);
              seek_trace = {};
              seek_trace.started = startup_us();
              seek_trace.tail_us = debug_seek_tail_us;
            }
            checked(mpv_request_log_messages(core, "trace"), "MPV numeric seek trace subscription");
            seek_trace_subscribed.store(true);
          }
#endif
          // Flush cannot invalidate a MediaCodec surface while the
          // worker is mapping that surface. The worker still serves
          // advanced-control update tasks while new renders wait.
          const auto idle_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
          while (render_in_progress.load() && !closing.load() && !render_failed.load() &&
                 std::chrono::steady_clock::now() < idle_deadline)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
          if (closing.load())
            break;
          require(!render_in_progress.load() && !render_failed.load(),
                  "MPV seek renderer did not quiesce");
          seek_quiesced_at_us.store(startup_us());
          awaiting_seek_event = true;
          core_eof.store(false);

          playback_seeking.store(true);
          playback_epoch.store(epoch_floor.load());
          playback_pts_us.store(seek * 1000);

          __android_log_print(
              ANDROID_LOG_INFO, "ImmivioMpvSource",
              "Seek request %lld ms; epoch=%llu floor=%llu mode=%s", static_cast<long long>(seek),
              static_cast<unsigned long long>(last_epoch.load()),
              static_cast<unsigned long long>(epoch_floor.load()), seek_exact ? "exact" : "speed");
          seeks_started.fetch_add(1);
          last_seek_exact.store(seek_exact);
          const auto seconds = std::to_string(seek / 1000.0);
          const char *command[] = {"seek", seconds.c_str(),
                                   seek_exact ? "absolute+exact" : "absolute+keyframes", nullptr};
          checked(mpv_command(core, command), "MPV source seek");
          seek_command_returned_at_us.store(startup_us());
          seeks_completed.fetch_add(1);
        }
        if (set_play && play) {
          checked(mpv_set_property_string(core, "pause", "no"), "MPV source play");
          playback_paused.store(false);
        }
#ifndef NDEBUG
        if (set_step) {
          int paused = 0;
          checked(mpv_get_property(core, "pause", MPV_FORMAT_FLAG, &paused),
                  "MPV step pause observation");
          require(paused && !set_play && seek < 0,
                  "Debug frame step requires a paused source without seek/play");
          // 'play' mode advances the decoder without a seek/VO reset.
          const char *command[] = {"frame-step", "1", "play", nullptr};
          checked(mpv_command(core, command), "MPV forward frame step");
          debug_steps_applied.fetch_add(1);
        }
#endif

        const auto *event = mpv_wait_event(core, 0.01);

        require(event != nullptr, "MPV source event unavailable");
        if (event->event_id == MPV_EVENT_HOOK && event->reply_userdata == 90) {
          const auto *hook = static_cast<mpv_event_hook *>(event->data);
          set_decoder_rate(core);

          checked(mpv_hook_continue(core, hook->id), "Continue decoder rate hook");
        } else if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
          const auto *log = static_cast<const mpv_event_log_message *>(event->data);
#ifndef NDEBUG
          if (debug_seek_trace) {
            std::lock_guard<std::mutex> lock(seek_trace_mutex);
            seek_trace.consume(log->prefix, log->text, startup_us());
            // In this opt-in mode raw MPV messages never reach logcat.
          } else
#endif
            __android_log_print(ANDROID_LOG_INFO, "ImmivioMpvSource", "[%s] %s", log->prefix,
                                log->text);
        } else if (event->event_id == MPV_EVENT_PROPERTY_CHANGE && event->reply_userdata == 41) {
          next_snapshot = std::chrono::steady_clock::now();
#ifndef NDEBUG
        } else if (event->event_id == MPV_EVENT_QUEUE_OVERFLOW && debug_seek_trace) {
          std::lock_guard<std::mutex> lock(seek_trace_mutex);
          ++seek_trace.queue_overflows;
#endif
        } else if (event->event_id == MPV_EVENT_FILE_LOADED) {
          int64_t coded_width = 0, coded_height = 0;
          if (mpv_get_property(core, "current-tracks/video/demux-w", MPV_FORMAT_INT64,
                               &coded_width) >= 0 &&
              mpv_get_property(core, "current-tracks/video/demux-h", MPV_FORMAT_INT64,
                               &coded_height) >= 0 &&
              coded_width > 0 && coded_height > 0) {
            snapshot(core);
            check_source_dimensions(coded_width, coded_height);
          }
          if (!loaded && audio)
            for (const auto &[location, title] : audio_files) {
              // "auto": listed for the user, never selected over the video's
              // own audio.
              const char *add[] = {"audio-add", location.c_str(), "auto", title.c_str(), nullptr};
              const int added = mpv_command(core, add);
              __android_log_print(added < 0 ? ANDROID_LOG_WARN : ANDROID_LOG_INFO,
                                  "ImmivioMpvSource", "Extra audio track '%s': %s", title.c_str(),
                                  mpv_error_string(added));
            }
          if (!loaded)
            for (const auto &[location, title] : subtitle_files) {
              // Preserve the CC off/selected state, including a command sent
              // while loading. Godot renders sub-text in its own Label3D; never
              // burn it into the video.
              const char *add[] = {"sub-add", location.c_str(), "auto", title.c_str(), nullptr};
              const int added = mpv_command(core, add);
              __android_log_print(added < 0 ? ANDROID_LOG_WARN : ANDROID_LOG_INFO,
                                  "ImmivioMpvSource", "Extra subtitle track '%s': %s",
                                  title.c_str(), mpv_error_string(added));
            }
          file_loaded_us.store(startup_us());
          loaded = true;
          set_state("ready");
          format_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
        } else if (event->event_id == MPV_EVENT_VIDEO_RECONFIG) {
          if (loaded)
            format(core);
        } else if (event->event_id == MPV_EVENT_PLAYBACK_RESTART) {
          // A previous restart can already be queued when the client
          // submits a seek. It cannot release the new epoch's gate.
          if (awaiting_seek_event.load())
            continue;
          int64_t unset = -1;
          if (seek_requested_at_us.load() >= 0)
            seek_restart_at_us.compare_exchange_strong(unset, startup_us());
#ifndef NDEBUG
          if (debug_seek_trace) {
            {
              std::lock_guard<std::mutex> lock(seek_trace_mutex);
              if (seek_trace.started >= 0 && seek_trace.finished < 0)
                seek_trace.finished = startup_us();
            }
            // Changing the level destroys MPV's pending log buffer.
            // Keep it subscribed through the bounded numeric tail.
          }
#endif
          playback_seeking.store(false);
          if (layer_surface && format(core)) {
            last_epoch.store(playback_epoch.load());
            layer_ready.store(true);
          }
          render_pending.store(true);
          wake.notify_all();
        } else if (event->event_id == MPV_EVENT_SEEK) {
          int64_t unset = -1;
          if (seek_requested_at_us.load() >= 0)
            seek_event_at_us.compare_exchange_strong(unset, startup_us());
          awaiting_seek_event = false;
          core_eof.store(false);
        } else if (event->event_id == MPV_EVENT_END_FILE) {
          const auto *end = static_cast<const mpv_event_end_file *>(event->data);
          if (end->error < 0)
            throw std::runtime_error(std::string("MPV playback: ") + mpv_error_string(end->error));
          set_state(end->reason == MPV_END_FILE_REASON_EOF ? "ended" : "stopped");
          // Preserve EOF slots and the last source frame until consumer
          // retirement.
        }
        if (std::chrono::steady_clock::now() >= next_snapshot) {
          if (loaded && dimensions.load() == 0)
            format(core);
          // Synchronous property reads before FILE_LOADED can wait for the very
          // on_preloaded hook this client still has to consume. Drain events first.
          if (loaded)
            snapshot(core);
          if (loaded && last_epoch.load() == 0 &&
              std::chrono::steady_clock::now() >= format_deadline)
            throw std::runtime_error("MPV decoder produced no video frame");
          if (retried_active_seek && epoch_floor.load() > last_epoch.load() &&
              seek_command_returned_at_us.load() >= 0 &&
              startup_us() - seek_command_returned_at_us.load() >= 15000000)
            throw std::runtime_error("MPV decoder produced no video frame after seek");
          next_snapshot = std::chrono::steady_clock::now() + std::chrono::milliseconds(100);
        }
      }
      if (render_failed.load())
        set_state("failed", "Shared renderer failed; see render_error");
    } catch (const std::exception &failure) {
      set_state("failed", failure.what());
    }
    closing.store(true);
    wake.notify_all();
    // Rendering disposes its context before this ordinary API destroys the
    // core.
    if (render_thread.joinable())
      render_thread.join();
    if (core)
      mpv_terminate_destroy(core);
    done.store(true);
  }
  void allocate(Slot &slot, int width, int height) {
    GLint maximum = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &maximum);
    require(width <= maximum && height <= maximum, "MPV source exceeds device GL texture limit");
    glGenTextures(1, &slot.color);
    glBindTexture(GL_TEXTURE_2D, slot.color);
    glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, width, height);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glGenFramebuffers(1, &slot.fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, slot.fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, slot.color, 0);
    require(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE &&
                glGetError() == GL_NO_ERROR,
            "MPV shared RGBA8 slot allocation failed");
    color_allocations.fetch_add(1);
    color_texture_bytes.fetch_add(static_cast<uint64_t>(width) * height * 4);
  }
  void poll_retirements() {
    for (auto &slot : slots)
      if (slot.phase == Phase::retiring) {
        const auto result = glClientWaitSync(slot.fence, 0, 0);
        require(result != GL_WAIT_FAILED, "MPV consumer retirement fence failed");
        if (result == GL_ALREADY_SIGNALED || result == GL_CONDITION_SATISFIED) {
          glDeleteSync(slot.fence);
          slot.fence = nullptr;
          slot.phase = Phase::free;
          // completed
        }
      }
  }
  bool consumer_holds() {
    for (auto &slot : slots)
      if (slot.phase == Phase::acquired || slot.phase == Phase::retiring)
        return true;
    return false;
  }
  void render(mpv_handle *core) noexcept {
    EGLContext context = EGL_NO_CONTEXT;
    EGLSurface surface = EGL_NO_SURFACE;
    mpv_render_context *renderer = nullptr;
    void *library = nullptr;
    try {
      require(eglBindAPI(EGL_OPENGL_ES_API), "MPV shared EGL GLES binding failed");
      const EGLint attributes[] = {EGL_RENDERABLE_TYPE,
                                   EGL_OPENGL_ES3_BIT_KHR,
                                   EGL_SURFACE_TYPE,
                                   EGL_PBUFFER_BIT,
                                   EGL_RED_SIZE,
                                   8,
                                   EGL_GREEN_SIZE,
                                   8,
                                   EGL_BLUE_SIZE,
                                   8,
                                   EGL_ALPHA_SIZE,
                                   8,
                                   EGL_NONE};
      EGLConfig config = nullptr;
      EGLint count = 0;
      require(eglChooseConfig(display, attributes, &config, 1, &count) && count == 1,
              "MPV shared EGL config unavailable");
      const EGLint version[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
      context = eglCreateContext(display, config, owner_context, version);
      require(context != EGL_NO_CONTEXT, "MPV context sharing with Godot failed");
      const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
      surface = eglCreatePbufferSurface(display, config, size);
      require(surface != EGL_NO_SURFACE && eglMakeCurrent(display, surface, surface, context),
              "MPV shared worker context unavailable");
      library = dlopen("libGLESv3.so", RTLD_NOW | RTLD_LOCAL);
      require(library != nullptr, "MPV GLES symbols unavailable");
      mpv_opengl_init_params init{resolve, library};
      int advanced = 1;
      mpv_render_param params[] = {
          {MPV_RENDER_PARAM_API_TYPE, const_cast<char *>(MPV_RENDER_API_TYPE_OPENGL)},
          {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &init},
          {MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced},
          {MPV_RENDER_PARAM_INVALID, nullptr}};
      checked(mpv_render_context_create(&renderer, core, params),
              "MPV shared render context create");
      mpv_render_context_set_update_callback(renderer, callback, this);
      render_ready.store(true);
      bool needs_frame = false;
      int64_t last_target_us = 0; // render thread only
      double owed_us = 0;         // display time owed to the cap since the last kept frame
      uint64_t cadence_floor = 0;
      uint64_t render_sequence = 0;
      while (true) {
        bool resolve_final = false;
        bool final_resolved = false;
        {
          std::lock_guard<std::mutex> lock(frames_mutex);
          poll_retirements();
          if (!core_eof.load() || final_ticket.source_epoch < epoch_floor.load())
            final_ticket = {};
          resolve_final = core_eof.load() && final_ticket.frame_id == 0;
          final_resolved = core_eof.load() && final_ticket.frame_id != 0;
          if (closing.load() && (abandoned.load() || !consumer_holds()))
            break;
        }
        if (render_pending.exchange(false))
          needs_frame |= (mpv_render_context_update(renderer) & MPV_RENDER_UPDATE_FRAME) != 0;
        const bool forced = force_redraw.exchange(false);
        needs_frame |= forced;
        // Public render IDs name transactions, not decoded images. A further
        // keep-open redraw would replace the terminal ID with a new one and
        // prevent the consumer from completing EOF. Still service update()
        // above; only an explicit redraw or a new epoch may replace this image.
        if (final_resolved && !forced) {
          if (needs_frame && !seek_in_progress.load() && core_eof.load()) {
            // ADVANCED_CONTROL still requires acknowledging FRAME updates.
            // Consume a keep-open redraw without GPU work or a new ticket.
            int skip = 1;
            mpv_render_param retained[] = {{MPV_RENDER_PARAM_SKIP_RENDERING, &skip},
                                           {MPV_RENDER_PARAM_INVALID, nullptr}};
            checked(mpv_render_context_render(renderer, retained), "MPV retained EOF update");
            mpv_render_context_report_swap(renderer);
            skipped.fetch_add(1);
          }
          needs_frame = false;
        }
        bool final_render = false;
        if (resolve_final || (final_resolved && forced)) {
          mpv_render_frame_info info{};
          checked(mpv_render_context_get_info(renderer, {MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info}),
                  "MPV EOF render queue");
          // A core EOF does not identify the last FBO. Drain queued
          // frames first, then resolve the retained current image. Public
          // REDRAW also sets PRESENT, but does not queue a new video image.
          // Recheck on every retry: GPU/slot backpressure must not lose the
          // terminal designation just because needs_frame remains set.
          final_render = !(info.flags & MPV_RENDER_FRAME_INFO_PRESENT) ||
                         ((info.flags & MPV_RENDER_FRAME_INFO_REDRAW));
          needs_frame = true;
        }
        const auto packed = dimensions.load();
        if (!needs_frame || !packed) {
          std::unique_lock<std::mutex> lock(wait_mutex);
          wake.wait_for(lock, std::chrono::milliseconds(2));
          continue;
        }
        if (seek_in_progress.load()) {
          std::unique_lock<std::mutex> lock(wait_mutex);
          wake.wait_for(lock, std::chrono::milliseconds(2));
          continue;
        }
        if (playback_seeking.load()) {
          // mpv_command("seek") queues work on the core. An already
          // queued PRESENT frame can still belong to the old epoch
          // until the core has emitted SEEK. It is not necessarily
          // marked REDRAW, so frame-info alone cannot identify it.
          if (awaiting_seek_event.load()) {
            std::unique_lock<std::mutex> lock(wait_mutex);
            wake.wait_for(lock, std::chrono::milliseconds(2));
            continue;
          }
          mpv_render_frame_info info{};
          checked(mpv_render_context_get_info(renderer, {MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info}),
                  "MPV seek frame info");
          // Serve public render updates while seeking, but do not relabel a
          // retained old redraw as the new generation. Rendering the new frame
          // may itself be needed before mpv sends PLAYBACK_RESTART in
          // advanced-control mode.
          if (!(info.flags & MPV_RENDER_FRAME_INFO_PRESENT) ||
              (info.flags & MPV_RENDER_FRAME_INFO_REDRAW)) {
            std::unique_lock<std::mutex> lock(wait_mutex);
            wake.wait_for(lock, std::chrono::milliseconds(2));
            continue;
          }
          playback_seeking.store(false);
        }
        if (seek_requested_at_us.load() >= 0) {
          int64_t unset = -1;
          seek_frame_available_at_us.compare_exchange_strong(unset, startup_us());
        }
        const int cap = max_fps.load();
        if (cadence_reset.exchange(false) || cadence_floor != epoch_floor.load()) {
          last_target_us = 0;
          owed_us = 0;
          cadence_floor = epoch_floor.load();
        }
        bool stepping = false;
#ifndef NDEBUG
        stepping = debug_step_active.load();
#endif
        const bool waiting_seek_frame = last_epoch.load() < epoch_floor.load();
        if (cap > 0 && !forced && !final_render && !stepping && !waiting_seek_frame) {
          mpv_render_frame_info info{};
          checked(mpv_render_context_get_info(renderer, {MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info}),
                  "MPV cadence frame info");
          const bool timed = (info.flags & MPV_RENDER_FRAME_INFO_PRESENT) &&
                             !(info.flags & MPV_RENDER_FRAME_INFO_REDRAW) && info.target_time > 0;
          if (!timed)
            cadence_untimed.fetch_add(1);
          if (timed) {
            // The pinned libmpv reports target_time in nanoseconds although
            // render.h documents mpv_get_time_us units; detect against the
            // clock.
            const bool ns = info.target_time > mpv_get_time_us(core) * 100;
            cadence_target_ns.store(ns);
            if (ns)
              info.target_time /= 1000;
            // Each source interval adds owed display time; a frame is kept once
            // a full period is owed, so non-integer ratios alternate (30 -> 20
            // keeps 2 of 3). The carried remainder stays under half a period: a
            // source just slower than an integer multiple (59.94 -> 30) never
            // keeps an extra frame.
            const double period_us = 1e6 / cap;
            bool keep = last_target_us == 0;
            if (!keep) {
              owed_us +=
                  std::min(std::max<double>(info.target_time - last_target_us, 0.0), 2 * period_us);
              keep = owed_us >= period_us - 500;
            }
            last_target_us = info.target_time;
            if (!keep) {
              needs_frame = false;
              int skip = 1;
              mpv_render_param dropped[] = {{MPV_RENDER_PARAM_SKIP_RENDERING, &skip},
                                            {MPV_RENDER_PARAM_INVALID, nullptr}};
              checked(mpv_render_context_render(renderer, dropped), "MPV cadence skip");
              mpv_render_context_report_swap(renderer);
              cadence_skipped.fetch_add(1);
              continue;
            }
            owed_us = std::max(0.0, std::min(owed_us - period_us, period_us / 2 - 1000));
          }
        }
        ActiveFlag rendering(render_in_progress);
        // Close the race between the first check and announcing the
        // transaction. Ordinary client APIs never run under this flag.
        if (seek_in_progress.load() || (playback_seeking.load()))
          continue;
        const int width = static_cast<int>(packed >> 32),
                  height = static_cast<int>(packed & 0xffffffffu);
        int out_width = width, out_height = height;
        const int width_cap = max_output_width.load();
        if (width_cap > 0 && width > width_cap) {
          out_width = width_cap & ~1;
          out_height = std::max(
              2,
              static_cast<int>(std::lround(static_cast<double>(height) * out_width / width)) & ~1);
        }
        Slot *target = nullptr;
        const int gpu_limit = max_gpu_frames.load();
        int gpu_pending = 0;
        std::array<bool, std::tuple_size<decltype(slots)>::value> gpu_ready{};
        {
          std::lock_guard<std::mutex> lock(frames_mutex);
          if (gpu_limit > 0) {
            for (size_t i = 0; i < slots.size(); ++i)
              if (slots[i].phase == Phase::ready) {
                const auto result =
                    slots[i].fence ? glClientWaitSync(slots[i].fence, 0, 0) : GL_ALREADY_SIGNALED;
                require(result != GL_WAIT_FAILED, "MPV producer fence polling failed");
                gpu_ready[i] = result == GL_ALREADY_SIGNALED || result == GL_CONDITION_SATISFIED;
                gpu_pending += !gpu_ready[i];
              }
            gpu_pending_peak.store(
                std::max(gpu_pending_peak.load(), static_cast<uint64_t>(gpu_pending)));
          }
          if (!closing.load() && (gpu_limit == 0 || gpu_pending < gpu_limit)) {
            // Only unclaimed ready images can be replaced. Acquired colors
            // cannot be touched until the consumer-context fence completes.
            if (reuse_ready_slots.load()) {
              // Reuse allocated storage before growing the 8K ring. Keep the
              // newest ready image available while its replacement renders.
              // Merely finding a never-used free slot first otherwise allocates
              // all seven textures when the consumer holds producer leases for
              // ordinary playback.
              Slot *oldest_ready = nullptr;
              int ready_count = 0;
              for (auto &slot : slots) {
                if (slot.phase == Phase::free && slot.color && !target)
                  target = &slot;
                if (slot.phase == Phase::ready &&
                    (gpu_limit == 0 || gpu_ready[&slot - slots.data()])) {
                  ++ready_count;
                  if (!oldest_ready || slot.token < oldest_ready->token)
                    oldest_ready = &slot;
                }
              }
              if (!target && ready_count > 1)
                target = oldest_ready;
            }
            if (!target)
              for (auto &slot : slots)
                if (slot.phase == Phase::free) {
                  target = &slot;
                  break;
                }
            if (!target)
              for (auto &slot : slots)
                if (slot.phase == Phase::ready &&
                    (gpu_limit == 0 || gpu_ready[&slot - slots.data()]) &&
                    (!target || slot.token < target->token))
                  target = &slot;
            if (target) {
              if (target->fence) {
                glDeleteSync(target->fence);
                target->fence = nullptr;
              }

              target->phase = Phase::rendering;
            }
          }
        }
        needs_frame = false;
        if (!target) {
          if (final_render || waiting_seek_frame || playback_paused.load() || forced) {
            // A paused seek/redraw can be the only frame that will arrive. Keep
            // it pending until storage is ready instead of dropping it and
            // stalling.
            needs_frame = true;
            if (forced)
              force_redraw.store(true);
            if (gpu_pending > 0)
              gpu_backpressure_waits.fetch_add(1);
            std::unique_lock<std::mutex> lock(wait_mutex);
            wake.wait_for(lock, std::chrono::milliseconds(2));
            continue;
          }
          if (gpu_pending > 0)
            gpu_backpressure_skipped.fetch_add(1);
          int skip = 1;
          mpv_render_param dropped[] = {{MPV_RENDER_PARAM_SKIP_RENDERING, &skip},
                                        {MPV_RENDER_PARAM_INVALID, nullptr}};
          checked(mpv_render_context_render(renderer, dropped), "MPV bounded slot skip");
          mpv_render_context_report_swap(renderer);
          skipped.fetch_add(1);
          continue;
        }
        if (target->color && (target->out_width != out_width || target->out_height != out_height)) {
          color_texture_bytes.fetch_sub(static_cast<uint64_t>(target->out_width) *
                                        target->out_height * 4);
          glDeleteFramebuffers(1, &target->fbo);
          glDeleteTextures(1, &target->color);
          target->fbo = target->color = 0;
        }
        if (!target->color) {
          allocate(*target, out_width, out_height);
          target->out_width = out_width;
          target->out_height = out_height;
        }
        RenderFrame ticket{};
        mpv_opengl_fbo fbo{static_cast<int>(target->fbo), out_width, out_height, GL_RGBA8};
        int flip = 0;
        mpv_render_param frame[] = {{MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
                                    {MPV_RENDER_PARAM_FLIP_Y, &flip},
                                    {MPV_RENDER_PARAM_INVALID, nullptr}};
        const auto render_started = std::chrono::steady_clock::now();
#ifndef NDEBUG
        mpv_render_frame_info trace_info{};
        const bool trace_render = debug_seek_trace.load() && seek_trace_subscribed.load();
        if (trace_render) {
          checked(mpv_render_context_get_info(renderer,
                                              {MPV_RENDER_PARAM_NEXT_FRAME_INFO, &trace_info}),
                  "MPV diagnostic render frame info");
          const auto clock_us = mpv_get_time_us(core);
          const auto target_us = trace_info.target_time > clock_us * 100
                                     ? trace_info.target_time / 1000
                                     : trace_info.target_time;
          std::lock_guard<std::mutex> lock(seek_trace_mutex);
          seek_trace.render_start(startup_us(),
                                  trace_info.target_time > 0 ? target_us - clock_us : 0);
        }
#endif
        if (seek_requested_at_us.load() >= 0 && playback_epoch.load() >= epoch_floor.load()) {
          int64_t unset = -1;
          seek_render_started_at_us.compare_exchange_strong(unset, startup_us());
        }
        const int render_result = mpv_render_context_render(renderer, frame);
        const auto render_us =
            static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(
                                      std::chrono::steady_clock::now() - render_started)
                                      .count());
        render_call_count.fetch_add(1);
        render_call_us.fetch_add(render_us);
        render_call_max_us.store(std::max(render_call_max_us.load(), render_us));
#ifndef NDEBUG
        if (trace_render) {
          std::lock_guard<std::mutex> lock(seek_trace_mutex);
          seek_trace.render_done(startup_us(), render_us,
                                 trace_info.flags & MPV_RENDER_FRAME_INFO_PRESENT,
                                 trace_info.flags & MPV_RENDER_FRAME_INFO_REDRAW);
        }
#endif
        mpv_render_context_report_swap(renderer);
        if (render_result >= 0) {
          ticket.flags = FRAME_HAS_IMAGE | FRAME_CLOCK_VALID | FRAME_RENDER_VALID;
          ticket.frame_id = ++render_sequence;
          ticket.render_sequence = render_sequence;
          ticket.source_epoch = playback_epoch.load();
          ticket.media_pts_us = playback_pts_us.load();
          ticket.width = width;
          ticket.height = height;
          ticket.crop_x1 = width;
          ticket.crop_y1 = height;
          if (dolby_profile5.load())
            dolby_frames.fetch_add(1);
        }
        if (render_result == MPV_ERROR_GENERIC && waiting_seek_frame && seek_retry_armed.load()) {
          std::lock_guard<std::mutex> lock(frames_mutex);
          target->phase = Phase::free;
          seek_render_failed.store(true);
          continue;
        }
        checked(render_result, "MPV immutable color render");
        rendered.fetch_add(1);
        if (seek_requested_at_us.load() >= 0 && ticket.source_epoch >= epoch_floor.load()) {
          int64_t unset = -1;
          seek_render_at_us.compare_exchange_strong(unset, startup_us());
        }
        const uint64_t required = FRAME_HAS_IMAGE | FRAME_CLOCK_VALID | FRAME_RENDER_VALID;
        const bool valid = (ticket.flags & required) == required && ticket.source_epoch > 0 &&
                           ticket.frame_id > 0 && ticket.media_pts_us >= 0 &&
                           ticket.media_pts_us <= std::numeric_limits<int64_t>::max() / 1000;
        std::lock_guard<std::mutex> lock(frames_mutex);
        if (!valid && !closing.load()) {
          invalid_flags.store(ticket.flags);
          invalid_frame_id.store(ticket.frame_id);
          invalid_pts_us.store(ticket.media_pts_us);
        }
        if (!valid || closing.load()) {
          invalid_frames.fetch_add(!valid);
          target->phase = Phase::free;

          continue;
        }
        const bool default_crop = ticket.crop_x0 == 0 && ticket.crop_y0 == 0 &&
                                  ticket.crop_x1 == 0 && ticket.crop_y1 == 0;
        const bool full_crop = ticket.crop_x0 == 0 && ticket.crop_y0 == 0 &&
                               ticket.crop_x1 == width && ticket.crop_y1 == height;
        require(ticket.width == width && ticket.height == height && ticket.rotation_degrees == 0 &&
                    (default_crop || full_crop),
                "MPV transformed source needs an explicit format mapping "
                "before publication");
        auto observed_epoch = last_epoch.load();
        while (observed_epoch < ticket.source_epoch &&
               !last_epoch.compare_exchange_weak(observed_epoch, ticket.source_epoch)) {
        }
        if (final_render && core_eof.load() && ticket.source_epoch >= epoch_floor.load()) {
          glFlush();
          final_ticket = ticket;
        }
        // A redraw may overwrite an unclaimed ready slot. Its valid
        // current image must remain available until acquired, including
        // keep-open EOF. Only suppress an image already consumed.
        if ((!forced && ticket.frame_id == last_acquired_id &&
             ticket.source_epoch == last_acquired_epoch) ||
            ticket.source_epoch < epoch_floor.load()) {
          target->phase = Phase::free;

          continue;
        }
        require(token_sequence < static_cast<uint64_t>(std::numeric_limits<int64_t>::max()),
                "MPV source lease counter exhausted");
        target->fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
        require(target->fence != nullptr && glGetError() == GL_NO_ERROR,
                "MPV producer completion fence failed");
        glFlush();
        target->ticket = ticket;
        target->token = ++token_sequence;
        target->allow_repeat = forced;
        target->phase = Phase::ready;
        published.fetch_add(1);
        if (seek_requested_at_us.load() >= 0 && ticket.source_epoch >= epoch_floor.load()) {
          int64_t unset = -1;
          seek_published_at_us.compare_exchange_strong(unset, startup_us());
        }
        int64_t unset = -1;
        first_published_us.compare_exchange_strong(unset, startup_us());
      }
    } catch (const std::exception &failure) {
      {
        std::lock_guard<std::mutex> lock(frames_mutex);
        render_error = failure.what();
      }
      render_failed.store(true);
      wake.notify_all();
    }
    if (renderer) {
      mpv_render_context_set_update_callback(renderer, nullptr, nullptr);
      mpv_render_context_free(renderer);
    }
    // Closing after failure also waits for any previously issued consumer
    // leases.
    if (context != EGL_NO_CONTEXT && eglGetCurrentContext() == context) {
      while (!abandoned.load()) {
        bool held = false;
        try {
          std::lock_guard<std::mutex> lock(frames_mutex);
          poll_retirements();
          held = consumer_holds();
        } catch (...) {
          render_failed.store(true);
          break;
        }
        if (!held)
          break;
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
      }
      {
        std::lock_guard<std::mutex> lock(frames_mutex);
        for (auto &slot : slots) {
          if (slot.fence)
            glDeleteSync(slot.fence);
          slot.fence = nullptr;
          glDeleteFramebuffers(1, &slot.fbo);
          glDeleteTextures(1, &slot.color);
          slot.fbo = slot.color = 0;
          slot.phase = Phase::free;
        }
        color_texture_bytes.store(0);
      }
      if (glGetError() != GL_NO_ERROR)
        render_failed.store(true);
      if (!eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT))
        render_failed.store(true);
    }
    if (surface != EGL_NO_SURFACE && !eglDestroySurface(display, surface))
      render_failed.store(true);
    if (context != EGL_NO_CONTEXT && !eglDestroyContext(display, context))
      render_failed.store(true);
    if (library)
      dlclose(library);
    // The EGL display belongs to Godot: never eglTerminate it here.
  }
  std::string acquire_frame() {
    if (layer_surface)
      return "";
    owner();
    if (closing.load() || render_failed.load())
      return "";
    std::lock_guard<std::mutex> lock(frames_mutex);
    if (closing.load() || render_failed.load())
      return "";
    Slot *newest = nullptr;
    for (auto &slot : slots)
      if (slot.phase == Phase::ready && slot.token > last_acquired_token &&
          slot.ticket.source_epoch >= epoch_floor.load() &&
          (slot.allow_repeat || slot.ticket.frame_id != last_acquired_id ||
           slot.ticket.source_epoch != last_acquired_epoch)) {
        const auto result = glClientWaitSync(slot.fence, 0, 0);
        require(result != GL_WAIT_FAILED, "MPV shared producer fence cannot be observed by Godot");
        if ((result == GL_ALREADY_SIGNALED || result == GL_CONDITION_SATISFIED) &&
            (!newest || slot.token > newest->token))
          newest = &slot;
      }
    if (!newest)
      return "";
    glDeleteSync(newest->fence);
    newest->fence = nullptr;
    require(glIsTexture(newest->color), "MPV shared texture is invisible in Godot context");
    newest->phase = Phase::acquired;
    last_acquired_token = newest->token;
    acquired.fetch_add(1);
#ifndef NDEBUG
    if (debug_seek_trace && seek_trace_subscribed) {
      std::lock_guard<std::mutex> trace_lock(seek_trace_mutex);
      seek_trace.acquire(startup_us());
    }
#endif
    if (seek_requested_at_us.load() >= 0) {
      int64_t unset = -1;
      seek_acquired_at_us.compare_exchange_strong(unset, startup_us());
    }
#ifndef NDEBUG
    if ((last_acquired_id != newest->ticket.frame_id ||
         last_acquired_epoch != newest->ticket.source_epoch) &&
        debug_step_active.exchange(false))
      debug_step_images.fetch_add(1);
#endif
    last_acquired_id = newest->ticket.frame_id;
    last_acquired_epoch = newest->ticket.source_epoch;
    const auto &t = newest->ticket;
    double par;
    std::string stereo;
    {
      std::lock_guard<std::mutex> lock(status_mutex);
      par = pixel_aspect;
      stereo = stereo_mode;
    }
    return "{\"producer_token\":" + std::to_string(newest->token) +
           ",\"color_texture_id\":" + std::to_string(newest->color) +
           ",\"frame_id\":" + std::to_string(t.frame_id) +
           ",\"pts_us\":" + std::to_string(t.media_pts_us) +
           ",\"source_epoch\":" + std::to_string(t.source_epoch) +
           ",\"render_sequence\":" + std::to_string(t.render_sequence) +
           ",\"source_flags\":" + std::to_string(t.flags) +
           ",\"width\":" + std::to_string(newest->out_width) +
           ",\"height\":" + std::to_string(newest->out_height) +
           ",\"source_width\":" + std::to_string(t.width) +
           ",\"source_height\":" + std::to_string(t.height) +
           ",\"pixel_aspect\":" + std::to_string(par) + ",\"stereo_mode\":" + quote(stereo) +
           ",\"source_crop\":[" + std::to_string(t.crop_x0) + "," + std::to_string(t.crop_y0) +
           "," + std::to_string(t.crop_x1) + "," + std::to_string(t.crop_y1) +
           "],\"rotation_degrees\":" + std::to_string(t.rotation_degrees) +
           ",\"color_target\":\"GL_TEXTURE_2D\",\"color_format\":\"GL_RGBA8\","
           "\"owner_context_shared\":true,\"producer_fence_ready\":true," +
           "\"source_ticket_valid\":true,\"source_pts_verified\":" + "false" +
           ",\"source_ticket_origin\":" + quote("standard_libmpv_render") +
           ",\"immutable_color_frame\":true,\"coords\":\"top-left; MPV "
           "FLIP_Y=0\"}";
  }
  bool release_frame(uint64_t token) {
    owner();
    std::lock_guard<std::mutex> lock(frames_mutex);
    for (auto &slot : slots)
      if (slot.token == token && slot.phase == Phase::acquired) {
        // Called after the last consumer command, including a copy or engine
        // draw.
        slot.fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
        require(slot.fence != nullptr, "MPV consumer release fence unavailable");
        glFlush();
        slot.phase = Phase::retiring;
        released.fetch_add(1);
        wake.notify_one();
        return true;
      }
    return false;
  }
  void frame_code(uint64_t token, unsigned char *output) {
    owner();
    std::lock_guard<std::mutex> lock(frames_mutex);
    const Slot *selected = nullptr;
    for (auto &slot : slots)
      if (slot.token == token && slot.phase == Phase::acquired)
        selected = &slot;
    require(selected && selected->ticket.width == 1280 && selected->ticket.height == 640,
            "Code samples require a held 1280x640 identity fixture");
    GLint read_fbo = 0, pack = 0, alignment = 0, row_length = 0, skip_rows = 0, skip_pixels = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read_fbo);
    glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &pack);
    glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
    glGetIntegerv(GL_PACK_ROW_LENGTH, &row_length);
    glGetIntegerv(GL_PACK_SKIP_ROWS, &skip_rows);
    glGetIntegerv(GL_PACK_SKIP_PIXELS, &skip_pixels);
    GLuint fbo = 0;
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                           selected->color, 0);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glPixelStorei(GL_PACK_ROW_LENGTH, 0);
    glPixelStorei(GL_PACK_SKIP_ROWS, 0);
    glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
    const bool complete = glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
    if (complete) {
      // One diagnostic scanline avoids 24 separate mobile tile resolves.
      // Only the same 24 centers are returned; no full-frame CPU copy.
      std::array<unsigned char, 1280 * 4> row{};
      glReadPixels(0, 96, 1280, 1, GL_RGBA, GL_UNSIGNED_BYTE, row.data());
      for (int eye = 0; eye < 2; ++eye)
        for (int bit = 0; bit < 12; ++bit)
          for (int channel = 0; channel < 4; ++channel)
            output[(eye * 12 + bit) * 4 + channel] = row[(eye * 640 + 36 + bit * 50) * 4 + channel];
    }
    const auto status = glGetError();
    glBindFramebuffer(GL_READ_FRAMEBUFFER, read_fbo);
    glDeleteFramebuffers(1, &fbo);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, pack);
    glPixelStorei(GL_PACK_ALIGNMENT, alignment);
    glPixelStorei(GL_PACK_ROW_LENGTH, row_length);
    glPixelStorei(GL_PACK_SKIP_ROWS, skip_rows);
    glPixelStorei(GL_PACK_SKIP_PIXELS, skip_pixels);
    require(complete && status == GL_NO_ERROR, "Shared source calibration readback failed");
  }
  std::string status() {
    std::string snapshot, state_copy, error_copy, render_error_copy, final_copy = "null";
    int held = 0, retiring = 0;
    double layer_aspect = 1.0;
    std::string layer_stereo;
    {
      std::lock_guard<std::mutex> lock(status_mutex);
      snapshot = details;
      state_copy = state;
      error_copy = error;
      layer_aspect = pixel_aspect;
      layer_stereo = stereo_mode;
    }
    {
      std::lock_guard<std::mutex> lock(frames_mutex);
      render_error_copy = render_error;
      if (core_eof.load() && final_ticket.frame_id > 0 &&
          final_ticket.source_epoch >= epoch_floor.load())
        final_copy = "{\"source_epoch\":" + std::to_string(final_ticket.source_epoch) +
                     ",\"frame_id\":" + std::to_string(final_ticket.frame_id) +
                     ",\"pts_us\":" + std::to_string(final_ticket.media_pts_us) +
                     ",\"render_sequence\":" + std::to_string(final_ticket.render_sequence) + "}";
      for (auto &slot : slots) {
        held += slot.phase == Phase::acquired;
        retiring += slot.phase == Phase::retiring;
      }
    }
    std::string trace = "null";
    bool trace_drained = true;
#ifndef NDEBUG
    if (debug_seek_trace) {
      std::lock_guard<std::mutex> lock(seek_trace_mutex);
      trace = seek_trace.json();
      trace_drained = seek_trace.finished >= 0 && !seek_trace_subscribed.load();
    }
#endif
    const auto size = dimensions.load();
    const auto submitted = layer_surface ? surface_release_counter() - surface_base_frames : 0;
    const std::string layer =
        std::string("\"surface\":") + (layer_surface ? "true" : "false") +
        ",\"surface_submitted_frames\":" + std::to_string(submitted) + ",\"surface_ready\":" +
        (layer_ready.load() && !playback_seeking.load() && last_epoch.load() >= epoch_floor.load()
             ? "true"
             : "false") +
        ",\"surface_format\":{\"width\":" + std::to_string(size >> 32) +
        ",\"height\":" + std::to_string(size & 0xffffffffu) +
        ",\"pixel_aspect\":" + std::to_string(layer_aspect) +
        ",\"stereo_mode\":" + quote(layer_stereo) +
        ",\"source_rotation_degrees\":" + std::to_string(layer_rotation.load()) + "},";
    return "{" + layer + "\"backend\":\"Android_libmpv\",\"state\":" + quote(state_copy) +
           ",\"error\":" + quote(error_copy) + ",\"render_error\":" + quote(render_error_copy) +

           ",\"done\":" + (done.load() ? "true" : "false") +
           ",\"render_failed\":" + (render_failed.load() ? "true" : "false") +
           ",\"closing\":" + (closing.load() ? "true" : "false") +
           ",\"seek_frame_retries\":" + std::to_string(seek_frame_retries.load()) +
           ",\"rendered\":" + std::to_string(rendered.load()) +
           ",\"published\":" + std::to_string(published.load()) +
           ",\"render_call_count\":" + std::to_string(render_call_count.load()) +
           ",\"seek_requested_at_us\":" + std::to_string(seek_requested_at_us.load()) +
           ",\"seek_event_at_us\":" + std::to_string(seek_event_at_us.load()) +
           ",\"seek_restart_at_us\":" + std::to_string(seek_restart_at_us.load()) +
           ",\"seek_render_at_us\":" + std::to_string(seek_render_at_us.load()) +
           ",\"seek_quiesced_at_us\":" + std::to_string(seek_quiesced_at_us.load()) +
           ",\"seek_command_returned_at_us\":" +
           std::to_string(seek_command_returned_at_us.load()) +
           ",\"seek_frame_available_at_us\":" + std::to_string(seek_frame_available_at_us.load()) +
           ",\"seek_render_started_at_us\":" + std::to_string(seek_render_started_at_us.load()) +
           ",\"seek_published_at_us\":" + std::to_string(seek_published_at_us.load()) +
           ",\"seek_acquired_at_us\":" + std::to_string(seek_acquired_at_us.load()) +
           ",\"seek_trace\":" + trace +
           ",\"seek_trace_drained\":" + (trace_drained ? "true" : "false") +
           ",\"render_call_us\":" + std::to_string(render_call_us.load()) +
           ",\"render_call_max_us\":" + std::to_string(render_call_max_us.load()) +
           ",\"max_gpu_frames\":" + std::to_string(max_gpu_frames.load()) +
           ",\"gpu_pending_peak\":" + std::to_string(gpu_pending_peak.load()) +
           ",\"gpu_backpressure_skipped\":" + std::to_string(gpu_backpressure_skipped.load()) +
           ",\"gpu_backpressure_waits\":" + std::to_string(gpu_backpressure_waits.load()) +
           ",\"color_allocations\":" + std::to_string(color_allocations.load()) +
           ",\"color_texture_bytes\":" + std::to_string(color_texture_bytes.load()) +
           ",\"reuse_ready_slots\":" + (reuse_ready_slots.load() ? "true" : "false") +
           ",\"skipped\":" + std::to_string(skipped.load()) +
           ",\"acquired\":" + std::to_string(acquired.load()) +
           ",\"released\":" + std::to_string(released.load()) +
           ",\"held_slots\":" + std::to_string(held) +
           ",\"last_source_epoch\":" + std::to_string(last_epoch.load()) +
           ",\"epoch_floor\":" + std::to_string(epoch_floor.load()) +
           ",\"seeks_started\":" + std::to_string(seeks_started.load()) +
           ",\"seeks_completed\":" + std::to_string(seeks_completed.load()) +
           ",\"seek_mode\":" + quote(last_seek_exact.load() ? "exact" : "speed") +
           ",\"startup_native\":{\"scope\":\"elapsed_us_since_source_"
           "creation\",\"initialized_us\":" +
           std::to_string(initialized_us.load()) +
           ",\"renderer_ready_us\":" + std::to_string(renderer_ready_us.load()) +
           ",\"load_submitted_us\":" + std::to_string(load_submitted_us.load()) +
           ",\"file_loaded_us\":" + std::to_string(file_loaded_us.load()) +
           ",\"first_published_us\":" + std::to_string(first_published_us.load()) + "}" +
           ",\"invalid_frames\":" + std::to_string(invalid_frames.load()) +
           ",\"invalid_last\":{\"flags\":" + std::to_string(invalid_flags.load()) +
           ",\"frame_id\":" + std::to_string(invalid_frame_id.load()) +
           ",\"pts_us\":" + std::to_string(invalid_pts_us.load()) + "}" +
           ",\"audio_commands_applied\":" + std::to_string(audio_commands_applied.load()) +
           ",\"frame_cap_fps\":" + std::to_string(max_fps.load()) +
           ",\"max_output_width\":" + std::to_string(max_output_width.load()) +
           ",\"cadence_skipped\":" + std::to_string(cadence_skipped.load()) +
           ",\"cadence_untimed\":" + std::to_string(cadence_untimed.load()) +
           ",\"cadence_target_ns\":" + (cadence_target_ns.load() ? "true" : "false") +
#ifndef NDEBUG
           ",\"debug_steps_applied\":" + std::to_string(debug_steps_applied.load()) +
           ",\"debug_step_images\":" + std::to_string(debug_step_images.load()) +
#endif
           ",\"eof_source_resolved\":" + (final_copy == "null" ? "false" : "true") +
           ",\"eof_source_ticket\":" + final_copy +
           ",\"retiring_slots\":" + std::to_string(retiring) + ",\"details\":" + snapshot + "}";
  }
};
std::mutex registry_mutex;
std::unordered_map<jlong, std::shared_ptr<Source>> registry;
jlong next_handle = 0;
std::shared_ptr<Source> find(jlong handle) {
  std::lock_guard<std::mutex> lock(registry_mutex);
  const auto it = registry.find(handle);
  require(it != registry.end(), "Unknown MPV source handle");
  return it->second;
}
void error(JNIEnv *env, const std::exception &failure) {
  if (!env->ExceptionCheck()) {
    auto type = env->FindClass("java/lang/IllegalStateException");
    if (type)
      env->ThrowNew(type, failure.what());
  }
}
} // namespace

extern "C" JNIEXPORT jlong JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_create(
    JNIEnv *env, jclass, jobject context, jstring path, jint start, jboolean hardware,
    jboolean audio, jint max_width, jobjectArray audio_files, jobjectArray subtitle_files,
    jboolean exact_start, jobject output_surface) {
  try {
    require(path && start >= 0, "Invalid MPV local source request");
    quest_mpv_initialize_android(env, context);
    const char *utf = env->GetStringUTFChars(path, nullptr);
    require(utf != nullptr, "MPV local path unavailable");
    std::string file = utf;
    env->ReleaseStringUTFChars(path, utf);
    const bool local = !file.empty() && file.front() == '/';
    const bool descriptor = file.rfind("fd://", 0) == 0 && file.size() > 5 &&
                            file.find_first_not_of("0123456789", 5) == std::string::npos;
    // Network library sources: the loopback SMB proxy and LAN DLNA servers
    // (plain HTTP media URLs).
    const bool network = (file.rfind("http://", 0) == 0 || file.rfind("https://", 0) == 0) &&
                         file.find_first_of(" \r\n") == std::string::npos;
    require(local || descriptor || network,
            "MPV source requires a local path, owned descriptor or HTTP media URL");
    require(max_width >= 0 && max_width <= 8192, "MPV output width cap out of range");
    // Alternating location/title; locations follow the same rules as the video
    // itself.
    auto read_tracks = [env](jobjectArray files) {
      std::vector<std::pair<std::string, std::string>> extra;
      const jsize items = files ? env->GetArrayLength(files) : 0;
      require(items % 2 == 0 && items <= 16, "MPV extra track list must be location/title pairs");
      for (jsize i = 0; i < items; i += 2) {
        std::array<std::string, 2> pair;
        for (int k = 0; k < 2; ++k) {
          auto *item = static_cast<jstring>(env->GetObjectArrayElement(files, i + k));
          require(item != nullptr, "MPV extra track entry missing");
          const char *chars = env->GetStringUTFChars(item, nullptr);
          require(chars != nullptr, "MPV extra track text unavailable");
          pair[k] = chars;
          env->ReleaseStringUTFChars(item, chars);
          env->DeleteLocalRef(item);
        }
        const auto &where = pair[0];
        const bool ok = (!where.empty() && where.front() == '/') ||
                        (where.rfind("fd://", 0) == 0 && where.size() > 5 &&
                         where.find_first_not_of("0123456789", 5) == std::string::npos) ||
                        ((where.rfind("http://", 0) == 0 || where.rfind("https://", 0) == 0) &&
                         where.find_first_of(" \r\n") == std::string::npos);
        require(ok, "MPV extra track requires a local path, owned descriptor "
                    "or HTTP URL");
        extra.emplace_back(pair[0], pair[1]);
      }
      return extra;
    };
    auto source = std::make_shared<Source>(file, hardware == JNI_TRUE, audio == JNI_TRUE, start,
                                           read_tracks(audio_files), read_tracks(subtitle_files),
                                           exact_start == JNI_TRUE);
    if (output_surface)
      source->layer_surface = std::make_unique<GlobalSurface>(env, output_surface);
    source->max_output_width.store(max_width); // before any render; fixed for this source
    std::lock_guard<std::mutex> lock(registry_mutex);
    require(registry.size() < 2 && next_handle < std::numeric_limits<jlong>::max(),
            "MPV source capacity exhausted");
    const auto id = ++next_handle;
    source->start();
    registry.emplace(id, std::move(source));
    return id;
  } catch (const std::exception &failure) {
    error(env, failure);
    return 0;
  }
}
extern "C" JNIEXPORT jstring JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_acquire(JNIEnv *env, jclass, jlong handle) {
  try {
    return env->NewStringUTF(find(handle)->acquire_frame().c_str());
  } catch (const std::exception &failure) {
    error(env, failure);
    return nullptr;
  }
}
extern "C" JNIEXPORT jboolean JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_release(
    JNIEnv *env, jclass, jlong handle, jlong token) {
  try {
    require(token > 0, "MPV producer lease invalid");
    return find(handle)->release_frame(token) ? JNI_TRUE : JNI_FALSE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}
extern "C" JNIEXPORT void JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setPlaying(
    JNIEnv *env, jclass, jlong handle, jboolean playing) {
  try {
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (!source->closing.load()) {
      source->desired_play = playing == JNI_TRUE;
      source->playing_dirty = true;
    }
  } catch (const std::exception &failure) {
    error(env, failure);
  }
}
#ifndef NDEBUG
extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvMotionDiagnostics_stepFrame(JNIEnv *env, jclass,
                                                                   jlong handle) {
  try {
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() || source->render_failed.load() || source->core_eof.load() ||
        source->desired_play || source->playing_dirty || source->pending_seek_ms >= 0 ||
        source->acquired.load() == 0 || source->released.load() != source->acquired.load() ||
        source->debug_steps_applied.load() >= 180 || source->debug_step_active.exchange(true))
      return JNI_FALSE;
    source->debug_step_pending = true;
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}
#endif
extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setHdrToSdr(JNIEnv *env, jclass, jlong handle,
                                                                jboolean enabled) {
  try {
    auto source = find(handle);
    if (source->closing.load())
      return JNI_FALSE;
    source->hdr_to_sdr.store(enabled == JNI_TRUE);
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}
extern "C" JNIEXPORT jboolean JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setSpeed(
    JNIEnv *env, jclass, jlong handle, jdouble speed) {
  try {
    if (!std::isfinite(speed) || speed < 0.25 || speed > 3.0)
      return JNI_FALSE;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load())
      return JNI_FALSE;
    source->desired_speed = speed;
    source->speed_dirty = true;
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}
extern "C" JNIEXPORT jboolean JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setAudio(
    JNIEnv *env, jclass, jlong handle, jint track, jdouble volume, jboolean muted) {
  try {
    if (track < -1 || !immivio::audio_volume_supported(volume))
      return JNI_FALSE;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() || !source->audio ||
        (track > 0 && std::find(source->audio_track_ids.begin(), source->audio_track_ids.end(),
                                track) == source->audio_track_ids.end()))
      return JNI_FALSE;
    if (track != source->desired_audio_id) {
      source->desired_audio_id = track;
      source->audio_track_dirty = true;
    }
    source->desired_volume = volume;
    source->desired_mute = muted == JNI_TRUE;
    source->audio_gain_dirty = true;
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}
extern "C" JNIEXPORT jlong JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setSubtitle(
    JNIEnv *env, jclass, jlong handle, jint track) {
  try {
    if (track < -1)
      return 0;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() ||
        source->subtitle_requests >= static_cast<uint64_t>(std::numeric_limits<jlong>::max()) ||
        (track > 0 &&
         std::find(source->subtitle_track_ids.begin(), source->subtitle_track_ids.end(), track) ==
             source->subtitle_track_ids.end()))
      return 0;
    source->desired_subtitle_id = track;
    source->desired_subtitle_command = ++source->subtitle_requests;
    source->subtitle_dirty = true;
    source->wake.notify_one();
    return static_cast<jlong>(source->desired_subtitle_command);
  } catch (const std::exception &failure) {
    error(env, failure);
    return 0;
  }
}
extern "C" JNIEXPORT jlong JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setSecondarySubtitle(JNIEnv *env, jclass,
                                                                         jlong handle, jint track) {
  try {
    if (track < 0)
      return 0;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() ||
        source->subtitle_requests >= static_cast<uint64_t>(std::numeric_limits<jlong>::max()) ||
        (track > 0 &&
         std::find(source->text_subtitle_track_ids.begin(), source->text_subtitle_track_ids.end(),
                   track) == source->text_subtitle_track_ids.end()))
      return 0;
    source->desired_secondary_id = track;
    source->desired_secondary_command = ++source->subtitle_requests;
    source->secondary_dirty = true;
    source->wake.notify_one();
    return static_cast<jlong>(source->desired_secondary_command);
  } catch (const std::exception &failure) {
    error(env, failure);
    return 0;
  }
}
extern "C" JNIEXPORT jlong JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setSync(
    JNIEnv *env, jclass, jlong handle, jint subtitle_ms, jint audio_ms) {
  try {
    if (subtitle_ms < -10000 || subtitle_ms > 10000 || audio_ms < -10000 || audio_ms > 10000)
      return 0;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() ||
        source->subtitle_requests >= static_cast<uint64_t>(std::numeric_limits<jlong>::max()))
      return 0;
    source->desired_subtitle_ms = subtitle_ms;
    source->desired_audio_ms = audio_ms;
    source->desired_sync_command = ++source->subtitle_requests;
    source->sync_dirty = true;
    source->wake.notify_one();
    return static_cast<jlong>(source->desired_sync_command);
  } catch (const std::exception &failure) {
    error(env, failure);
    return 0;
  }
}
extern "C" JNIEXPORT jlong JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_addSubtitle(
    JNIEnv *env, jclass, jlong handle, jstring path, jstring title) {
  try {
    require(path && title, "Subtitle path/title missing");
    auto read = [&](jstring input) {
      const char *utf = env->GetStringUTFChars(input, nullptr);
      require(utf, "Subtitle text unavailable");
      std::string value(utf);
      env->ReleaseStringUTFChars(input, utf);
      return value;
    };
    const auto file = read(path), label = read(title);
    if (file.empty() || file.front() != '/' || file.size() > 8192 || label.size() > 1024)
      return 0;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() || !source->pending_subtitle_path.empty() ||
        source->subtitle_requests >= static_cast<uint64_t>(std::numeric_limits<jlong>::max()))
      return 0;
    source->pending_subtitle_path = file;
    source->pending_subtitle_title = label;
    source->pending_subtitle_command = ++source->subtitle_requests;
    source->wake.notify_one();
    return static_cast<jlong>(source->pending_subtitle_command);
  } catch (const std::exception &failure) {
    error(env, failure);
    return 0;
  }
}
extern "C" JNIEXPORT jbyteArray JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_subtitleBitmap(JNIEnv *env, jclass,
                                                                   jlong handle, jlong version) {
  try {
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->status_mutex);
    if (version <= 0 || source->closing.load() || source->seek_in_progress.load() ||
        source->last_epoch.load() < source->epoch_floor.load() ||
        static_cast<uint64_t>(version) != source->published_pgs_version)
      return env->NewByteArray(0);
    const auto &pixels = source->published_pgs_pixels;
    auto result = env->NewByteArray(static_cast<jsize>(pixels.size()));
    if (result && !pixels.empty())
      env->SetByteArrayRegion(result, 0, static_cast<jsize>(pixels.size()),
                              reinterpret_cast<const jbyte *>(pixels.data()));
    return result;
  } catch (const std::exception &failure) {
    error(env, failure);
    return nullptr;
  }
}
extern "C" JNIEXPORT jstring JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_subtitleStatus(JNIEnv *env, jclass,
                                                                   jlong handle,
                                                                   jlong after_sequence) {
  try {
    require(after_sequence >= 0, "MPV subtitle sequence invalid");
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->status_mutex);
    if (source->published_subtitle_sequence <= static_cast<uint64_t>(after_sequence))
      return env->NewStringUTF("");
    const auto now = std::chrono::duration_cast<std::chrono::nanoseconds>(
                         std::chrono::steady_clock::now().time_since_epoch())
                         .count();
    auto json = source->subtitle_snapshot;
    json.pop_back();
    json += ",\"age_ms\":" +
            std::to_string(std::max<int64_t>(0, (now - source->published_subtitle_ns) / 1000000)) +
            "}";
    return env->NewStringUTF(json.c_str());
  } catch (const std::exception &failure) {
    error(env, failure);
    return nullptr;
  }
}
extern "C" JNIEXPORT jboolean JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_seek(
    JNIEnv *env, jclass, jlong handle, jlong position, jboolean exact) {
  try {
    require(position >= 0 && position <= std::numeric_limits<int32_t>::max(),
            "MPV seek position out of range");
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    const auto epoch = source->last_epoch.load();
    if (source->closing.load() || epoch == 0 || source->epoch_floor.load() > epoch)
      return JNI_FALSE;
    source->layer_ready.store(false);
    source->epoch_floor.store(epoch + 1);
    source->core_eof.store(false);
    source->pending_seek_ms = position;
    source->pending_seek_exact = exact == JNI_TRUE;
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}
extern "C" JNIEXPORT jstring JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_status(JNIEnv *env, jclass, jlong handle) {
  try {
    return env->NewStringUTF(find(handle)->status().c_str());
  } catch (const std::exception &failure) {
    error(env, failure);
    return nullptr;
  }
}
extern "C" JNIEXPORT void JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setFrameCap(
    JNIEnv *env, jclass, jlong handle, jint fps) {
  try {
    require(fps >= 0 && fps <= 240, "MPV frame cap out of range");
    auto source = find(handle);
    if (source->max_fps.exchange(fps) != fps) {
      source->cadence_reset.store(true);
      source->wake.notify_one();
    }
  } catch (const std::exception &failure) {
    error(env, failure);
  }
}
extern "C" JNIEXPORT void JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_requestFrame(
    JNIEnv *env, jclass, jlong handle) {
  try {
    auto source = find(handle);
    source->force_redraw.store(true);
    source->wake.notify_one();
  } catch (const std::exception &failure) {
    error(env, failure);
  }
}
extern "C" JNIEXPORT void JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_readFrameCode(
    JNIEnv *env, jclass, jlong handle, jlong token, jobject output) {
  try {
    require(token > 0 && output && env->GetDirectBufferCapacity(output) == 96,
            "Exact-size calibration output required");
    auto *data = static_cast<unsigned char *>(env->GetDirectBufferAddress(output));
    require(data, "Calibration direct buffer unavailable");
    auto type = env->GetObjectClass(output);
    auto readonly = env->GetMethodID(type, "isReadOnly", "()Z");
    require(readonly && !env->CallBooleanMethod(output, readonly) && !env->ExceptionCheck(),
            "Writable calibration buffer required");
    env->DeleteLocalRef(type);
    find(handle)->frame_code(token, data);
  } catch (const std::exception &failure) {
    error(env, failure);
  }
}
extern "C" JNIEXPORT jboolean JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_close(
    JNIEnv *env, jclass, jlong handle, jboolean abandon) {
  try {
    auto source = find(handle);
    source->closing.store(true);
    if (abandon == JNI_TRUE)
      source->abandoned.store(true);
    source->wake.notify_all();
    if (!source->done.load())
      return JNI_FALSE;
    std::lock_guard<std::mutex> lock(registry_mutex);
    registry.erase(handle);
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}

extern "C" JNIEXPORT void JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_requestClose(
    JNIEnv *env, jclass, jlong handle) {
  try {
    auto source = find(handle);
    source->closing.store(true);
    source->wake.notify_all();
  } catch (const std::exception &failure) {
    error(env, failure);
  }
}

extern "C" JNIEXPORT jboolean JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setVsync(
    JNIEnv *, jclass, jlong display_ns, jlong period_ns, jlong lead_ns) {
  using Version = uint32_t (*)();
  using Update = void (*)(int64_t, int64_t, int64_t);
  static void *library = dlopen("libmpv.so", RTLD_NOW | RTLD_LOCAL);
  static auto version =
      library ? reinterpret_cast<Version>(dlsym(library, "mpv_quest_vsync_api_version")) : nullptr;
  static auto update =
      library ? reinterpret_cast<Update>(dlsym(library, "mpv_quest_vsync_update")) : nullptr;
  if (!version || !update || version() != 1)
    return JNI_FALSE;
  update(display_ns, period_ns, lead_ns);
  return JNI_TRUE;
}

#ifndef NDEBUG
extern "C" JNIEXPORT void
    JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_debugRejectHints(JNIEnv *, jclass,
                                                                                 jboolean reject) {
  if (reject)
    setenv("IMMIVIO_MEDIACODEC_REJECT_HINTS", "1", 1);
  else
    unsetenv("IMMIVIO_MEDIACODEC_REJECT_HINTS");
}
#endif
