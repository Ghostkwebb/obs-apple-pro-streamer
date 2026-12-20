# obs-apple-pro-streamer

Two standalone OBS Studio plugins for Apple Silicon Macs addressing two macOS-specific bottlenecks: ScreenCaptureKit audio overhead during GPU-bound games, and unexposed VideoToolbox hardware encoder quality controls.

Both plugins are built from a single CMake project as independent `.plugin` bundles so you can install one or both.

## 1. `obs-coreaudio-tap`

Native macOS per-application and system audio capture using Apple's CoreAudio Process Taps (`AudioHardwareCreateProcessTap`, macOS 14.2+) instead of `ScreenCaptureKit`.

### Why

OBS's built-in `macOS Audio Capture` (`sck_audio_capture`) routes through `ScreenCaptureKit` (`SCStream`), `replayd`, and `WindowServer`. Adding a second `SCStream` audio source alongside a GPU-bound fullscreen game significantly increases compositor overhead and stalls frame submission on 16 GB unified-memory Macs.

### Measured impact (M1 Pro 16 GB, Deadlock under D3DMetal + OBS 33.0.3)

| Metric | OBS `sck_audio_capture` (2 streams) | `obs-coreaudio-tap` |
| --- | ---: | ---: |
| `WindowServer` CPU | `64.4%` | `34.2%` (OBS closed baseline) |
| `replayd` CPU (audio capture) | `6.3%` | `0.0%` |
| Helper CPU / RAM | N/A | `1.8%` / `9.7 MB` |
| Local recording rendering lag | `3.2%` (948 frames, 15:05 stream) | `0.0%` (0 frames, 18:08 recording) |

### Design

OBS.app does not declare `NSAudioCaptureUsageDescription` in its `Info.plist`, and macOS returns digital silence from `AudioHardwareCreateProcessTap` when that key is missing. To avoid modifying or re-signing `OBS.app`, `obs-coreaudio-tap.plugin` embeds a lightweight headless helper bundle (`Contents/Helpers/CoreAudioTapHelper.app`) that declares `NSAudioCaptureUsageDescription` and `LSUIElement=true`. The plugin launches it via `NSWorkspace` so macOS TCC prompts once for **System Audio Recording Only**, and the helper streams interleaved float32 stereo PCM to OBS over a private `AF_UNIX` socket from a lock-free SPSC ring buffer.

### Modes

- **Application Audio**: captures a single app (and helper subprocesses matching its bundle ID prefix, e.g. `com.hnc.Discord` includes `com.hnc.Discord.helper.*`).
- **System Audio (Exclude App)**: captures all system audio except the selected app (useful for excluding virtual audio processors such as Boom 3D to avoid duplicate audio).
- **System Audio (All)**: captures all system audio, automatically excluding OBS and the helper.

The target dropdown defaults to regular GUI apps and non-Apple audio accessory apps; toggle **Show background & system processes** for the full CoreAudio process list.

## 2. `obs-vt-pro`

Hardware H.264 and HEVC VideoToolbox encoders exposing Apple Silicon rate-control and quality keys that OBS's stock `mac-videotoolbox` plugin does not set:

- `VariableBitRate` + `VBVMaxBitRate` + `VBVBufferDuration` + `VBVInitialDelayPercentage` (macOS 26+)
- `SuggestedLookAheadFrameCount` (macOS 15+, default `20` frames)
- `SpatialAdaptiveQPLevel` (macOS 15+, default enabled)
- `QuantizationScalingMatrixPreset` (H.264: `6`, `7`, `3`, `1`, `2`; default `6`)
- `PrioritizeEncodingSpeedOverQuality = false`, `H264EntropyMode = CABAC`, and B-frames

### Measured quality (M1 Pro, 288 Mbps ProRes 422 1080p60 master, Deadlock)

| Encoder / Preset | Actual kbps | Encode speed | VMAF | SSIM |
| --- | ---: | ---: | ---: | ---: |
| Stock OBS H.264 CBR + Spatial AQ ON | 6692 | 190 fps | 83.61 | 0.9574 |
| `obs-vt-pro` H.264 VBR+LA20, `QSM=2` (default) | 6473 | 130 fps | 84.70 | 0.9568 |
| `obs-vt-pro` H.264 VBR+LA20, `QSM=1` | 6468 | 134 fps | 85.45 | 0.9552 |
| `obs-vt-pro` H.264 VBR+LA20, `QSM=3` | 6465 | 134 fps | 86.20 | 0.9582 |
| `obs-vt-pro` H.264 VBR+LA20, `QSM=7` | 6451 | 134 fps | 86.49 | 0.9585 |
| `obs-vt-pro` H.264 VBR+LA20, `QSM=6` | 6449 | 134 fps | 86.87 | 0.9576 |
| `x264 fast` (CPU software reference) | 6680 | CPU-bound | 87.12 | 0.9608 |
| `obs-vt-pro` HEVC VBR+LA20 | 6524 | 118 fps | 87.95 | 0.9640 |
| `obs-vt-pro` H.264 VBR+LA20, `QSM=3` (Twitch ceiling) | 7654 | 134 fps | 88.92 | 0.9628 |

Notes from testing:
- `EnableMultiReferenceP`, `EnableWeightedPrediction`, `ForceRefUncompressed`, `ThroughputMode=1`, and `PerceptualQualityOptimization` produced bit-for-bit identical output under VBR + LookAhead on M1 Pro and are intentionally omitted.
- `LookAhead` adds ~333 ms (20 frames at 60 fps) of outbound stream latency only; it has no effect on local gameplay latency.
- `obs-vt-pro` H.264 uses standard Annex-B output with RTMP NAL priority fixup for drop recovery.

## Requirements

- Apple Silicon Mac (`arm64`)
- OBS Studio 33.x at `/Applications/OBS.app` (override with `-DOBS_APP_PATH=...`)
- macOS 14.2+ (`obs-coreaudio-tap`), macOS 15+ (`LookAhead` and `Spatial AQ`), macOS 26+ (`VBR` + `VBV` cap; falls back to `CBR` on older macOS)

## Installation

1. Copy `obs-coreaudio-tap.plugin` and/or `obs-vt-pro.plugin` to:
   ```zsh
   ~/Library/Application Support/obs-studio/plugins/
   ```
2. If downloaded from a GitHub Release without Apple notarization, clear the quarantine attribute before opening OBS:
   ```zsh
   xattr -dr com.apple.quarantine "$HOME/Library/Application Support/obs-studio/plugins/obs-coreaudio-tap.plugin"
   xattr -dr com.apple.quarantine "$HOME/Library/Application Support/obs-studio/plugins/obs-vt-pro.plugin"
   ```
3. Restart OBS.
   - Add **macOS CoreAudio Tap (Zero-SCK)** under Sources and approve the **System Audio Recording Only** prompt for **CoreAudio Tap Helper** once.
   - Under **Settings -> Output -> Streaming**, select **Apple VT Pro H.264 (VBR+LookAhead+QSM)** (or **Apple VT Pro HEVC** for local recording / Enhanced RTMP destinations). For Twitch, uncheck **Enable Enhanced Broadcasting** and enable **Ignore streaming service setting recommendations** to stream above 6000 kbps.

## Building from source

Requires Xcode Command Line Tools and CMake 3.24+. On first configure, CMake sparse-checkouts OBS `libobs` headers and shallow-clones SIMDe into `build/_deps/`.

```zsh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
cmake --install build
```

Optional flags:
- `-DOBS_APP_PATH=/path/to/OBS.app`
- `-DOBS_STUDIO_VERSION=33.0.3`
- `-DOBS_HEADERS_DIR=/path/to/obs-studio/libobs`
- `-DSIMDE_INCLUDE_DIR=/path/to/simde`
- `-DCODESIGN_IDENTITY="Developer ID Application: ..."`

## License

GNU General Public License v2.0 or later. See [LICENSE](LICENSE).
