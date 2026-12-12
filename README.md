<p align="center"><img src="website/assets/icon.png" width="88" alt="Immivio icon"></p>

<h1 align="center">Immivio</h1>

<p align="center">
  <b>Free, open-source VR video player for PICO and Meta Quest</b><br>
  Flat · 3D stereo · VR180 · VR360
</p>

<p align="center">
  <a href="https://northboundwisdom.github.io/immivio/">Website</a> ·
  <a href="https://northboundwisdom.github.io/immivio/zh/">中文官网</a> ·
  <a href="https://github.com/NorthBoundWisdom/immivio/releases">APK downloads</a> ·
  <a href="https://northboundwisdom.github.io/immivio/guide/">User guide</a> ·
  <a href="https://northboundwisdom.github.io/immivio/zh/guide/">使用指南</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

Immivio is a free, open-source VR video player for PICO and Meta Quest. Play flat, 3D stereo, 180°, and 360° videos from local storage, USB drives, or home media servers—no account, ads, or subscription required.

## Screenshots

![Immersive VR180 side-by-side video with the compact control bar](website/assets/screenshots/playback.webp)

| Network media: add a source | Settings: display |
| --- | --- |
| ![Add source page listing SMB, DLNA, Emby, Jellyfin, Plex, Stash and XBVR](website/assets/screenshots/sources.webp) | ![Display settings for quality, sharpness, window height and reclining mode](website/assets/screenshots/display.webp) |

<details>
<summary>More: VR subtitle settings</summary>

![VR subtitle distance, direction, position, view-follow and transparency settings](website/assets/screenshots/subtitles.webp)

</details>

*Captured from Immivio 1.0.2 on an Android 16 ARM64 emulator ([capture.json](website/assets/screenshots/capture.json)).*

## Highlights

- **Formats & projections** — Flat, VR180, VR360, and fisheye with mono, SBS, and top-bottom stereo (full or half). Automatic stereo-packing detection and optional HDR-to-SDR. Plays existing stereo content only (no 2D-to-3D conversion).
- **Local & LAN library** — Local files, USB drives, STRM shortcuts, Android Open/Share, SMB, DLNA, Plex, Emby, Jellyfin, FN Media (fnOS), Stash, and XBVR.
- **Subtitles** — SRT, ASS, SSA, and VTT with automatic encoding detection and bilingual primary/secondary tracks; embedded PGS bitmap subtitles on flat screens; adjustable depth, transparency, and view-follow in immersive modes.
- **Viewing & controls** — Starry sky, panoramas, dark room, or passthrough; reclining mode, head-follow, curved screen presets, two-hand pinch resize, refresh-rate matching, color grading, stereo focus/alignment, in-app software volume (`0–130%` with mute and quick `100%` reset on the playback bar), and native compositor layers.
- **Privacy & languages** — No account needed; optional playback history and per-video memory; on-device crash logs; manual update checks only. Available in English, 简体中文, 繁體中文, and 日本語.

For detailed usage, controls, and troubleshooting, see the [User guide](https://northboundwisdom.github.io/immivio/guide/) ([使用指南](https://northboundwisdom.github.io/immivio/zh/guide/)).

## Download & install

Download APKs from [Releases](https://github.com/NorthBoundWisdom/immivio/releases) (or development builds from [Android workflow runs](https://github.com/NorthBoundWisdom/immivio/actions/workflows/android-release.yml) → **Artifacts**, requires GitHub sign-in):

| Headset | APK |
| --- | --- |
| Meta Quest | `Immivio-QUEST-<version>-web-<build>-<date>.apk` |
| PICO | `Immivio-PICO-<version>-web-<build>-<date>.apk` |
| Other Android OpenXR (experimental) | `Immivio-OpenXR-<version>-web-<build>-<date>.apk` |

1. Enable developer mode on your headset, connect via USB, and allow USB debugging.
2. Sideload the matching APK (source archives are not installable apps).
3. Launch **Immivio** directly from your headset's app library (on headsets that group sideloaded apps separately, check **Unknown sources**).

Supports Quest 2, PICO Neo3, and newer. Updating in place requires the same application ID (`com.northboundwisdom.immivio`) and signing key. Note that MV-HEVC and Dolby Vision have not been validated yet.

## Development & feedback

- **Docs**: [Build from source](docs/BUILD.md) · [Architecture](docs/ARCHITECTURE.md) · [Testing](docs/TESTING.md) · [Device acceptance](docs/ACCEPTANCE.md) · [Contributing](CONTRIBUTING.md)
- **Bug reports & feature requests**: Open an [Issue](https://github.com/NorthBoundWisdom/immivio/issues) with your headset, app version, media format, and repro steps (no credentials or private media).

## Origin & license

Immivio continues from [zerochocobo/Thru3D-Media-Player](https://github.com/zerochocobo/Thru3D-Media-Player) (shared history up to 0.6.0) and has been developed independently by NorthBoundWisdom since then.

Licensed under [GPL-3.0-only](LICENSE). Third-party notices and upstream attributions are listed in [docs/LICENSING.md](docs/LICENSING.md).

## More from NorthBoundWisdom

- [**SonaFolio**](https://northboundwisdom.github.io/sonafolio/) — Turns podcasts and media into transcripts and a local knowledge library.
