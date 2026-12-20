# obs-apple-pro-streamer

Two standalone OBS Studio plugins for Apple Silicon Macs:

- **`obs-coreaudio-tap`** — Per-app and system audio capture using CoreAudio Process Taps instead of ScreenCaptureKit, avoiding `WindowServer` / `replayd` frame drops while gaming.
- **`obs-vt-pro`** — Apple VideoToolbox H.264 and HEVC hardware encoders with capped VBR, optional lookahead, spatial AQ, and quantization scaling matrix presets for sharper low-bitrate streams.

Each builds as its own `.plugin` bundle so you can install one or both.

## Requirements

- Apple Silicon Mac (`arm64`)
- OBS Studio 33.x
- macOS 14.2+ for `obs-coreaudio-tap`
- macOS 15+ for `obs-vt-pro` (macOS 26+ for capped VBR; falls back to CBR on macOS 15)

## Installation

1. Download and unzip a release from [GitHub Releases](https://github.com/Ghostkwebb/obs-apple-pro-streamer/releases):
   - `obs-apple-pro-streamer-macos-arm64.zip` — both plugins
   - `obs-coreaudio-tap-macos-arm64.zip` — audio capture only
   - `obs-vt-pro-macos-arm64.zip` — VideoToolbox encoder only
2. Copy the `.plugin` bundle(s) into:
   ```zsh
   ~/Library/Application Support/obs-studio/plugins/
   ```
3. Clear macOS quarantine on the copied bundle(s):
   ```zsh
   xattr -dr com.apple.quarantine "$HOME/Library/Application Support/obs-studio/plugins/obs-coreaudio-tap.plugin"
   xattr -dr com.apple.quarantine "$HOME/Library/Application Support/obs-studio/plugins/obs-vt-pro.plugin"
   ```
4. Restart OBS.

## Usage

### Audio (`obs-coreaudio-tap`)

Add **macOS CoreAudio Tap (Zero-SCK)** to your scene and allow the one-time **System Audio Recording Only** permission prompt for **CoreAudio Tap Helper**.

Capture modes:
- **Application Audio** — Capture a single app and its helper processes.
- **System Audio (Exclude App)** — Capture all system audio except one app (useful with virtual audio routers to avoid double audio).
- **System Audio (All)** — Capture all system audio (OBS is excluded automatically).

### Video (`obs-vt-pro`)

Go to **Settings → Output → Streaming** (or **Recording**) and select:
- **Apple VT Pro H.264 (VBR+LookAhead+QSM)** for Twitch and standard RTMP streaming.
- **Apple VT Pro HEVC (VBR+LookAhead+QSM)** for local recording or HEVC-capable streaming destinations.

Recommended Twitch defaults:
- Bitrate `6000–7500 kbps` (uncheck **Enable Enhanced Broadcasting** and enable **Ignore streaming service setting recommendations** in **Settings → Stream** to go above `6000 kbps`)
- LookAhead: `0` (lowest overhead while gaming) or `20` (~+0.5 VMAF, +333 ms stream delay, higher memory usage)
- QSM Preset: `6` (sharpest detail) or `7` (cleanest flat textures)

## Benchmarks (Apple M1 Pro, 1080p60)

### Audio capture overhead (during GPU-bound game)

| Metric | OBS `sck_audio_capture` (2 streams) | `obs-coreaudio-tap` |
| --- | ---: | ---: |
| `WindowServer` CPU | 64.4% | 34.2% |
| `replayd` CPU | 6.3% | 0.0% |
| Rendering lag | 3.2% | 0.0% |

### Video quality (~6500 kbps, 1080p60 ProRes 422 source)

| Encoder | Bitrate | VMAF | SSIM |
| --- | ---: | ---: | ---: |
| Stock OBS Apple VT H.264 (CBR + Spatial AQ) | 6692 kbps | 83.61 | 0.9574 |
| `obs-vt-pro` H.264 (VBR + LA20, QSM 6) | 6449 kbps | 86.87 | 0.9576 |
| `obs-vt-pro` H.264 (VBR + LA20, QSM 7) | 6451 kbps | 86.49 | 0.9585 |
| `x264 fast` (CPU reference) | 6680 kbps | 87.12 | 0.9608 |
| `obs-vt-pro` HEVC (VBR + LA20) | 6524 kbps | 87.95 | 0.9640 |

## Building from source

Requires Xcode Command Line Tools, CMake 3.24+, and OBS Studio installed at `/Applications/OBS.app`:

```zsh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
cmake --install build
```

## License

GPL-2.0-or-later. See [LICENSE](LICENSE).
