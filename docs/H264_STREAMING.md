# H.264 硬件投屏、局部 ROI 与 4G 低带宽优化设计文档（v2.0.0）

本文档记录 `macmini-remote` 全面升级为 **端到端纯 H.264 硬件编解码流（全屏 + 局部 ROI）与纯 IMA-ADPCM 语音** 的背景、协议设计、核心实现、零闪屏双缓冲架构与流量分析。

---

## 1. 优化背景与方案选型

### 1.1 原方案（MJPEG）在 4G 下的瓶颈
旧版投屏采用 `ScreenCaptureKit` 采集后逐帧全屏压缩为 JPEG 发送。在使用 `agy` / AI Coding Agent 等远程办公场景下，95% 的屏幕面积处于静止状态，往往仅有光标移动或终端/对话框一小块区域在流式输出；但全屏 JPEG 无帧间压缩，任何微小变动都会触发整屏重传，4G 流量消耗高达 **1.0–3.0 GB/小时**。

### 1.2 为什么不采用“降低彩色种类”？
- JPEG / H.264 内部已转换为 `YCbCr` 并采用 `4:2:0` 色度子采样，码率大头在亮度通道（文字边缘、线条）而非色彩种类；即使彻底去色改为纯灰度，也仅节省约 **15%–25%** 流量。
- 对 JPEG 预先做色阶量化（减色）会引入硬色带边缘（高频信号），反而降低压缩效率。

### 1.3 为什么选择 H.264 硬件流（借鉴 UU 远程 / Parsec / ToDesk 核心机制）
- **高压缩比**：帧间预测（P 帧）在静止或局部吐字场景下仅需几百字节到几 KB，同等清晰度比 MJPEG 节省 **85%–95%** 带宽（约 **70–200 MB/小时**）。
- **低功耗与低发热**：Mac 端走 Apple `VideoToolbox` 硬编，MatePad 端走 HarmonyOS `OH_VideoDecoder` 专用硬件解码器并**零拷贝直出 `XComponent` Surface**，无 ArkTS 堆内存抖动与 GC 压力。
- **可控与可维护**：保留现有 WebSocket 通道（配合背压丢帧 + IDR 恢复），无需引入庞大的 UDP/FEC/P2P 基础设施，同时完整保留 Vibe Coding 遥控器、双向语音直通 `BlackHole 2ch` 与双指局部高清 ROI。

---

## 2. 端到端架构与数据流

```text
Mac mini (mac-server)                                       MatePad Mini (pad-app)
───────────────────────────────────────────────────         ───────────────────────────────────────────────
ScreenCaptureKit (NV12 420v, captureResolution=.best)       WebSocket 接收 0x07 (全屏) / 0x08 (局部 ROI)
  - 跳过 .idle/.blank 帧（静止 0 流量）                              │
  - 双指放大时仅采集 sourceRect，长边最高 2560px（横竖屏通用）        ▼
        │                                                   libh264decoder.so (C++ NAPI 三槽位非阻塞硬解)
        ▼                                                     - Slot 0: 全屏底图 (h264ScreenSurface)
H264HardwareEncoder (VideoToolbox High Profile 硬编)          - Slot 1/2: 乒乓双缓冲 ROI (Surface A/B)
  - 关 B 帧 / RealTime / 长 GOP (600帧)                             │
  - 每 IDR 内联 Annex-B SPS + PPS + 帧级 sourceFrameRefcon          ▼
  - 按像素总面积算码率，IDR 突发上限 ≥ 220 KB/s             OH_VideoDecoder (低延迟硬解直出 GPU 纹理)
        │                                                           │ (零拷贝 XComponentType.TEXTURE)
        ▼                                                           ▼
RemoteServer (WebSocket 0x07/0x08 + 背压 IDR 恢复) ────────► ArkUI 1:1 物理尺寸合成 + RenderOutputBuffer 回调原子切层
```

---

## 3. 协议设计（v2.0.0，`protocolMajor = 2`，已清理所有旧版 JPEG/PCM 兼容）

### 3.1 二进制帧类型（仅保留最优编码）
- **`0x05`（`TAG_UPLINK_AUDIO_ADPCM`）**：Pad 麦克风 → Mac `BlackHole 2ch`（16kHz 单声道 IMA-ADPCM + VAD 静音门控）
- **`0x06`（`TAG_DOWNLINK_AUDIO_ADPCM`）**：Mac 系统音频 → Pad 扬声器（16kHz 单声道 IMA-ADPCM + VAD 静音门控）
- **`0x07`（`TAG_SCREEN_H264_FRAME`）**：Mac → Pad 全屏 H.264 视频帧

| 字节偏移 | 长度 | 类型 | 说明 |
| :--- | :--- | :--- | :--- |
| `0` | 1B | `UInt8` | 包类型 Tag = `0x07` |
| `1` | 1B | `UInt8` | `flags`：bit 0 (`0x01`) = 是否为 IDR 关键帧（含内联 SPS/PPS） |
| `2..3` | 2B | `UInt16LE` | 编码画面宽度（像素） |
| `4..5` | 2B | `UInt16LE` | 编码画面高度（像素） |
| `6..` | N | `Bytes` | Annex-B 格式 H.264 NAL 单元流（`00 00 00 01` 起始码） |

- **`0x08`（`TAG_SCREEN_H264_ROI_FRAME`）**：Mac → Pad 局部放大高清 ROI H.264 视频帧

| 字节偏移 | 长度 | 类型 | 说明 |
| :--- | :--- | :--- | :--- |
| `0` | 1B | `UInt8` | 包类型 Tag = `0x08` |
| `1` | 1B | `UInt8` | `flags`：bit 0 (`0x01`) = 是否为 IDR 关键帧（含内联 SPS/PPS） |
| `2..3` | 2B | `UInt16LE` | 编码画面宽度（像素） |
| `4..5` | 2B | `UInt16LE` | 编码画面高度（像素） |
| `6..9` | 4B | `Float32LE` | 归一化 ROI 左上角 `x` (`0..1`) |
| `10..13` | 4B | `Float32LE` | 归一化 ROI 左上角 `y` (`0..1`) |
| `14..17` | 4B | `Float32LE` | 归一化 ROI 宽度 `w` (`0..1`) |
| `18..21` | 4B | `Float32LE` | 归一化 ROI 高度 `h` (`0..1`) |
| `22..` | N | `Bytes` | Annex-B 格式 H.264 NAL 单元流（`00 00 00 01` 起始码） |

### 3.2 核心 JSON 控制消息
- **`hello` / `client_hello`**：校验 `protocolMajor = 2`，下发显示器列表、当前活跃屏幕与权限状态。
- **`stream_config`**：控制 `screen`、`downlinkAudio`、`width`、`fps`、`quality`、`showsCursor`、`adaptiveFps`（有键鼠输入时临时升到 30fps，停手 1 秒后回落到 `fps`；不触发重配与 IDR）。
- **`set_roi`**：双指放大/拖动结束后下发可见区域 `(active, x, y, w, h)`，服务端切换 `sourceRect` 并维持 H.264 编码。
- **`select_display`**：切换多显示器（服务端持久化追踪 `appliedDisplayID`，避免重配任务取消导致漏切）。
- **`request_keyframe`**：客户端在 `XComponent` 就绪或解码器恢复时主动请求 IDR 关键帧。屏幕静止时服务端用保留的最后一帧重新编码 IDR。
- **`ping` / `pong`**：客户端应用层心跳，用于发现假死链路。
- **`session_replaced`**：新客户端接管时通知旧客户端，旧客户端不应自动重连。

---

## 4. 核心代码实现

### 4.1 Mac 服务端（`mac-server`）
- **`mac-server/Sources/MacMiniRemote/H264HardwareEncoder.swift`**
  - 基于 `VTCompressionSession` 创建硬件 H.264 High Profile 编码器（`kVTProfileLevel_H264_High_AutoLevel`），支持 8×8 变换与 CABAC，文字边缘更锐利。
  - 关键低延迟参数：`RealTime = true`、`AllowFrameReordering = false`（禁用 B 帧）、`MaxKeyFrameInterval = 600`、`MaxKeyFrameIntervalDuration = 60s`。
  - 通过 `VTCompressionSessionEncodeFrame` 的 `sourceFrameRefcon` 为每一帧精确绑定 `isRoi` 与 `roiRect` 元数据，确保切区域/平移时画面与坐标严格 1:1 对齐。
  - 按总像素面积（`width × height` 相对 `1280×720`）计算目标码率（横竖屏一致），并为 ROI 提高清晰度预算（下限 `1.4 Mbps`）及放宽 1 秒 `DataRateLimits` 突发上限（`≥ 220 KB/s`），保证放大后的第一帧 IDR 关键帧即刻锐利清晰，同时静止仍保持 0 流量。
  - 在编码回调中将 AVCC 长度前缀转换为 **Annex-B 起始码**，并在每个 IDR 关键帧前内联写入 SPS/PPS。
- **`mac-server/Sources/MacMiniRemote/ScreenAudioStreamer.swift`**
  - 全程固定 `NV12`（`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`）零拷贝送入硬编；显式设置 `captureResolution = .best` 与 `scalesToFit = true`，确保 Retina / 4K HiDPI 屏幕按物理原生像素采集。
  - ROI 模式不区分横竖屏，按长边上限 `min(2560, max(targetWidth, 1920))` 保留 1:1 原生 Retina 像素（避免竖屏 4K 显示器被横屏高度上限压糊）。
  - 持久化追踪 `appliedDisplayID`，确保多屏切换（`updateContentFilter`）在连续 `stream_config` 重配时永不丢失。
  - 检查 `SCStreamFrameInfo.status`，跳过 `.idle` / `.blank` / `.suspended` 帧，实现屏幕静止 0 带宽占用。
- **`mac-server/Sources/MacMiniRemote/RemoteServer.swift`**
  - 统一通过 `0x07`（全屏）与 `0x08`（局部 ROI）发送 H.264 帧，并共用背压丢帧 + IDR 恢复策略（发送队列排空后才请求一次 IDR），彻底避免弱网丢 P 帧导致的花屏/绿屏。

### 4.2 MatePad 客户端（`pad-app`）
- **`pad-app/entry/src/main/cpp/h264_decoder.cpp`** & **`CMakeLists.txt`**
  - 构建原生共享库 `libh264decoder.so`，支持 **3 槽位独立硬件解码器**（Slot 0 全屏底图、Slot 1 ROI 缓冲 A、Slot 2 ROI 缓冲 B），暴露 `attachSurface(slot, surfaceId)`、`detachSurface(slot)`、`decodeFrame(slot, data, isKeyFrame, width, height, generation)`、`setFrameRenderedCallback(cb)`、`setKeyFrameNeededCallback(cb)`、`release()`。
  - 开启 `OH_MD_KEY_VIDEO_ENABLE_LOW_LATENCY = 1`；输出回调执行 `OH_VideoDecoder_RenderOutputBuffer` 真正上屏后，通过 `napi_threadsafe_function` 回传 `(slot, generation)` 通知 ArkTS。
- **`pad-app/entry/src/main/ets/pages/Index.ets`**
  - 所有视频层使用 **`XComponentType.TEXTURE`**（零拷贝 GPU 纹理并由 ArkUI 同帧合成，彻底消除独立 `SURFACE` 图层在缩放/拖动时的抖动与打架）。
  - **乒乓双缓冲 ROI + 1:1 实际尺寸渲染**：将 ROI `XComponent` A/B 置于 `.scale()` 容器之外并按真实屏幕尺寸布局（避免先按极小布局尺寸降采样再被 `.scale()` 拉糊）；拖动或缩放松手收到新 ROI 时，保持当前前缓冲可见、新帧在隐藏后缓冲解码，待 `RenderOutputBuffer` 回调确认上屏后再单帧原子切换，彻底消除闪屏。
  - 底部 `ROI H.264 ●` 徽章绑定稳定的 `roiActive` 状态，拖动与缩放过程中不闪烁、不导致工具栏位移。

---

## 5. 4G 流量与平板功耗预期对比

| 方案 | 活跃时平均码率 | 1 小时 4G 估算流量 | MatePad 功耗与体验 |
| :--- | :--- | :--- | :--- |
| 旧版全屏 JPEG（1280px, 15fps） | 300 KB/s – 1 MB/s | 1.0 – 3.0 GB | 流量大；高频滚动时 CPU 解码与 GC 压力较高 |
| **新版 H.264 硬编 + 静止跳过** | **20 – 80 KB/s** | **70 – 250 MB** | **硬解零拷贝直出，静止 0 流量，滚动流畅且更省电** |

**进一步省流/省电使用建议**：
1. 外接鼠标使用时，在设置中开启 **「远程光标: 隐藏」**，避免晃动鼠标触发画面重编码。
2. 等待 AI Agent 长时间执行时，可切回「遥控器模式」彻底关闭视频流，仅靠语音/文字交互。

---

## 6. 编译与部署

```bash
# 1. 编译并启动新版 Mac mini 服务端
make run-server

# 2. 编译、安装并启动 MatePad 客户端（含 libh264decoder.so 原生库）
make ai
```

---

## 7. 后续可继续演进的方向

1. **HEVC (H.265) 硬件流**：同架构仅需将编解码 MIME/Codec 切换为 HEVC，可在同等清晰度下再省约 25%–35% 带宽。
2. **单帧快照模式**：在遥控器模式下增加“点一下刷新一帧”按钮，面向极省流 4G 场景。
