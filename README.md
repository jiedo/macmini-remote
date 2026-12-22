# Mac mini Remote（MatePad Mini ↔ Mac mini 远程控制与双向语音）

一套专为 **HUAWEI MatePad Mini (HarmonyOS 6.1.1 / API 24)** 与 **Mac mini (macOS 14/15)** 设计的局域网远程控制与双向语音转发方案。

## 目录结构

```
macmini-remote/
├── mac-server/    # Mac mini 原生 Swift 菜单栏常驻 App（WebSocket + CoreAudio + ScreenCaptureKit + VideoToolbox H.264 + CGEvent）
├── pad-app/       # HarmonyOS MatePad Mini 客户端（ArkTS + C++ NAPI OH_VideoDecoder + AudioKit + NetworkKit）
├── mac-client/    # macOS 客户端（SwiftUI + VideoToolbox + Metal）
└── ios-app/       # iPhone / iPad 客户端（SwiftUI + UIKit + VideoToolbox + Metal），详见 ios-app/README.md
```

## 核心功能

1. **遥控器模式（Vibe Coding 遥控器）**
   - 触控手势：轻点左键、双击、长按后松开右键、**长按后拖动为左键拖拽**（选文字 / 拖窗口）、双指轻点右键、双指滚动、双指捏合缩放、三指左右滑切换桌面、三指上滑打开调度中心。
   - 浮窗操作条：语音键（按住说话，或轻点锁定、再点结束，自动按住 Mac `Fn`）、长按连删的退格、回车、3 个自定义键（长按可修改），低频功能收进「更多」。
2. **实时投屏模式（端到端 H.264 硬编硬解 + 局部高清 ROI）**
   - Mac 端使用 `ScreenCaptureKit`（NV12 + Retina 原生分辨率采集，静止帧自动跳过实现 0 流量）与 `VideoToolbox` H.264 High Profile 硬件编码实时推送至 MatePad。
   - MatePad 端通过原生 C++ `OH_VideoDecoder` 三槽位硬件解码直出 `XComponentType.TEXTURE` GPU 纹理；双指局部放大仅采集并传输放大区域的 H.264 流，并通过乒乓双缓冲实现零闪屏 1:1 Retina 清晰度。
   - 支持多显示器切换、沉浸式全屏 KVM、蓝牙外接键盘直通与外接鼠标绝对定位。
3. **双向语音转发（配合 BlackHole 2ch，IMA-ADPCM + VAD 静音门控）**
   - **上行（Pad 麦克风 → Mac `BlackHole 2ch`）**：支持「按住说话 (PTT)」与「麦克风常开」两种模式；平板采集 16kHz 音频经 VAD 静音门控与 IMA-ADPCM 压缩后实时发往 Mac，由 `CoreAudio` + `AVAudioEngine` 解码播放到 `BlackHole 2ch`，在 macOS 语音输入/听写/AI 语音工具（如 Typeless、Wispr Flow、Superwhisper、macOS 听写等）中将麦克风设为 **`BlackHole 2ch`** 即可使用。
   - **下行（Mac 系统声音 → Pad 扬声器）**：点击平板「Mac 声音: 开」，Mac 端通过 `ScreenCaptureKit` 采集系统音频（自动设置 `excludesCurrentProcessAudio = true` 排除自身写入 BlackHole 的声音，避免啸叫与回声）并经 IMA-ADPCM 压缩推送到平板播放。

---

## 一、启动 Mac mini 端（原生菜单栏 App）

```bash
cd macmini-remote/mac-server
./run.sh
```

`run.sh` 会以 Release 模式编译并打包成 `build/MacMiniRemote.app`，执行 ad-hoc 签名并自动启动到 macOS 顶部菜单栏。

### 首次运行所需权限

点击菜单栏中的电脑图标，在弹出面板中检查：
1. **辅助功能（Accessibility）**：用于鼠标移动、点击、滚轮与键盘输入。点击面板中的「授权」并在系统设置中勾选 `MacMiniRemote`。
2. **屏幕录制（Screen Recording）**：用于实时投屏与 Mac 系统音频下行。点击「授权」勾选后重启 App 生效。
3. **音频输出目标设备**：默认自动选中 **`BlackHole 2ch`**，也可在下拉菜单中切换。
4. 复制面板显示的 **`<Mac局域网IP>:8765`**（例如 `192.168.1.100:8765`），供平板端连接。

---

## 二、真机签名与部署 MatePad 端

遵循 `testapp/NOTES.md` 中的踩坑总结：

1. 本工程使用独立包名 **`com.example.macminiremote`**，不会覆盖平板上已安装的 `testapp`。
2. 用 **DevEco Studio** 打开 `macmini-remote/pad-app`：
   - 进入 **File → Project Structure → Signing Configs**，勾选 **Automatically generate signature** 为 `com.example.macminiremote` 生成真机调试签名。
   - **注意踩坑点**：生成签名后，检查 `pad-app/build-profile.json5` 中的 `app.products[0]`，确保包含 `"signingConfig": "default"`：
     ```json5
     "products": [
       {
         "name": "default",
         "signingConfig": "default",
         "compatibleSdkVersion": "6.1.1(24)",
         "targetSdkVersion": "6.1.1(24)",
         "runtimeOS": "HarmonyOS"
       }
     ]
     ```
3. 编译并安装到 MatePad Mini：
   ```bash
   cd macmini-remote/pad-app
   hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon
   hdc install entry/build/default/outputs/default/entry-default-signed.hap
   hdc shell aa start -a EntryAbility -b com.example.macminiremote
   ```

---

## 三、iPhone / iPad 客户端

```bash
make ios-sim                                        # 模拟器运行
make ios-device TEAM=<团队ID> DEVICE=<UDID或名称>    # 安装到真机
```

手势、键盘、语音与工程结构说明见 [ios-app/README.md](ios-app/README.md)。

---

## 四、通信协议简述（WebSocket `ws://<IP>:8765`，v2.0.0）

- **Text 帧（JSON 控制指令）**：`mouse_move`、`mouse_abs`、`mouse_click`、`mouse_down`、`mouse_up`、`scroll`、`text`、`key`、`key_event`、`release_all`、`stream_config`、`set_roi`、`select_display`、`request_keyframe`、`hello`/`client_hello`、`ping`/`pong`、`session_replaced`、`authorize_key`/`authorize_key_state`（客户端提交 SSH 公钥，在 Mac 菜单栏批准后写入 `~/.ssh/authorized_keys`）。
- **Binary 帧（1 字节 Tag + Payload）**：
  - `0x05`：上行语音（Pad → Mac `BlackHole 2ch`，16kHz / Mono IMA-ADPCM）
  - `0x06`：下行语音（Mac 系统音频 → Pad，16kHz / Mono IMA-ADPCM）
  - `0x07`：全屏 H.264 视频帧（Mac → Pad，flags + width + height + Annex-B H.264）
  - `0x08`：局部高清 ROI H.264 视频帧（Mac → Pad，flags + width + height + 16B Float32LE rect + Annex-B H.264）

更多架构与优化细节见 [docs/H264_STREAMING.md](docs/H264_STREAMING.md)、[docs/IMMERSIVE_KVM_UI.md](docs/IMMERSIVE_KVM_UI.md) 与 [docs/G9N9N_REMOTE_SUPPORT.md](docs/G9N9N_REMOTE_SUPPORT.md)。
