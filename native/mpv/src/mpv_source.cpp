#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <algorithm>
#include <android/api-level.h>
#include <android/hardware_buffer.h>
#include <android/log.h>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <immivio/mpv/audio_layout_state.h>
#include <immivio/mpv/audio_output_policy.h>
#include <immivio/mpv/decoder_memory.h>
#include <immivio/mpv/frame_geometry.h>
#include <immivio/mpv/json_quote.h>
#include <immivio/mpv/late_frames.h>
#include <immivio/mpv/network_read_policy.h>
#include <immivio/mpv/pgs_bitmap.h>
#include <immivio/mpv/playback_failure.h>
#include <immivio/mpv/source_limits.h>
#include <immivio/mpv/subtitle_selection.h>
#include <immivio/mpv/subtitle_snapshot.h>
#include <immivio/mpv/video_output_policy.h>
#include <immivio/mpv/whisper_audio.h>
#include <jni.h>
#include <limits>
#include <media/NdkImage.h>
#include <memory>
#include <mpv/client.h>
#include <mpv/quest_frame.h>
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
immivio::AbandonedHardware abandoned_hardware;
struct MainVideoTrack {
  int64_t width = 0, height = 0;
  std::string codec;
};
MainVideoTrack set_decoder_rate(mpv_handle *core) {
  MainVideoTrack main;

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
      int64_t w = 0, h = 0;
      if (mpv_get_property(core, (prefix + "demux-w").c_str(), MPV_FORMAT_INT64, &w) >= 0 &&
          mpv_get_property(core, (prefix + "demux-h").c_str(), MPV_FORMAT_INT64, &h) >= 0 &&
          w > 0 && h > 0 && double(w) * h > double(main.width) * main.height)
        main = {w, h, property(core, (prefix + "codec").c_str())};
      double rate = 0;
      if (mpv_get_property(core, (prefix + "demux-fps").c_str(), MPV_FORMAT_DOUBLE, &rate) >= 0 &&
          std::isfinite(rate) && rate > fps)
        fps = rate;
    }
  }

  std::string options = "priority=0";
  if (fps >= 1 && fps <= 240)
    options += ",operating_rate=" + std::to_string(static_cast<int>(std::ceil(fps - 0.01))) +
               ",frame_rate=" + std::to_string(fps);

  checked(mpv_set_property_string(core, "file-local-options/vd-lavc-o", options.c_str()),
          "MediaCodec decoder hints");
  return main;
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
using RenderFrame = quest_mpv_source_frame;
using Phase = immivio::SourceSlotPhase;
using Companions = std::vector<std::pair<std::string, std::string>>;
struct Slot {
  GLuint color = 0, fbo = 0;
  GLsync fence = nullptr;
  Phase phase = Phase::free;
  uint64_t token = 0;
  bool allow_repeat = false;
  int out_width = 0,
      out_height = 0; // color size; smaller than the source when output is capped
  RenderFrame ticket{};
  AImage *image = nullptr;
  AHardwareBuffer *buffer = nullptr;
  int buffer_width = 0, buffer_height = 0;
  void drop_image() {
    if (image)
      AImage_delete(image);
    image = nullptr;
    buffer = nullptr;
  }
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
  // Set before start. Existing create() callers use the original cache and audible output.
  int network_cache_mib = 256;
  std::string tls_ca_file;
  bool silent = false;
  const bool network = path.rfind("http://", 0) == 0 || path.rfind("https://", 0) == 0;
  std::atomic<bool> software_fallback{false}, hardware_decoding{false}, color_conversion{true};
  std::atomic<bool> direct{false}, interleave_suspect{false}, server_busy{false};
  std::atomic<int64_t> reset_at_us{-1}, close_requested_us{-1};
  std::atomic<unsigned> reset_drops{0};
  std::atomic<const char *> close_stage{"open"};
  std::atomic<uint64_t> decoder_exports{0}, superseded_images{0}, frame_steps{0};
  immivio::audio::LayoutState audio_layouts;
  immivio::LateFrames late_frames;
  immivio::PlaybackFailure diagnosis;
  int failure_http_status = 0, failure_code = 0;
  // Control requests under commands_mutex.
  bool desired_read_hold = false, read_hold_dirty = false;
  bool companions_queued = false, pump_text = false, pending_forward = false;
  Companions pending_audio_files, pending_caption_files;
  int desired_secondary_ms = 0, desired_file_step = 0;
  int pending_steps = 0; // -1 for a single back step, positive for batched forward steps.
  bool desired_whisper = false, whisper_dirty = false;
  uint64_t whisper_request = 0;
  std::atomic<bool> stepping_active{false};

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
  // Layer playback uses the client epoch. Eye-buffer tickets carry the VO epoch.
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
  void request_close() {
    int64_t unset = -1;
    close_requested_us.compare_exchange_strong(unset, startup_us());
    closing.store(true);
    wake.notify_all();
  }
  std::string close_wait() const {
    const auto requested = close_requested_us.load();
    return "{\"stage\":" + quote(close_stage.load()) + ",\"closing_ms\":" +
           std::to_string(requested < 0 ? -1 : (startup_us() - requested) / 1000) +
           ",\"layer\":" + (layer_surface ? "true" : "false") +
           ",\"hardware\":" + (hardware ? "true" : "false") + "}";
  }
  void set_state(std::string value, std::string failure = "", immivio::PlaybackFailure cause = {},
                 int code = 0, int http = 0) {
    std::lock_guard<std::mutex> lock(status_mutex);
    state = std::move(value);
    if (!failure.empty()) {
      error = std::move(failure);
      diagnosis = std::move(cause);
      failure_code = code;
      failure_http_status = http;
    }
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

  static void add_tracks(mpv_handle *core, const char *command, const Companions &tracks) {
    for (const auto &[location, title] : tracks) {
      const char *add[] = {command, location.c_str(), "auto", title.c_str(), nullptr};
      const int result = mpv_command(core, add);
      if (result < 0)
        __android_log_print(ANDROID_LOG_WARN, "ImmivioMpvSource", "%s: %s", command,
                            mpv_error_string(result));
    }
  }
  void snapshot(mpv_handle *core, const immivio::WhisperAudio &file_audio,
                bool pump_requested = false) {

    // All property reads happen before taking the status lock.
    const auto codec = property(core, "video-codec"), hwdec = property(core, "hwdec-current");
    auto position = property(core, "time-pos");
    const auto duration = property(core, "duration");
    if (!position.empty()) {
      const auto seconds = std::strtod(position.c_str(), nullptr);
      if (immivio::shown_position(seconds) != seconds && std::isfinite(seconds))
        position = "0";
    }
    hardware_decoding.store(hwdec.rfind("mediacodec", 0) == 0);
    if (layer_surface && dimensions.load() && hwdec == "no" && !codec.empty() &&
        !software_fallback.exchange(true))
      mpv_set_property_string(core, "pause", "yes");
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
    if (!layer_surface && hardware) {
      double behind = 0;
      if (paused != "no" || cache_pause == "yes" || !hardware_decoding.load() ||
          mpv_get_property(core, "avsync", MPV_FORMAT_DOUBLE, &behind) < 0) {
        late_frames.interrupted();
      } else if (late_frames.observe(behind, startup_us())) {
        checked(mpv_set_property_string(core, "framedrop",
                                        late_frames.shown() ? "decoder" : "decoder+vo"),
                "Late frame policy");
      }
    }
    const int active = immivio::audio::Layout::number(aid);
    const auto actual_layout = property(core, "audio-params/channels");
    const auto *input = audio_layouts.track(active);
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
        std::string layout;
        if (type == "audio") {
          const auto *decoded = audio_layouts.track(static_cast<int>(id->u.int64));
          const auto order = node_text(track, "immivio-order");
          layout = ",\"layout\":" +
                   quote(immivio::audio::input_layout(decoded,
                                                      active == id->u.int64 ? actual_layout : "",
                                                      order, node_text(track, "demux-channels"))) +
                   ",\"layout_order\":" + quote(decoded ? decoded->order : order) +
                   ",\"layout_status\":" + quote(decoded ? decoded->status : "") +
                   ",\"input_roles\":" +
                   quote(decoded ? decoded->roles : node_text(track, "immivio-layout")) +
                   ",\"layout_error\":" + quote(decoded ? decoded->reason : "");
        }
        list +=
            "{\"id\":" + std::to_string(id->u.int64) +
            ",\"title\":" + quote(node_text(track, "title")) +
            ",\"language\":" + quote(node_text(track, "lang")) +
            ",\"codec\":" + quote(node_text(track, "codec")) + layout +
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
    if (subtitle_timeline_valid && (pump_requested || (paused == "yes" && !subtitle_id.empty())))
      checked(mpv_quest_pump_text_queue(core), "Paused text queue");
    const auto subtitle_text = subtitle_timeline_valid ? property(core, "sub-text") : "";
    const auto subtitle_start = seconds_property(core, "sub-start"),
               subtitle_end = seconds_property(core, "sub-end");
    const auto observed_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
                                 std::chrono::steady_clock::now().time_since_epoch())
                                 .count();
    const auto eof = property(core, "eof-reached");
    if (layer_surface && !software_fallback.load() && !layer_ready.load() &&
        last_epoch.load() == 0 && epoch_floor.load() == 0 && dimensions.load() > 0 &&
        !position.empty()) {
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
        ",\"audio_input_roles\":" + quote(input ? input->roles : "") +
        ",\"audio_layout_status\":" + quote(input ? input->status : "") +
        ",\"audio_failure\":" + audio_layouts.failure_json(active) +
        ",\"whisper_serial\":" + std::to_string(file_audio.serial) +
        ",\"whisper_level\":" + std::to_string(file_audio.enhanced ? 1 : 0) +
        ",\"file_volume_step\":" + std::to_string(file_audio.step) +
        ",\"whisper_error\":" + quote(file_audio.error) + ",\"subtitle_tracks\":" + subtitles_json +
        ",\"subtitle\":" + subtitle_json +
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
    const auto angle = property(core, "video-out-params/rotate");
    const int rotation = immivio::frame_rotation(
        std::atoi((angle.empty() ? property(core, "video-params/rotate") : angle).c_str()));
    const auto transfer = property(core, "video-params/gamma");
    color_conversion.store(transfer.empty() ||
                           immivio::needs_sdr_color_conversion(transfer, dolby_profile5.load()));
    hardware_decoding.store(property(core, "hwdec-current").rfind("mediacodec", 0) == 0);
    const auto previous = dimensions.load();
    require(layer_surface || !previous || previous == size, immivio::kSourceSizeChanged);
    require(layer_surface || !previous || rotation == layer_rotation.load(),
            immivio::kSourceRotationChanged);
    layer_rotation.store(rotation);
    {
      std::lock_guard<std::mutex> lock(status_mutex);
      pixel_aspect = layer_surface ? par : immivio::frame_pixel_aspect(par, rotation);
      stereo_mode = layer_surface ? stereo : immivio::frame_stereo_mode(stereo, rotation);
    }
    dimensions.store(size);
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
      const int ytdl = mpv_set_option_string(core, "ytdl", "no");
      if (ytdl != MPV_ERROR_OPTION_NOT_FOUND)
        checked(ytdl, "Disable URL helper");
      option("video-crop", "0x0+0+0");
      option("tls-verify", "yes");
      if (!tls_ca_file.empty())
        option("tls-ca-file", tls_ca_file.c_str());
      option("curl-max-request-size", "32MiB");
      option("terminal", "no");
      option("vo", layer_surface ? "mediacodec_embed" : "libmpv");
      const bool use_hardware = hardware && !abandoned_hardware.contains(path);
      if (layer_surface && !use_hardware)
        software_fallback.store(true);
      option("hwdec", use_hardware ? "mediacodec" : "no");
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
        immivio::audio::stereo_output(option);
        option("ao", silent ? "null" : "aaudio");
        option("aaudio-performance-mode", "low-latency");
      }
      // Network sources: a deep read-ahead absorbs Wi-Fi jitter for 8K
      // bitrates.
      option("cache", "auto");
      option("demuxer-max-bytes", (std::to_string(network_cache_mib) + "MiB").c_str());
      option("demuxer-readahead-secs", "20");
      option("network-timeout", "30");
      option("user-agent", "Immivio (Android; libmpv)");
      option("osd-level", "0");
      option("sub", "no");
      // External text sidecars are staged and decoded by the session owner.
      option("sub-auto", "no");
      option("sub-visibility", "no");
      option("secondary-sub-visibility", "no");
      option("secondary-sid", "no");
      option("framedrop", layer_surface ? "decoder" : "decoder+vo");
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
      // Decoder fallback and stream seek events are verbose. Consume them locally
      // without copying potentially signed media URLs to Android logs.
      const char *log_level = "v";
#ifndef NDEBUG
      char requested_log_level[PROP_VALUE_MAX] = {};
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
      immivio::WhisperAudio whisper([core](const std::vector<std::string> &args) {
        std::vector<const char *> command;
        for (const auto &arg : args)
          command.push_back(arg.c_str());
        command.push_back(nullptr);
        return mpv_command(core, command.data());
      });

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
      immivio::OpenRangeRetry range;
      immivio::BusyServerRetry busy;
      immivio::NetworkSeekPattern seek_pattern;
      immivio::LeadingAudioWait leading;
      immivio::OpeningSeekWait opening;
      immivio::FrameStepWatch step_watch;
      immivio::PlaybackFailure hint;
      bool hls_loopback = false, software_decoder = false, mov = false;
      MainVideoTrack video;
      auto load_source = [&] {
        hint = {};
        const std::string start = "start=" + std::to_string(start_ms / 1000.0) +
                                  (start_ms == 0 ? ",hr-seek=yes" : "") + range.option();
        const char *load[] = {"loadfile", path.c_str(), "replace", "-1", start.c_str(), nullptr};
        checked(mpv_command(core, load), "MPV source loadfile");
        load_submitted_us.store(startup_us());
      };
      double cache_seconds = 3600000, readahead_seconds = 20;
      mpv_get_property(core, "cache-secs", MPV_FORMAT_DOUBLE, &cache_seconds);
      mpv_get_property(core, "demuxer-readahead-secs", MPV_FORMAT_DOUBLE, &readahead_seconds);
      if (!closing.load())
        load_source();
      auto loaded_at = std::chrono::steady_clock::now();
      bool loaded = false;
      auto format_deadline = std::chrono::steady_clock::time_point::max();
      auto next_snapshot = std::chrono::steady_clock::now();
      immivio::SeekFrameRetry retry;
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

        if (loaded && (hdr_to_sdr.load() != applied_hdr_mapping ||
                       std::chrono::steady_clock::now() >= next_snapshot))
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
        bool forward = false, hold = false, set_hold = false, pump = false, set_whisper = false,
             boost = false;
        int file_step = 0, secondary_ms = 0, steps = 0;
        uint64_t file_serial = 0;
        Companions extra_audio, extra_subtitles;
        {
          std::lock_guard<std::mutex> lock(commands_mutex);
          if (loaded) {
            forward = pending_forward;
            pending_forward = false;
            steps = pending_steps;
            if (steps)
              stepping_active.store(true);
            pending_steps = 0;
            set_hold = read_hold_dirty;
            read_hold_dirty = false;
            hold = desired_read_hold;
            pump = pump_text;
            pump_text = false;
            secondary_ms = desired_secondary_ms;
            set_whisper = whisper_dirty;
            whisper_dirty = false;
            boost = desired_whisper;
            file_step = desired_file_step;
            file_serial = whisper_request;
            if (companions_queued) {
              extra_audio.swap(pending_audio_files);
              extra_subtitles.swap(pending_caption_files);
              companions_queued = false;
            }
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
        if (set_hold) {
          double seconds = hold ? 0 : cache_seconds, ahead = hold ? 0 : readahead_seconds;
          checked(mpv_set_property(core, "cache-secs", MPV_FORMAT_DOUBLE, &seconds), "Read hold");
          checked(mpv_set_property(core, "demuxer-readahead-secs", MPV_FORMAT_DOUBLE, &ahead),
                  "Read ahead");
        }
        if (audio)
          add_tracks(core, "audio-add", extra_audio);
        add_tracks(core, "sub-add", extra_subtitles);
        if (pump || !extra_audio.empty() || !extra_subtitles.empty())
          next_snapshot = std::chrono::steady_clock::now();
        const int64_t now_ms = startup_us() / 1000;
        if (set_whisper)
          whisper.request(file_step, boost, file_serial, now_ms);
        if (whisper.pending())
          whisper.tick(now_ms, property(core, "pause") == "no" &&
                                   property(core, "paused-for-cache") != "yes");
        if (set_play || seek >= 0) {
          if (step_watch.active() && seek >= 0 && !set_play && !play)
            checked(mpv_set_property_string(core, "pause", "yes"), "Cancel frame step before seek");
          step_watch.cancel();
          stepping_active.store(steps != 0);
        }
        if (set_play && !play) {
          checked(mpv_set_property_string(core, "pause", "yes"), "MPV source pause before audio");
          playback_paused.store(true);
        }
        if (set_speed)
          checked(mpv_set_property(core, "speed", MPV_FORMAT_DOUBLE, &speed), "MPV playback speed");
        if (set_audio_track) {
          audio_layouts.select(audio_id);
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
          double secondary_seconds = secondary_ms / 1000.0;
          checked(
              mpv_set_property(core, "secondary-sub-delay", MPV_FORMAT_DOUBLE, &secondary_seconds),
              "MPV secondary subtitle delay");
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
        const auto floor = epoch_floor.load();
        const auto now = startup_us();
        const auto restart = seek_restart_at_us.load();
        // Keep the existing two-second watchdog for a missing frame, and
        // give a failed map half a second after restart to recover on its own.
        const bool missing =
            seek_render_failed.load() || (restart >= 0 && now - restart >= 2000000);
        const bool retrying =
            missing && retry.may_issue(play, seek >= 0, floor, last_epoch.load(), floor, now) &&
            seek_retry_armed.exchange(false);
        if (retrying) {
          seek = retry.position_ms;
          seek_exact = retry.exact;
          seek_frame_retries.fetch_add(1);
        }
        if (seek >= 0) {
          ActiveFlag seeking(seek_in_progress);
          retried_active_seek = retrying;
          seek_render_failed.store(false);
          retry = retrying ? immivio::SeekFrameRetry{}
                           : immivio::SeekFrameRetry::arm(seek, seek_exact, floor,
                                                          layer_surface != nullptr,
                                                          hardware_decoding.load());
          seek_retry_armed.store(retry.floor != 0);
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
          late_frames.interrupted();
          seek_pattern = {};
          {
            std::lock_guard<std::mutex> lock(frames_mutex);
            superseded_images.fetch_add(
                immivio::retire_superseded_decoder_images(slots, token_sequence + 1));
          }

          __android_log_print(
              ANDROID_LOG_INFO, "ImmivioMpvSource",
              "Seek request %lld ms; epoch=%llu floor=%llu mode=%s", static_cast<long long>(seek),
              static_cast<unsigned long long>(last_epoch.load()),
              static_cast<unsigned long long>(epoch_floor.load()), seek_exact ? "exact" : "speed");
          seeks_started.fetch_add(1);
          last_seek_exact.store(seek_exact);
          immivio::KeyframeSeek target{false, seek / 1000.0};
          if (forward && !seek_exact) {
            double clock = 0, duration = 0;
            const bool has_clock =
                mpv_get_property(core, "time-pos", MPV_FORMAT_DOUBLE, &clock) >= 0;
            const bool has_duration =
                mpv_get_property(core, "duration", MPV_FORMAT_DOUBLE, &duration) >= 0;
            target = immivio::forward_keyframe_seek(seek, has_clock, clock, has_duration, duration);
          }
          const auto seconds = std::to_string(target.seconds);
          const char *command[] = {"seek", seconds.c_str(),
                                   seek_exact        ? "absolute+exact"
                                   : target.relative ? "relative+keyframes"
                                                     : "absolute+keyframes",
                                   nullptr};
          checked(mpv_command(core, command), "MPV source seek");
          seek_command_returned_at_us.store(startup_us());
          seeks_completed.fetch_add(1);
        }
        if (set_play && play && !software_fallback.load()) {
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

        if (steps && (!set_play || !play) && seek < 0 && property(core, "pause") == "yes") {
          const auto count = std::to_string(steps);
          const char *advance[] = {"frame-step", count.c_str(), "play", nullptr};
          const char *back[] = {"frame-back-step", nullptr};
          if (mpv_command(core, steps > 0 ? advance : back) >= 0) {
            step_watch.issue(startup_us());
            frame_steps.fetch_add(steps > 0 ? steps : 1);
          }
        } else if (step_watch.active() &&
                   step_watch.poll(property(core, "pause") == "yes",
                                   property(core, "paused-for-cache") == "yes", startup_us())) {
          checked(mpv_set_property_string(core, "pause", "yes"), "Frame step pause");
        }
        if (steps || stepping_active.load())
          stepping_active.store(step_watch.active());
        const auto *event = mpv_wait_event(core, 0.01);

        require(event != nullptr, "MPV source event unavailable");
        if (event->event_id == MPV_EVENT_HOOK && event->reply_userdata == 90) {
          const auto *hook = static_cast<mpv_event_hook *>(event->data);
          const auto format_name = property(core, "file-format");
          mov = format_name.rfind("mov", 0) == 0;
          if (immivio::reads_from_first_packet(format_name, start_ms))
            checked(mpv_set_property_string(core, "start", "none"), "Transport stream start");
          video = set_decoder_rate(core);
          if (use_hardware &&
              immivio::remote_untimed_in_software(path, android_get_device_api_level(), format_name,
                                                  video.codec, video.width, video.height)) {
            checked(mpv_set_property_string(core, "hwdec", "no"),
                    "Untimed stream software decoder");
            if (layer_surface)
              software_fallback.store(true);
          }

          checked(mpv_hook_continue(core, hook->id), "Continue decoder rate hook");
        } else if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
          const auto *log = static_cast<const mpv_event_log_message *>(event->data);
#ifndef NDEBUG
          if (debug_seek_trace) {
            std::lock_guard<std::mutex> lock(seek_trace_mutex);
            seek_trace.consume(log->prefix, log->text, startup_us());
          }
#endif
          if (audio_layouts.observe(log->prefix, log->text))
            next_snapshot = std::chrono::steady_clock::now();
          if (loaded && network && std::string_view(log->prefix) == "curl") {
            unsigned long long from = 0, to = 0;
            if (std::sscanf(log->text, "stream level seek from %llu to %llu", &from, &to) == 2) {
              if (!dimensions.load() && opening.searching())
                format_deadline = immivio::LeadingAudioWait::extended(
                    format_deadline, std::chrono::steady_clock::now(),
                    loaded_at + std::chrono::seconds(immivio::OpeningSeekWait::limit_seconds),
                    std::chrono::seconds(immivio::OpeningSeekWait::wait_seconds));
              if (mov && audio && seek_pattern.observe(from, to))
                interleave_suspect.store(true);
            }
          }
          if (immivio::layer_software_decoder(layer_surface != nullptr, false, log->prefix,
                                              log->text))
            software_decoder = true;
          if (immivio::layer_video_chain_failed(layer_surface != nullptr, false,
                                                log->log_level <= MPV_LOG_LEVEL_ERROR, log->prefix,
                                                log->text)) {
            software_fallback.store(true);
            mpv_set_property_string(core, "pause", "yes");
          }
          const bool lost_decoder = immivio::hardware_decoder_abandoned(log->prefix, log->text);
          if (lost_decoder || immivio::playback_reset(log->prefix, log->text)) {
            if (lost_decoder) {
              hardware_decoding.store(false);
              if (immivio::software_can_carry(video.width, video.height))
                abandoned_hardware.remember(path);
              if (layer_surface)
                software_fallback.store(true);
            }
            reset_drops.store(0);
            reset_at_us.store(startup_us());
            std::lock_guard<std::mutex> lock(frames_mutex);
            superseded_images.fetch_add(
                immivio::retire_superseded_decoder_images(slots, token_sequence + 1));
          }
          hls_loopback |= immivio::hls_loopback_log(log->text);
          if (log->log_level <= MPV_LOG_LEVEL_ERROR && hint.reason.empty())
            hint = immivio::playback_log_failure(log->prefix, log->text);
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
            snapshot(core, whisper);
            check_source_dimensions(coded_width, coded_height);
          }
          if (!loaded) {
            if (audio)
              add_tracks(core, "audio-add", audio_files);
            add_tracks(core, "sub-add", subtitle_files);
          }
          loaded_at = std::chrono::steady_clock::now();
          hint = {};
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
          retry.restarted(startup_us());
          playback_seeking.store(false);
          if (layer_surface && !software_fallback.load() && format(core)) {
            last_epoch.store(playback_epoch.load());
            layer_ready.store(true);
          }
          render_pending.store(true);
          wake.notify_all();
        } else if (event->event_id == MPV_EVENT_AUDIO_RECONFIG) {
          whisper.invalidate(now_ms);
        } else if (event->event_id == MPV_EVENT_SEEK) {
          whisper.invalidate(now_ms);
          late_frames.interrupted();
          int64_t unset = -1;
          if (seek_requested_at_us.load() >= 0)
            seek_event_at_us.compare_exchange_strong(unset, startup_us());
          awaiting_seek_event = false;
          core_eof.store(false);
        } else if (event->event_id == MPV_EVENT_END_FILE) {
          const auto *end = static_cast<const mpv_event_end_file *>(event->data);
          if (end->error < 0) {
            const int http = end->error == MPV_ERROR_LOADING_FAILED ? end->http_status : 0;
            if (!closing.load() && network && range.take(http, loaded)) {
              load_source();
              continue;
            }
            if (!closing.load() && busy.take(http, loaded, path)) {
              server_busy.store(true);
              const auto again = std::chrono::steady_clock::now() +
                                 std::chrono::milliseconds(immivio::BusyServerRetry::pause_ms);
              while (!closing.load() && std::chrono::steady_clock::now() < again)
                std::this_thread::sleep_for(std::chrono::milliseconds(20));
              server_busy.store(false);
              if (!closing.load())
                load_source();
              continue;
            }
            if (immivio::layer_end_is_software_fallback(layer_surface != nullptr, false,
                                                        software_decoder,
                                                        end->error == MPV_ERROR_NOTHING_TO_PLAY))
              software_fallback.store(true);
            auto failure = immivio::hls_loopback_failure(
                immivio::playback_end_failure(end->error, http ? immivio::PlaybackFailure{} : hint),
                hls_loopback && !http);
            if (http)
              failure = {"http_error", "opening", "HTTP " + std::to_string(http)};
            set_state("failed",
                      std::string("MPV playback: ") + mpv_error_string(end->error) +
                          (failure.detail.empty() ? "" : " - " + failure.detail),
                      failure, end->error, http);
            break;
          }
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
            snapshot(core, whisper, pump);
          if (loaded && network && audio && !dimensions.load()) {
            double cached = 0;
            if (mpv_get_property(core, "demuxer-cache-duration", MPV_FORMAT_DOUBLE, &cached) >= 0 &&
                leading.grew(cached))
              format_deadline = immivio::LeadingAudioWait::extended(
                  format_deadline, std::chrono::steady_clock::now(),
                  loaded_at + std::chrono::seconds(immivio::LeadingAudioWait::limit_seconds),
                  std::chrono::seconds(immivio::LeadingAudioWait::wait_seconds));
          }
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
      auto failure_info = immivio::playback_exception_failure(failure.what());
      if (std::string_view(failure.what()).rfind("Video resolution ", 0) == 0)
        failure_info = immivio::playback_exception_failure(immivio::kSourceDimensionsExceeded);
      set_state("failed", failure.what(), failure_info);
    }
    close_stage.store("renderer");
    request_close();
    // Rendering disposes its context before this ordinary API destroys the
    // core.
    if (render_thread.joinable())
      render_thread.join();
    close_stage.store("core");
    if (core)
      mpv_terminate_destroy(core);
    close_stage.store("done");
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
          slot.drop_image();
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
      require(mpv_quest_source_frame_api_version() == QUEST_MPV_SOURCE_FRAME_API_VERSION,
              "MPV source frame API mismatch");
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
        // Keep the resolved EOF identity while servicing advanced-control updates.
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
        bool stepping = stepping_active.load();
#ifndef NDEBUG
        stepping |= debug_step_active.load();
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
        const int rotation = layer_rotation.load();
        const int cap_width = max_output_width.load();
        const auto size = immivio::frame_color_size(width, height, rotation, cap_width);
        const bool export_image = immivio::can_export_decoder_image(
            direct.load() && !immivio::output_cap_shrinks(width, height, rotation, cap_width),
            forced, rotation, hardware_decoding.load(), color_conversion.load());
        // mpv still selects, maps and timestamps the frame. A tiny target avoids
        // writing the full RGBA image for the external-buffer path.
        const int out_width = export_image ? 16 : size.width,
                  out_height = export_image ? 8 : size.height;
        bool waiting_image = false;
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
                if (slot.phase == Phase::ready && !slot.image &&
                    (gpu_limit == 0 || gpu_ready[&slot - slots.data()])) {
                  ++ready_count;
                  if (!oldest_ready || slot.token < oldest_ready->token)
                    oldest_ready = &slot;
                }
              }
              if (!target && ready_count > 1)
                target = oldest_ready;
            }
            if (!target) {
              target = immivio::writable_source_slot(
                  slots,
                  [](const Slot &slot) {
                    const auto result = glClientWaitSync(slot.fence, 0, 0);
                    require(result != GL_WAIT_FAILED, "MPV decoder producer fence failed");
                    return result == GL_ALREADY_SIGNALED || result == GL_CONDITION_SATISFIED;
                  },
                  waiting_image);
            }
            if (target) {
              if (target->fence) {
                glDeleteSync(target->fence);
                target->fence = nullptr;
              }

              target->drop_image();
              target->phase = Phase::rendering;
            }
          }
        }
        needs_frame = false;
        if (!target) {
          if (waiting_image || final_render || waiting_seek_frame || playback_paused.load() ||
              forced) {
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
        ticket.struct_size = sizeof(ticket);
        ticket.api_version = QUEST_MPV_SOURCE_FRAME_API_VERSION;
        quest_mpv_export exported{};
        exported.struct_size = sizeof(exported);
        mpv_opengl_fbo fbo{static_cast<int>(target->fbo), out_width, out_height, GL_RGBA8};
        int flip = 0;
        mpv_render_param frame[] = {
            {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
            {MPV_RENDER_PARAM_FLIP_Y, &flip},
            {MPV_RENDER_PARAM_QUEST_SOURCE_FRAME, &ticket},
            {export_image ? MPV_RENDER_PARAM_QUEST_EXPORT : MPV_RENDER_PARAM_INVALID, &exported},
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
        if (exported.exported) {
          target->image = reinterpret_cast<AImage *>(static_cast<uintptr_t>(exported.image));
          target->buffer =
              reinterpret_cast<AHardwareBuffer *>(static_cast<uintptr_t>(exported.hardware_buffer));
          AHardwareBuffer_Desc desc{};
          AHardwareBuffer_describe(target->buffer, &desc);
          target->buffer_width = static_cast<int>(desc.width);
          target->buffer_height = static_cast<int>(desc.height);
          decoder_exports.fetch_add(1);
        }
        if (render_result == MPV_ERROR_GENERIC && (ticket.flags & QUEST_MPV_HAS_IMAGE)) {
          bool ignore = ticket.source_epoch < epoch_floor.load();
          if (!ignore && waiting_seek_frame && seek_retry_armed.load()) {
            seek_render_failed.store(true);
            ignore = true;
          }
          // The control thread can receive the reset log just after this failed map.
          for (int i = 0; !ignore && i <= 20 && !closing.load(); ++i) {
            const auto at = reset_at_us.load();
            if (at >= 0 && startup_us() - at < 3000000) {
              ignore = reset_drops.fetch_add(1) < 16;
              break;
            }
            if (i < 20)
              std::this_thread::sleep_for(std::chrono::milliseconds(5));
          }
          if (ignore) {
            std::lock_guard<std::mutex> lock(frames_mutex);
            target->phase = Phase::free;
            continue;
          }
        }
        checked(render_result, "MPV immutable color render");
        rendered.fetch_add(1);
        if (seek_requested_at_us.load() >= 0 && ticket.source_epoch >= epoch_floor.load()) {
          int64_t unset = -1;
          seek_render_at_us.compare_exchange_strong(unset, startup_us());
        }
        if (dolby_profile5.load())
          dolby_frames.fetch_add(1);
        if (ticket.flags & QUEST_MPV_PTS_VALID)
          ticket.media_pts_us = immivio::shown_pts_us(ticket.media_pts_us);
        const uint64_t required =
            QUEST_MPV_HAS_IMAGE | QUEST_MPV_PTS_VALID | QUEST_MPV_RENDER_VALID;
        const bool valid = (ticket.flags & required) == required && ticket.source_epoch > 0 &&
                           ticket.frame_id > 0 && ticket.media_pts_us >= 0 &&
                           ticket.media_pts_us <= std::numeric_limits<int64_t>::max() / 1000;
        std::lock_guard<std::mutex> lock(frames_mutex);
        if (!valid && !closing.load()) {
          invalid_flags.store(ticket.flags);
          invalid_frame_id.store(ticket.frame_id);
          invalid_pts_us.store(ticket.media_pts_us);
        }
        // Discarded exports still have a GPU read queued by the small mpv draw.
        auto discard = [&] {
          if (!target->image) {
            target->phase = Phase::free;
            return;
          }
          target->fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
          require(target->fence != nullptr, "MPV discarded image fence failed");
          glFlush();
          target->phase = Phase::retiring;
        };
        if (!valid || closing.load()) {
          invalid_frames.fetch_add(!valid);
          discard();
          continue;
        }
        const bool default_crop = ticket.crop_x0 == 0 && ticket.crop_y0 == 0 &&
                                  ticket.crop_x1 == 0 && ticket.crop_y1 == 0;
        const bool full_crop = ticket.crop_x0 == 0 && ticket.crop_y0 == 0 &&
                               ticket.crop_x1 == width && ticket.crop_y1 == height;
        require(ticket.width == width && ticket.height == height &&
                    immivio::frame_rotation(ticket.rotation_degrees) == rotation &&
                    (default_crop || full_crop),
                immivio::kSourceFrameFormatChanged);
        // Redrawing a previously exported image may identify EOF but cannot
        // transfer ownership twice. Never publish the small scratch texture.
        if (export_image && !target->image) {
          if (final_render && core_eof.load() && ticket.source_epoch >= epoch_floor.load())
            final_ticket = ticket;
          target->phase = Phase::free;
          if (!final_render && !(ticket.flags & (QUEST_MPV_REDRAW | QUEST_MPV_REPEAT))) {
            force_redraw.store(true);
            wake.notify_one();
          }
          continue;
        }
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
          discard();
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
    if (renderer)
      mpv_render_context_set_update_callback(renderer, nullptr, nullptr);
    // Free the reader only after the last exported image returns.
    // Closing after failure also waits for any previously issued consumer
    // leases.
    if (context != EGL_NO_CONTEXT && eglGetCurrentContext() == context) {
      {
        std::lock_guard<std::mutex> lock(frames_mutex);
        immivio::retire_superseded_decoder_images(slots, token_sequence + 1);
      }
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
        if (abandoned.load() || render_failed.load())
          glFinish();
        for (auto &slot : slots) {
          slot.drop_image();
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
      if (renderer)
        mpv_render_context_free(renderer);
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
    require(newest->image || glIsTexture(newest->color),
            "MPV shared texture is invisible in Godot context");
    newest->phase = Phase::acquired;
    last_acquired_token = newest->token;
    superseded_images.fetch_add(
        immivio::retire_superseded_decoder_images(slots, last_acquired_token));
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
           ",\"color_texture_id\":" + std::to_string(newest->image ? 0 : newest->color) +
           ",\"frame_id\":" + std::to_string(t.frame_id) +
           ",\"pts_us\":" + std::to_string(t.media_pts_us) +
           ",\"source_epoch\":" + std::to_string(t.source_epoch) +
           ",\"render_sequence\":" + std::to_string(t.render_sequence) +
           ",\"source_flags\":" + std::to_string(t.flags) +
           ",\"width\":" + std::to_string(newest->image ? t.width : newest->out_width) +
           ",\"height\":" + std::to_string(newest->image ? t.height : newest->out_height) +
           ",\"source_width\":" + std::to_string(t.width) +
           ",\"source_height\":" + std::to_string(t.height) +
           ",\"pixel_aspect\":" + std::to_string(par) + ",\"stereo_mode\":" + quote(stereo) +
           ",\"source_crop\":[" + std::to_string(t.crop_x0) + "," + std::to_string(t.crop_y0) +
           "," + std::to_string(t.crop_x1) + "," + std::to_string(t.crop_y1) +
           "],\"rotation_degrees\":0,\"source_rotation_degrees\":" +
           std::to_string(immivio::frame_rotation(t.rotation_degrees)) +
           (newest->image
                ? ",\"color_target\":\"AHardwareBuffer\",\"color_format\":\"decoder\",\"hardware_"
                  "buffer\":" +
                      std::to_string(
                          static_cast<int64_t>(reinterpret_cast<uintptr_t>(newest->buffer))) +
                      ",\"buffer_width\":" + std::to_string(newest->buffer_width) +
                      ",\"buffer_height\":" + std::to_string(newest->buffer_height)
                : std::string(
                      ",\"color_target\":\"GL_TEXTURE_2D\",\"color_format\":\"GL_RGBA8\"")) +
           ",\"owner_context_shared\":true,\"producer_fence_ready\":true," +
           // Keep the legacy Kotlin contract. pts_us comes from this render's image.
           "\"source_ticket_valid\":true,\"source_pts_verified\":false" +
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
    require(selected && !selected->image && selected->ticket.width == 1280 &&
                selected->ticket.height == 640,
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
    int held = 0, retiring = 0, code = 0, http = 0;
    immivio::PlaybackFailure cause;
    const bool failed = render_failed.load();
    double layer_aspect = 1.0;
    std::string layer_stereo;
    {
      std::lock_guard<std::mutex> lock(status_mutex);
      snapshot = details;
      state_copy = state;
      error_copy = error;
      cause = diagnosis;
      code = failure_code;
      http = failure_http_status;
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
    const auto issue =
        immivio::published_failure(cause.reason, cause.stage, failed, render_error_copy);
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

           ",\"failure_reason\":" + quote(issue.reason) +
           ",\"failure_stage\":" + quote(issue.stage) +
           ",\"failure_detail\":" + quote(cause.detail) + ",\"mpv_code\":" + std::to_string(code) +
           ",\"http_status\":" + std::to_string(http) +
           ",\"server_busy\":" + (server_busy.load() ? "true" : "false") +
           ",\"close_wait\":" + close_wait() +
           ",\"layer_software_fallback\":" + (software_fallback.load() ? "true" : "false") +
           ",\"network_interleave_suspect\":" + (interleave_suspect.load() ? "true" : "false") +
           ",\"network_cache_mib\":" + std::to_string(network_cache_mib) +
           ",\"frame_steps\":" + std::to_string(frame_steps.load()) +
           ",\"decoder_exports\":" + std::to_string(decoder_exports.load()) +
           ",\"superseded_decoder_images\":" + std::to_string(superseded_images.load()) +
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

// Alternating location/title; locations follow the same rules as the video
// itself.
static Companions read_extra_tracks(JNIEnv *env, jobjectArray files) {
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
}

extern "C" JNIEXPORT jlong JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_createWithOptions(
    JNIEnv *env, jclass, jobject context, jstring path, jint start, jboolean hardware,
    jboolean audio, jint max_width, jobjectArray audio_files, jobjectArray subtitle_files,
    jboolean exact_start, jobject output_surface, jstring tls_ca_file, jint network_cache_mib,
    jboolean silent) {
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
    require(immivio::valid_network_cache(network_cache_mib), "MPV network cache out of range");
    require(max_width >= 0 && max_width <= 8192, "MPV output width cap out of range");
    auto source = std::make_shared<Source>(
        file, hardware == JNI_TRUE, audio == JNI_TRUE, start, read_extra_tracks(env, audio_files),
        read_extra_tracks(env, subtitle_files), exact_start == JNI_TRUE);
    source->silent = silent == JNI_TRUE;
    source->network_cache_mib = network_cache_mib;
    if (tls_ca_file) {
      const char *ca = env->GetStringUTFChars(tls_ca_file, nullptr);
      require(ca != nullptr, "MPV CA file unavailable");
      source->tls_ca_file = ca;
      env->ReleaseStringUTFChars(tls_ca_file, ca);
    }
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
extern "C" JNIEXPORT jlong JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_create(
    JNIEnv *env, jclass type, jobject context, jstring path, jint start, jboolean hardware,
    jboolean audio, jint max_width, jobjectArray audio_files, jobjectArray subtitle_files,
    jboolean exact_start, jobject output_surface) {
  return Java_org_vrpassthroughplayer_plugin_MpvSourceNative_createWithOptions(
      env, type, context, path, start, hardware, audio, max_width, audio_files, subtitle_files,
      exact_start, output_surface, nullptr, 256, JNI_FALSE);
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
extern "C" JNIEXPORT jlong JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setSyncWithSecondary(
    JNIEnv *env, jclass, jlong handle, jint subtitle_ms, jint audio_ms, jint secondary_ms) {
  try {
    constexpr int subtitle_limit_ms = 60000;
    constexpr int audio_limit_ms = 10000;
    if (secondary_ms < -subtitle_limit_ms || secondary_ms > subtitle_limit_ms ||
        subtitle_ms < -subtitle_limit_ms || subtitle_ms > subtitle_limit_ms ||
        audio_ms < -audio_limit_ms || audio_ms > audio_limit_ms)
      return 0;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() ||
        source->subtitle_requests >= static_cast<uint64_t>(std::numeric_limits<jlong>::max()))
      return 0;
    source->desired_subtitle_ms = subtitle_ms;
    source->desired_secondary_ms = secondary_ms;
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
extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_seekWithOptions(JNIEnv *env, jclass,
                                                                    jlong handle, jlong position,
                                                                    jboolean exact,
                                                                    jboolean forward_keyframe) {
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
    source->pending_forward = forward_keyframe == JNI_TRUE;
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
    source->request_close();
    if (abandon == JNI_TRUE) {
      source->abandoned.store(true);
      source->wake.notify_all();
    }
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
    source->request_close();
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

extern "C" JNIEXPORT jlong JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setSync(
    JNIEnv *env, jclass type, jlong handle, jint subtitle_ms, jint audio_ms) {
  return Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setSyncWithSecondary(
      env, type, handle, subtitle_ms, audio_ms, subtitle_ms);
}
extern "C" JNIEXPORT jboolean JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_seek(
    JNIEnv *env, jclass type, jlong handle, jlong position, jboolean exact) {
  return Java_org_vrpassthroughplayer_plugin_MpvSourceNative_seekWithOptions(
      env, type, handle, position, exact, JNI_FALSE);
}
extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_pumpTextSubtitles(JNIEnv *env, jclass,
                                                                      jlong handle) {
  try {
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load())
      return JNI_FALSE;
    source->pump_text = true;
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}

extern "C" JNIEXPORT void JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setDirect(
    JNIEnv *env, jclass, jlong handle, jboolean enabled) {
  try {
    find(handle)->direct.store(enabled == JNI_TRUE);
  } catch (const std::exception &failure) {
    error(env, failure);
  }
}

extern "C" JNIEXPORT jstring JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_closeWait(JNIEnv *env, jclass, jlong handle) {
  try {
    return env->NewStringUTF(find(handle)->close_wait().c_str());
  } catch (const std::exception &failure) {
    error(env, failure);
    return nullptr;
  }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setReadHold(JNIEnv *env, jclass, jlong handle,
                                                                jboolean hold) {
  try {
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load())
      return JNI_FALSE;
    source->desired_read_hold = hold == JNI_TRUE;
    source->read_hold_dirty = true;
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_addCompanions(JNIEnv *env, jclass, jlong handle,
                                                                  jobjectArray audio,
                                                                  jobjectArray captions) {
  try {
    auto extra_audio = read_extra_tracks(env, audio);
    auto extra_captions = read_extra_tracks(env, captions);
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() || source->companions_queued ||
        (!source->audio && !extra_audio.empty()))
      return JNI_FALSE;
    source->companions_queued = true;
    source->pending_audio_files = std::move(extra_audio);
    source->pending_caption_files = std::move(extra_captions);
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}

extern "C" JNIEXPORT jlong JNICALL Java_org_vrpassthroughplayer_plugin_MpvSourceNative_setFileAudio(
    JNIEnv *env, jclass, jlong handle, jint step, jboolean enhanced) {
  try {
    if (!immivio::WhisperAudio::valid(step))
      return 0;
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    if (source->closing.load() || !source->audio)
      return 0;
    source->desired_file_step = step;
    source->desired_whisper = enhanced == JNI_TRUE;
    source->whisper_dirty = true;
    source->wake.notify_one();
    return static_cast<jlong>(++source->whisper_request);
  } catch (const std::exception &failure) {
    error(env, failure);
    return 0;
  }
}

static jboolean queue_frame_step(JNIEnv *env, jlong handle, bool forward) {
  try {
    auto source = find(handle);
    std::lock_guard<std::mutex> lock(source->commands_mutex);
    const auto epoch = source->last_epoch.load();
    if (source->closing.load() || source->render_failed.load() || source->core_eof.load() ||
        source->desired_play || source->stepping_active.load() || source->pending_seek_ms >= 0 ||
        epoch == 0 || source->epoch_floor.load() > epoch)
      return JNI_FALSE;
    // A back step seeks and cannot be batched with another command.
    if (source->pending_steps < 0 || (!forward && source->pending_steps != 0))
      return JNI_FALSE;
    source->pending_steps = forward ? std::min(source->pending_steps + 1, 8) : -1;
    source->wake.notify_one();
    return JNI_TRUE;
  } catch (const std::exception &failure) {
    error(env, failure);
    return JNI_FALSE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_frameStep(JNIEnv *env, jclass, jlong handle) {
  return queue_frame_step(env, handle, true);
}

extern "C" JNIEXPORT jboolean JNICALL
Java_org_vrpassthroughplayer_plugin_MpvSourceNative_frameStepDirection(JNIEnv *env, jclass,
                                                                       jlong handle,
                                                                       jboolean forward) {
  return queue_frame_step(env, handle, forward == JNI_TRUE);
}
