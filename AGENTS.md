---
description: Architecture invariants and anti-regression rules for macmini-remote (mac-server + pad-app v2.0.0)
---

# macmini-remote Engineering Rules

## 1. Protocol & Scope (v2.0.0, `protocolMajor = 2`)
- Both `mac-server` and `pad-app` are deployed together. Do **not** add backward-compatibility fallbacks for v1.x (no JPEG video `0x03`/`0x04`, no raw PCM16LE audio `0x01`/`0x02`, no version-gating flags like `isVersionAtLeast`).
- Keep only the optimal pipeline:
  - Video: pure hardware H.264 full-screen (`0x07`) + local ROI (`0x08`).
  - Audio: pure 16kHz mono IMA-ADPCM with VAD silence gating (`0x05`/`0x06`).
  - Input: direct `key_event` passthrough for hardware keyboards.

## 2. Mac Server (`mac-server`) Video Capture & Encoding
- **Orientation-agnostic 4K HiDPI support**: Target displays include **portrait 4K Retina** monitors (`2160×3840` physical / `1080×1920` logical).
  - Never hardcode landscape-assuming height caps (e.g. `roiMaxH = 1200`) for ROI capture; cap by orientation-agnostic long edge (`min(2560, max(targetWidth, 1920))`) to preserve 1:1 Retina pixels.
  - Compute H.264 target bitrate from **pixel area** (`width * height` relative to `1280×720`), never from `width` alone.
  - Always set `config.captureResolution = .best` and `config.scalesToFit = true` on `SCStreamConfiguration` (macOS 14+).
- **Crisp initial IDR frames under VFR**: Because `ScreenCaptureKit` skips static `.idle` frames, the first IDR keyframe after zoom or reconfiguration stays on screen when idle. Keep `kVTProfileLevel_H264_High_AutoLevel` and allow ≥ 220 KB/s 1-second burst headroom in `DataRateLimits` (with higher bitrate floor for ROI) so text is sharp on Frame #1.
- **No lost display switches on async cancellation**: Never pass one-shot flags like `forceFilterUpdate: Bool` into cancellable `reconfigureTask` calls. Track persistent `appliedDisplayID` and call `updateContentFilter` whenever `display.displayID != appliedDisplayID`.
- **Per-frame ROI metadata**: Pass `isRoi` and `roiRect` through `VTCompressionSessionEncodeFrame`'s `sourceFrameRefcon` (and always `takeRetainedValue()` before early returns in the callback) so async encoder callbacks never mismatch frame geometry.

## 3. MatePad Client (`pad-app`) Rendering & Gestures
- **`XComponentType.TEXTURE` over `SURFACE`**: Always use `XComponentType.TEXTURE` for scaled, translated, or layered video surfaces so ArkUI composites them synchronously with transforms (no hardware overlay jitter or punch-hole fighting).
- **1:1 on-screen ROI layout**: Keep ROI `XComponent`s **outside** `.scale()` containers and size/position them directly at on-screen `vp` dimensions (`drawW * roiW * screenScale`). Placing an ROI `XComponent(TEXTURE)` inside a `.scale()` container shrinks its layout box and causes blurry upscaling.
- **Ping-pong double-buffered ROI**: Decode new ROI rects into the hidden back-buffer slot (Slot 1 ↔ Slot 2) while keeping the front-buffer visible; atomically swap `activeRoiSlot` only after `OH_VideoDecoder_RenderOutputBuffer` fires the NAPI threadsafe callback for the matching `(slot, generation)`. Never hide the active ROI layer before the new frame renders.
- **Stable toolbar & pinch-to-pan handoff**:
  - Gate toolbar ROI badges on persistent `@State roiActive` (never transient render visibility) so centered toolbar controls do not flicker or shift.
  - Only exit `isTwoFinger` when `TouchType.Up` has `event.touches.length <= 1` (or `Cancel`), and invalidate `lastTouchX/Y = -1` during pinch so lifting one finger never causes a pan jump.

## 4. Build, Deploy & Diagnostics
- **Use `Makefile` targets** instead of manually invoking `hvigorw` / `hdc` / `run.sh`:
  - `make a` (`make app`): build MatePad HAP (`pad-app`).
  - `make i` (`make install`): auto-detect/reconnect target and install + launch MatePad HAP (supports `P=<port>` for SSH tunnel or `T=<ip:port>`).
  - `make ai`: build + install + launch MatePad HAP in one command.
  - `make d` (`make devices`): list `hdc` targets and connection states.
  - `make server` / `make run-server`: build / launch `mac-server`.
- When debugging resolution, sharpness, or decoder issues, check live logs and display modes first instead of guessing:
  - Pad decoder logs: `hdc -t <target> shell "hilog -x -T H264Decoder | tail -n 60"`
  - Mac displays: `system_profiler SPDisplaysDataType`
  - `make ios` / `make ios-sim` / `make ios-device TEAM=<id> DEVICE=<udid>`: build / run the iOS client (`ios-app`).
- `ios-app` shares `Protocol.swift`, `RemoteClient.swift`, `ImaAdpcmCodec.swift`, `H264StreamRenderer.swift` with `mac-client` by copy; update both when changing the wire format.
- `ios-app/SSHTunnelKit` compiles `pad-app`'s `ssh_tunnel.cpp/.h`, `ssh_identity.c/.h`, libssh2 and mbedTLS through symlinks. After changing them, run both `make ios-test` and `make a`.
- Never stage or commit local signing/IDE files: `pad-app/build-profile.json5`, `pad-app/.clangd`, `pad-app/.clang-tidy`.
