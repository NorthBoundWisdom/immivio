# Android playback runtime built from source

`manifest.json` records the original mpv-android release APK and its historical input hashes. **All eight packaged mpv/FFmpeg libraries now come from the locked source build**, not that APK. `source-build.json` records matching mpv/FFmpeg revisions, every source archive/hash, dependency/tool version and patch. Output hashes live in the build receipt because a different toolchain/build host can change binary bytes.

`tools/build_patched_mpv.py` builds ARM64 / Android API 29 with NDK 30.0.16248370. The playback changes adapt the non-Dolby, single-view paths from Thru3D-Media-Player v0.20.11 under GPL-3.0. The archive lock and patch sequence are specific to mpv `0b7ed67` and FFmpeg `094a2f8a2a`.

| Patch | Behavior |
| --- | --- |
| 0001 | Extrapolate AAudio timestamps with atomic resume state, bound resets, fence image returns and keep static C++ symbols private. |
| 0002 | Set MediaCodec real-time priority and operating rate. Retry once without optional hints on rejection. |
| 0003 | Align surface releases to compositor timing. Timestamp frame zero at 1 ns and count successful submissions. |
| 0004 | Preserve persistent PGS cue IDs. Pump up to 256 queued text packets while paused without demux I/O. |
| 0005 | Bound stalled decoder feeds and skip disposable H.264, HEVC and AV1 pictures under decoder pressure. |
| 0006 | Report image identity, PTS, geometry and reset epoch in the render transaction. Allow one transfer of the mapped AImage, reject empty maps, correct paused audio delay and avoid premature decoder flushes. |
| 0007 | Carry the failed primary HTTP open status through to the end-file event. |
| 0008 | Rebase loopback segment and key references to the remote playlist host. |
| 0009 | Reorder known custom channel layouts and report unsupported assignments or Ambisonic tracks. |
| 0010 | Apply a 6 ms lookahead true-peak limiter inside multichannel stereo downmixes. |
| 0011 | Pass the exact frame rate to MediaCodec and retain container PQ/HLG for VP9 when a decoder reports SDR. |
| 0012 | Drain MediaCodec after EOS with a deadline. Skip flushes before the first input. |
| 0013 | Recover presentation order for MP4 tracks missing composition offsets from H.264 or HEVC picture order counts. |

The build copies the tested display order, loopback and stereo limiter headers into the extracted source trees. It checks the patched client headers byte for byte. The original release hashes in `manifest.json` are historical. The build receipt covers the local API, policy headers, patches and all eight produced libraries.

The Android bridge keeps the original JNI methods. `createWithOptions` appends a CA file path, forward cache size in MiB (64–1024, default 256) and a silent-output flag to `create`. Supply a PEM trust bundle for HTTPS on Android. Verification is always enabled. `seekWithOptions` appends a forward-keyframe flag to `seek`. `setSyncWithSecondary` appends the secondary subtitle delay in milliseconds to `setSync`. The original sync method continues to set both subtitle delays together.

For optional direct rendering, call `setDirect(handle, true)` and inspect each acquired frame's `color_target`. For `AHardwareBuffer`, pass `hardware_buffer`, `buffer_width` and `buffer_height` to `captureOpaqueBuffer`. Keep the source token leased through bridge retirement. `colorImage` provides the EGL image and `texture` returns an external OES texture. Respect the visible width and height when the decoder pads the buffer. Rotated, scaled and color-converted frames use the regular RGBA path. The compositor surface retains a separate timeline. Godot owns subtitle composition and the OpenXR frame loop.

The runtime retains libass, libplacebo/OpenGL, Android MediaCodec, AAudio, dav1d, static libcurl with mbedTLS and libxml2. FFmpeg preserves the original codec/protocol configuration (GPL/version3, no Vulkan/devices/programs, only the original selected encoders/muxers). Unused CLI, scripting and desktop integrations are omitted. C++ standard-library code links statically with hidden archive symbols, avoiding a newer `libc++_shared.so` requirement than Godot provides.

Original GPL/LGPL texts reside here. Retained dependency notices under `source-licenses` cover FreeType (FTL), FriBidi (LGPL), HarfBuzz (MIT-style), libass (ISC), libplacebo (LGPL), glad (MIT/Apache), fast_float (MIT/Apache with LLVM exception), mbedTLS (Apache-2.0 OR GPL-2.0-or-later), dav1d (BSD-2-Clause), libxml2 (MIT), curl (curl license) and LLVM/libc++. Complete corresponding source consists of the checked archives, build script and patches. Keep these records with binary releases.

`mpv-build-receipt.json` beside the prepared binaries records recipe inputs, NDK/tools and sizes/SHA-256 for all eight outputs. Configure/build rejects stale recipes or altered libraries. Normal app builds never rebuild/download these dependencies. Hosted CI caches the eight outputs and this receipt by the exact recipe/toolchain/runner fingerprint, verifies every output after restoring, and rebuilds on a miss or failed verification. The cache is saved before app tests. A full-source cache miss compiles directly from the locked archives without first downloading the historical APK. This does not change local explicit source-build commands.

`tools/test_mpv_android_runtime.py --serial emulator-5554 --port 5037` checks public runtime loading, muted AAudio, seek/pause/speed and HDR options without installing an app. `tools/test_video_layers_android.py` builds an opt-in disposable app and native GLES probe on an explicitly selected emulator, then cleans up. Its synthetic H.264 zero-B-frame clip checks paused first-buffer delivery, seeks, speed, mute, decoder shutdown and injected hint rejection. The emulator's B-frame H.264 Surface startup stalled with both original and rebuilt FFmpeg; this remains a decoder/emulator compatibility boundary. None of these checks establishes headset compositor orientation, color accuracy, FPS, thermal or power gains. Use the device benchmark's `--layer-mode auto|picture|shader` for matched headset comparisons.
