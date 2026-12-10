# 沉浸式全屏 KVM、外接键鼠透传与 UI 专业化重构设计文档（v1.5.0）

本文档记录 `macmini-remote` 在 **MatePad Mini 外接蓝牙鼠标与键盘** 场景下的整体 UI 专业化重构、沉浸式全屏交互设计、协议扩展，以及 HarmonyOS ArkUI 与 macOS CoreGraphics 底层适配的关键踩坑与解决方案。

---

## 1. 设计背景与目标

### 1.1 原有界面的痛点
- **主画布空间被严重挤压**：旧版界面常驻展示顶栏 IP 输入框、诊断流量条、46vp 的语音转发大按钮排以及底部文本输入栏，在 8.8 英寸 MatePad Mini 上合计占去约 230vp 垂直空间。
- **低频功能过度曝光**：语音转发（PTT / 麦克风常开）在实际使用中频率较低，但常年占据大面积底部区域；连接成功后 IP 输入框与快捷主机按钮也无需持续霸屏。
- **缺少外接键鼠原生体验**：
  - 未接入物理键盘事件透传，外接键盘无法直接打字或触发组合快捷键；
  - 外接鼠标在投屏画面上无法正常拖动 macOS 窗口，滚轮无法平滑翻页；
  - 平板本地系统光标与 Mac 远程采集光标同时显示，网络有延迟时会出现明显的双光标重影。

### 1.2 设计目标
1. **专业远程桌面 / KVM 级 UI**：主画布优先、浮层收纳、零布局抖动，统一 Dark Pro 视觉规范。
2. **沉浸式全屏投屏**：画面 `100% × 100%` 无边界铺满，配合自动隐身顶部悬浮胶囊，将 MatePad Mini 变成 Mac mini 的无线便携屏与原生控制台。
3. **完整外接键鼠透传**：支持绝对定位、左/右/中键、原生窗口拖拽、双击/三击、平滑滚轮、长按连发、修饰键+鼠标组合（`⌘+点击`、`⇧+点击`、`⌥+拖拽`）、F13–F20（PrintScreen/ScrollLock/Pause）及完整小键盘区。

---

## 2. UI 信息架构与交互设计

### 2.1 极简单行顶栏（46vp，非全屏模式）
```text
[ ● Mac mini · ↓120K/s ▾ ]       [ 触控遥控 | 实时投屏 ]       [ 🎤 ] [ 🔊 ] [ ⚙ 自动 4F ] [ ⛶ 全屏 ]
```
- **左侧连接状态胶囊**：展示在线状态灯、主机名、实时下行速率（缺少 Mac 辅助功能/屏幕录制权限时状态灯亮琥珀色）。点击展开「连接与诊断」浮层。
- **中间分段开关**：`触控遥控` 与 `实时投屏` 一键切换。
- **右侧精简操作区**：
  - `收起键盘`：仅在软键盘聚焦时动态显示。
  - `🎤`：点击展开「语音与音频转发」浮层（收纳 PTT 按住说话、麦克风常开、Mac 系统声音），开启麦克风时高亮绿色。
  - `🔊 / 🔇`：Mac 系统声音一键开关。
  - `⚙`：点击展开「画质与键鼠设置」浮层（画质预设、宽/FPS/质量、远程光标开关、滚轮反转、`Ctrl→⌘` 键位映射、局部高清 ROI 开关）。
  - `⛶ 全屏`：投屏模式下主操作按钮，一键进入沉浸式全屏。

### 2.2 无遮罩毛玻璃浮层（Non-blocking Popovers）
- 「连接与诊断」「语音与音频」「画质与键鼠」三个浮层采用 `Stack` 叠加渲染，**不挤压视频画布高度**。
- 外层容器采用 `HitTestMode.Transparent`（**不铺全屏遮罩背景**），打开浮层调整画质或光标开关时仍可直接点击顶栏切换面板或直接操作 Mac 画面；每个浮层右上角提供 `✕` 关闭按钮（再次点击对应顶栏按钮也可收起）。

### 2.3 双模式布局收敛
- **实时投屏模式（非全屏）**：彻底移除常驻底部语音与文本栏，底部仅保留 `34vp` 紧凑工具条（多屏切换、缩放胶囊 `− 100% +`、触屏模式切换、ROI 高清指示、`⌨ 文本`、右键/Esc/Enter）。
- **触控遥控模式**：左侧大触控板 + 精致三键，右侧键帽风格 Vibe Coding 快捷键网格与方向键，底部保留单行 `38vp` 文本注入栏。

### 2.4 沉浸式全屏与悬浮胶囊（Immersive Fullscreen）
- 配合 [EntryAbility.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/entryability/EntryAbility.ets) 已开启的 `setWindowLayoutFullScreen(true)` 与 `setWindowSystemBarEnable([])`，隐藏应用内所有顶栏、底栏、圆角与边框，纯黑 `#000000` 背景 `100% × 100%` 铺满。
- **顶部悬浮胶囊（Floating HUD）**：
  - 3.5 秒无操作自动收起为顶部居中的极细半透明小把手（带连接状态微点）。
  - 鼠标触碰屏幕顶部 `6vp` 边缘或点击把手即可展开，内含网速、多屏切换、缩放复位、音频、悬浮文本输入、设置与「退出全屏」。
  - 保留本地逃生热键 **`Ctrl + Alt + Esc`**，任何时候均可一键切换/退出全屏。
- **悬浮文本注入条**：在投屏或全屏下点击 `⌨`，于底部居中弹出半透明输入框，方便偶尔调用平板中文/语音输入法整句注入，发送或关闭后自动将焦点还给画布。

---

## 3. 通信协议扩展（v1.5.0，向后兼容 `protocolMajor = 1`）

在 [Protocol.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/Protocol.ets) 与 [RemoteServer.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/RemoteServer.swift) 中保持 `protocolMajor = 1`，客户端通过服务端版本号 `isVersionAtLeast(serverVer, 1, 5)` 自动探测并降级兼容旧服务端：

| 消息类型 | 方向 | 字段说明 | 用途 |
| :--- | :--- | :--- | :--- |
| `key_event` | Pad → Server | `{ code, down, modifiers? }` | 物理按键按下/抬起，支持长按连发与修饰键状态同步 |
| `release_all` | Pad → Server | `{}` | 切后台、退出全屏或断开连接时释放全部按键与鼠标键，防卡键 |
| `stream_config`（扩展） | Pad → Server | 新增可选 `showsCursor: boolean` | 控制 Mac 端 `SCStreamConfiguration.showsCursor`，消除双光标重影 |

---

## 4. 外接鼠标底层适配与踩坑总结

### 4.1 HarmonyOS 端：修复 `Image` 劫持鼠标拖拽
- **问题**：HarmonyOS ArkUI 的 `Image` 组件默认 `draggable(true)`。当外接鼠标在投屏画面上按下左键并拖动时，系统原生图片拖拽框架会直接拦截事件流，导致后续 `MouseAction.Move` / `Release` 中断，无法远程拖拽 Mac 窗口或框选文字。
- **解决**：
  - 为主画面与 ROI 覆盖层 `Image` 显式设置 `.draggable(false)` 与 `.hitTestBehavior(HitTestMode.None)`，所有指针事件统一由外层 `ScreenCanvas` 接管。
  - 在 `onMouse` 中调用 `event.stopPropagation()`，将 `focusScreenCanvas()` 延后到 `MouseAction.Release` 执行，避免按下瞬间焦点变化打断拖拽。
  - 拖拽期间将移动节流从 `12ms` 缩短至 `8ms`，并在 `Release` 前补发一次最终 `mouse_abs` 对齐落点；同时监听 `MouseAction.CANCEL` 自动释放鼠标键。
  - 过滤黑边（Letterbox）区域的点击，防止误触 Mac 屏幕边缘。

### 4.2 macOS 端：满足 WindowServer 窗口拖拽与滚轮识别条件
在 [InputController.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/InputController.swift) 中：
- **持久化事件源**：使用 `CGEventSource(stateID: .hidSystemState)`（回退 `.combinedSessionState`）替代 `nil`，确保同一操作序列属于同一 HID 会话。
- **窗口拖动与多击**：
  - 维护递增的 `mouseEventNumber`，在一次 `mouseDown → mouseDragged → mouseUp` 周期内复用同一编号，并正确写入 `mouseEventButtonNumber`（左 `0` / 右 `1` / 中 `2`）、`mouseEventDeltaX/Y` 与 `mouseEventClickState`（按下/抬起按时间与距离统计 1~3 击，拖动过程置 `0`）。
  - 缓存最近一次 `mouse_abs` 目标坐标供紧随其后的 `mouseDown/Up` 直接复用，避免读取到 WindowServer 尚未刷新的旧光标坐标。
  - 补齐鼠标中键（`.otherMouseDown/Up/Dragged`）与右键拖拽（`.rightMouseDragged`）。
- **平滑滚轮**：
  - `CGEvent(scrollWheelEvent2Source:)` 显式绑定 `eventSource` 与 `ev.location = currentMouseLocation()`。
  - 补齐 `scrollWheelEventIsContinuous = 1`、`scrollWheelEventPointDeltaAxis1/2` 与 `scrollWheelEventFixedPtDeltaAxis1/2`，确保浏览器、Finder、终端与 Electron 应用均可正常滚动。
  - Pad 端 [Index.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/pages/Index.ets) 过滤 `AxisAction.END`，并对不同蓝牙鼠标的滚轮步进值做自适应缩放（小步进 `≤2` 按 `32x`，大步进按 `4x`），支持反转滚轮方向。

---

## 5. 外接蓝牙键盘透传与踩坑总结

### 5.1 焦点丢失与 IME 拦截问题
- **问题**：进入沉浸全屏后顶栏销毁，焦点容易丢失；同时 HarmonyOS 输入法（IME）会在 `onKeyEvent` 之前优先消费字母键。
- **解决**：
  - 在页面根 `Stack` 上挂载 `.onKeyEventDispatch(...)` 与 `.onKeyEvent(...)`，只要处于投屏模式且当前未在输入框打字，在根节点直接拦截并消费所有物理按键（防止 `Tab` / 方向键 / `Enter` / `Space` 触发 ArkUI 焦点切换）。
  - 同时为 `ScreenCanvas` 挂载 `.focusOnTouch(true)` 与 `.onKeyPreIme(...)`（在输入法之前捕获按键），并用 `timestamp + keyCode + type` 去重防止重复发送。

### 5.2 键位映射与修饰键防卡键
- 在 [KeyMapper.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/KeyMapper.ets) 中完整映射：
  - 主键盘字母、数字、标点、编辑与导航键、`F1–F12`、`CapsLock`、`Insert`。
  - **PC 扩展功能键 → Mac 功能键**：`PrintScreen`（`SYSRQ`/`PRINT`/`F13`）→ `f13`（105）、`ScrollLock`（`SCROLL_LOCK`/`F14`）→ `f14`（107）、`Pause/Break`（`BREAK`/`F15`）→ `f15`（113），以及 `F16–F20`。
  - **完整小键盘区**：`NumLock`（Clear 71）、`0–9`、`.`、`+`、`-`、`*`、`/`、`=`、`,`、小键盘 `Enter`。
- **系统热键兼容**：提供 `Ctrl ↔ ⌘` 互换开关，解决通用蓝牙键盘在 HarmonyOS 上 `Win/Meta` 键容易被系统桌面劫持的问题。
- **防卡键兜底**：Mac 端通过 `.flagsChanged` 维护 `activeModifiers` 并附加到所有键盘、鼠标点击/拖动与滚轮事件；在 Pad `onPageHide`、`aboutToDisappear`、退出全屏、切换模式及服务端断连时均自动触发 `releaseAllInputs()`。

---

## 6. 核心文件清单

| 端 | 文件 | 职责 |
| :--- | :--- | :--- |
| Mac 服务端 | [InputController.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/InputController.swift) | HID 事件源、鼠标拖拽/中键/多击/滚轮、`keyEvent`、修饰键同步与防卡键释放、完整键码表 |
| Mac 服务端 | [ScreenAudioStreamer.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/ScreenAudioStreamer.swift) | 支持动态开关 `showsCursor`（隐藏/显示远程光标） |
| Mac 服务端 | [RemoteServer.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/RemoteServer.swift) | 协议 v1.5.0、`key_event` / `release_all` / `showsCursor` 路由与断连释放 |
| MatePad 端 | [Protocol.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/Protocol.ets) / [RemoteClient.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/RemoteClient.ets) | v1.5.0 协议定义与 `sendKeyEvent` / `sendReleaseAll` / `showsCursor` 发送封装 |
| MatePad 端 | [KeyMapper.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/KeyMapper.ets) | HarmonyOS `KeyCode` → Mac 键码映射（含 F13–F20、小键盘区、`Ctrl↔⌘`） |
| MatePad 端 | [Index.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/pages/Index.ets) | 专业化 Dark Pro UI、无遮罩毛玻璃浮层、沉浸式全屏与悬浮胶囊、键鼠事件处理 |

---

## 7. 后续演进方向

- **交互瞬时提帧（Interactive Boost）**：在自动画质模式下，检测到键鼠活动时短暂拉高 FPS，静止 2–3 秒后平滑回落省流。
- **物理键绑定语音 PTT**：支持自定义某颗物理键（如 `F12` 或 `Right Option`）按住说话，无需抬手触屏。
- **偏好持久化**：将「隐藏远程光标」「滚轮反转」「`Ctrl→⌘` 映射」「画质档位」持久化到本地 `Preferences`，重开 App 自动恢复。
