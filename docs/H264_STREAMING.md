# H.264 硬件投屏与 4G 低带宽优化设计文档（v1.6.0）

本文档记录 `macmini-remote` 从全屏逐帧 JPEG（MJPEG）升级为 **端到端 H.264 硬件编解码流** 的背景、协议设计、核心实现、功耗与流量分析及后续演进方向。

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
ScreenCaptureKit (NV12 420v, 跳过 .idle/.blank 帧)          WebSocket 接收 0x07 二进制帧
        │                                                           │
        ▼                                                           ▼
H264HardwareEncoder (VideoToolbox 硬编)                     libh264decoder.so (C++ NAPI 非阻塞队列)
  - 关 B 帧 / RealTime / 长 GOP (600帧)                             │
  - 每 IDR 内联 Annex-B SPS + PPS                                   ▼
        │                                                   OH_VideoDecoder (低延迟硬件解码)
        ▼                                                           │ (零拷贝 Surface)
RemoteServer (WebSocket 0x07 + 背压 IDR 恢复) ──── 4G/LAN ──► XComponent (OHNativeWindow)
                                                                    ▲
                                                            双指放大时叠加高清 ROI JPEG 覆盖层
```

---

## 3. 协议变更（v1.6.0，向后兼容 `protocolMajor = 1`）

### 3.1 新增二进制帧类型
- **`0x07`（`TAG_SCREEN_H264_FRAME`）**：Mac → Pad 实时 H.264 视频帧

| 字节偏移 | 长度 | 类型 | 说明 |
| :--- | :--- | :--- | :--- |
| `0` | 1B | `UInt8` | 包类型 Tag = `0x07` |
| `1` | 1B | `UInt8` | `flags`：bit 0 (`0x01`) = 是否为 IDR 关键帧（含内联 SPS/PPS） |
| `2..3` | 2B | `UInt16LE` | 编码画面宽度（像素） |
| `4..5` | 2B | `UInt16LE` | 编码画面高度（像素） |
| `6..` | N | `Bytes` | Annex-B 格式 H.264 NAL 单元流（`00 00 00 01` 起始码） |

### 3.2 新增/扩展 JSON 控制消息
- **`hello`（Server → Pad）**：新增 `"videoCodecs": ["h264", "jpeg"]`，供客户端探测服务端能力。
- **`stream_config`（Pad → Server）**：新增可选字段 `"codec": "h264" | "jpeg"`（默认 `"jpeg"`，保证与旧版客户端完全兼容）。
- **`request_keyframe`（Pad → Server）**：客户端在 `XComponent` Surface 就绪、切回投屏或解码器需恢复时，主动请求服务端立即输出一个 IDR 关键帧。

---

## 4. 核心代码实现

### 4.1 Mac 服务端（`mac-server`）
- **`mac-server/Sources/MacMiniRemote/H264HardwareEncoder.swift`**
  - 基于 `VTCompressionSession` 创建硬件 H.264 编码器（`kVTProfileLevel_H264_Main_AutoLevel`）。
  - 关键低延迟参数：`RealTime = true`、`AllowFrameReordering = false`（禁用 B 帧）、`MaxKeyFrameInterval = 600`、`MaxKeyFrameIntervalDuration = 60s`。
  - 根据 `width`、`fps`、`quality` 自动计算 4G 友好码率（180 Kbps – 4 Mbps），并通过 `DataRateLimits` 将 1 秒短时峰值限制在平均码率的约 1.6 倍，避免 4G 突发拥塞。
  - 在编码回调中自动将 AVCC 长度前缀转换为 **Annex-B 起始码**，并在每个 IDR 关键帧前内联写入 SPS/PPS。
- **`mac-server/Sources/MacMiniRemote/ScreenAudioStreamer.swift`**
  - 检查 `SCStreamFrameInfo.status`，跳过 `.idle` / `.blank` / `.suspended` 等非 `.complete` 帧，实现**屏幕静止时 0 帧输出、0 带宽占用**。
  - H.264 模式下使用 `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`（NV12）零拷贝送入硬编；双指局部放大触发 ROI 时自动切回高清局部 JPEG 覆盖层，退出 ROI 后切回 H.264 并强制发 IDR。
- **`mac-server/Sources/MacMiniRemote/RemoteServer.swift`**
  - 实现 H.264 专用背压策略：若上一帧 WebSocket 尚未发完（`videoInFlight == true`），丢弃当前帧并置 `waitingForH264KeyFrame = true`，同时调用 `streamer.requestKeyFrame()`，直到下一个干净的 IDR 到达才恢复发送，彻底避免弱网丢 P 帧导致的花屏/绿屏。

### 4.2 MatePad 客户端（`pad-app`）
- **`pad-app/entry/src/main/cpp/h264_decoder.cpp`** & **`CMakeLists.txt`**
  - 构建原生共享库 `libh264decoder.so`，暴露 `attachSurface(surfaceId)`、`detachSurface()`、`decodeFrame(data, isKeyFrame, width, height)`、`release()` 四个 NAPI 接口。
  - 使用 `OH_NativeWindow_CreateNativeWindowFromSurfaceId` 直接将 ArkUI `XComponent` 的 `surfaceId` 绑定到 `OH_VideoDecoder`。
  - 开启 `OH_MD_KEY_VIDEO_ENABLE_LOW_LATENCY = 1`；通过异步输入/待解码双队列实现非阻塞喂帧（不卡 ArkTS 主线程）；输出回调直接调用 `OH_VideoDecoder_RenderOutputBuffer` 零拷贝渲染到屏幕。
  - 分辨率变更或解码器异常时，自动在下一个 IDR 关键帧处平滑重建解码器。
- **`pad-app/entry/src/main/ets/pages/Index.ets`**
  - 投屏画布在 H.264 模式下渲染 `XComponent(SURFACE)`，其上叠放局部高清 ROI `Image` 层。
  - 在「设置」面板新增 **「视频编码: H.264 硬编 / JPEG 兼容」** 实时切换开关，支持随时与旧版 JPEG 对比或降级。
  - 禁用 H.264 模式下的基于 FPS 降档逻辑（避免因静止零帧导致误降画质）。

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

1. **操作驱动自适应帧率**：空闲/Agent 吐字时自动降到 3–5 fps，检测到触摸/滚轮/键鼠输入后 1 秒内瞬时拉高到 15–30 fps。
2. **HEVC (H.265) 硬件流**：同架构仅需将编解码 MIME/Codec 切换为 HEVC，可在同等清晰度下再省约 25%–35% 带宽。
3. **单帧快照模式**：在遥控器模式下增加“点一下刷新一帧”按钮，面向极省流 4G 场景。
