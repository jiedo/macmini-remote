# Mac mini Remote（MatePad Mini ↔ Mac mini 远程控制与双向语音）

一套专为 **HUAWEI MatePad Mini (HarmonyOS 6.1.1 / API 24)** 与 **Mac mini (macOS 14/15)** 设计的局域网远程控制与双向语音转发方案。

## 目录结构

```
macmini-remote/
├── mac-server/    # Mac mini 原生 Swift 菜单栏常驻 App（WebSocket + CoreAudio + ScreenCaptureKit + CGEvent）
└── pad-app/       # HarmonyOS MatePad Mini 客户端（ArkTS + AudioKit + NetworkKit + ImageKit）
```

## 核心功能

1. **遥控器模式（Vibe Coding 遥控器）**
   - 大面积多点触控板：单指移动光标、轻点左键、双击、双指滚动、双指轻点右键、拖拽锁定。
   - Vibe Coding 常用快捷键面板：`Esc`、`Tab`、`⌃C`、`⌘K`、`⌘L`、`⌘C/V/Z/S/A`、`⌘Space`、`Enter`、方向键与退格。
   - 底部文本输入栏：支持中文及平板自带语音输入法，一键注入到 Mac mini 当前焦点窗口。
2. **实时投屏模式**
   - Mac 端使用 `ScreenCaptureKit` 硬件采集主屏幕并压缩为 JPEG 帧流式传输至 MatePad。
   - 在平板画面上直接点击 / 双击 / 拖动即可精准控制 Mac mini 光标与点击。
3. **双向语音转发（配合 BlackHole 2ch）**
   - **上行（Pad 麦克风 → Mac `BlackHole 2ch`）**：支持「按住说话 (PTT)」与「麦克风常开」两种模式；Mac 端通过 `CoreAudio` + `AVAudioEngine` 将平板采集的 16kHz PCM 实时播放到 `BlackHole 2ch`，在 macOS 语音输入/听写/AI 语音工具（如 Typeless、Wispr Flow、Superwhisper、macOS 听写等）中将麦克风设为 **`BlackHole 2ch`** 即可使用。
   - **下行（Mac 系统声音 → Pad 扬声器）**：点击平板「Mac 声音: 开」，Mac 端通过 `ScreenCaptureKit` 采集系统音频（自动设置 `excludesCurrentProcessAudio = true` 排除自身写入 BlackHole 的声音，避免啸叫与回声）并实时推送到平板播放。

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

## 三、通信协议简述（WebSocket `ws://<IP>:8765`）

- **Text 帧（JSON 控制指令）**：`mouse_move`、`mouse_abs`、`mouse_click`、`mouse_down`、`mouse_up`、`scroll`、`text`、`key`、`stream_config`、`hello`、`ping`/`pong`。
- **Binary 帧（1 字节 Tag + Payload）**：
  - `0x01`：上行语音（Pad → Mac `BlackHole 2ch`，16kHz / Mono / S16LE PCM）
  - `0x02`：下行语音（Mac 系统音频 → Pad，16kHz / Mono / S16LE PCM）
  - `0x03`：实时屏幕帧（Mac → Pad，JPEG）
