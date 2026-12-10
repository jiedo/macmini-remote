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

## 4. 外接鼠标底层适配与踩坑总结（真机实证版）

### 4.1 HarmonyOS 平板端真实鼠标事件路由机制
在 MatePad Mini（HarmonyOS 6.1.1 / 平板模式，非 PC 桌面模式）上，系统多模态输入子系统（MMI / ArkUI）对蓝牙鼠标做了**触屏兼容转换**，**并非所有鼠标事件都走 `onMouse` / `onAxisEvent`**。通过真机 `InputKeyFlow` 与 `hilog` 实测确认的真实路由如下：

| 物理鼠标操作 | MMI 原始事件 | ArkUI 实际触发回调 | `event.source` / `event.sourceTool` | 备注 |
| :--- | :--- | :--- | :--- | :--- |
| **悬停移动** | `ac: move` | `onMouse (Move)` | `Mouse` | 正常触发，同步记录 `(lastHoverX, lastHoverY)` |
| **右键按下/抬起** | `ac: button-down/up BI:1` | `onMouse (Press/Release)` | `MouseButton.Right` | 正常触发 |
| **左键按下/拖动/抬起** | `ac: button-down/up BI:0` | **`onTouch (Down/Move/Up)`** | **`src=2 (TouchScreen)` + `tool=7 (MOUSE)`** | **不触发 `onMouse Press/Release`！** |
| **滚轮滚动** | `ac: axis-begin/update/end` | **`onTouch (Down/Move/Up)` + `PanGesture`** | **`src=2 (TouchScreen)` + `tool=1 (Finger)`** | **不触发 `onAxisEvent`！** 起点固定在当前光标 `(lastHoverX, lastHoverY)` |

### 4.2 HarmonyOS 端完整处理策略（[Index.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/pages/Index.ets)）
1. **左键点击与拖拽（覆盖平板模式 + PC 模式）**：
   - 在 `onTouch` 中识别 `event.source === SourceType.Mouse || event.sourceTool === SourceTool.MOUSE || event.sourceTool === 7`（当 `onMouse` 未已接管时）：
     - `TouchType.Down`（落在视频画面内）：发送 `sendMouseAbs(nx, ny)` + `sendMouseDown('left')`，进入 `touchMouseDragging = true`。
     - `TouchType.Move`：按 `8ms` 节流连续发送 `sendMouseAbs(nx, ny)`。
     - `TouchType.Up / Cancel`：补发最终 `sendMouseAbs(nx, ny)` + `sendMouseUp('left')` 精准对齐落点。
   - 在 `onMouse` 中保留原生 `Press / Move / Release / CANCEL` 处理（兼容右键、中键及 PC 模式左键），并将 `focusScreenCanvas()` 延后到 `Release` 执行，避免按下瞬间焦点变化打断拖拽。
   - 画布内图层（`XComponent` / `Image`）统一设置 `.hitTestBehavior(HitTestMode.None)`（`Image` 需加 `.draggable(false)` 防止触发系统图片拖拽），过滤黑边（Letterbox）区域误触。
2. **鼠标滚轮（60Hz 无损连续滚动，不误移动光标）**：
   - **主路径（平板模式，由 `PanGesture` 统一发射）**：实机连续注入验证发现，一旦第 1 个滚轮脉冲触发 `PAN RACC`，HarmonyOS 会将后续所有连续脉冲以 **60Hz（16ms/帧）平滑流** 发给 `PanGesture.onActionUpdate` 并停止发给 `onTouch`（若只在 `onTouch` 处理会导致 80% 连续脉冲丢失）。因此：
     - `onTouch` 在 `src=2, tool=1` 且落点接近光标 `(lastHoverX, lastHoverY)`（≤6vp）或 `t.id >= 10000` 时仅标记 `touchWheelActive = true` 拦截光标误移动，不重复发滚动；
     - `PanGesture`（`onActionStart / Update / End / Cancel`）作为唯一无损发射口发送 `sendScroll`；同时以 `offsetX === 0 && Math.abs(offsetY) >= 2` 兜底，确保刚移完鼠标立刻滚动也不漏判。
   - **兼容路径（PC 模式 / 触控板）**：同时保留 `onAxisEvent`（过滤 `AxisAction.END`，按步进自适应缩放 `≤2 → 32x`，`>2 → 4x`），并通过 `lastAxisEventTime` 去重。

### 4.3 macOS 端：满足 WindowServer 窗口拖拽与滚轮识别条件
在 [InputController.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/InputController.swift) 中：
- **持久化事件源**：使用 `CGEventSource(stateID: .hidSystemState)`（回退 `.combinedSessionState`）替代 `nil`，确保同一操作序列属于同一 HID 会话。
- **窗口拖动与多击**：
  - 维护递增的 `mouseEventNumber`，在一次 `mouseDown → mouseDragged → mouseUp` 周期内复用同一编号，并正确写入 `mouseEventButtonNumber`（左 `0` / 右 `1` / 中 `2`）与 `mouseEventDeltaX/Y`。
  - **关键踩坑**：`mouseEventClickState` 在 `.leftMouseDragged` 期间**必须保持为 `clickStateCount`（≥ 1）而不能置 `0`**，否则 macOS WindowServer 会忽略标题栏窗口拖拽追踪；同时按下/抬起按时间与距离统计 1~3 击，原生支持双击选词与三击选行。
  - 缓存最近一次 `mouse_abs` 目标坐标供紧随其后的 `mouseDown/Up` 直接复用，避免读取到 WindowServer 尚未刷新的旧光标坐标。
  - 补齐鼠标中键（`.otherMouseDown/Up/Dragged`）与右键拖拽（`.rightMouseDragged`）。
- **平滑滚轮**：
  - `CGEvent(scrollWheelEvent2Source:)` 显式绑定 `eventSource` 与 `ev.location = currentMouseLocation()`。
  - 设置 `scrollWheelEventIsContinuous = 1` 与 `scrollWheelEventPointDeltaAxis1/2`；**注意不要用 `setDoubleValueField` 覆盖 `scrollWheelEventFixedPtDeltaAxis1/2`**（该字段为 16.16 定点数，CoreGraphics 构造时会自动填充，错误写入会破坏滚轮事件）。

---

## 5. 外接蓝牙键盘透传与踩坑总结

### 5.1 焦点丢失与 IME 拦截问题
- **问题**：进入沉浸全屏后顶栏销毁，焦点容易丢失；同时 HarmonyOS 输入法（IME）会在 `onKeyEvent` 之前优先消费字母键。
- **解决**：
  - 在页面根 `Stack` 上挂载 `.onKeyEventDispatch(...)` 与 `.onKeyEvent(...)`，只要处于投屏模式且当前未在输入框打字，在根节点直接拦截并消费所有物理按键（防止 `Tab` / 方向键 / `Enter` / `Space` 触发 ArkUI 焦点切换）。
  - 同时为 `ScreenCanvas` 挂载 `.focusOnTouch(true)` 与 `.onKeyPreIme(...)`（在输入法之前捕获按键），并用 `timestamp + keyCode + type` 去重防止重复发送。

### 5.2 键位映射、全局热键标志位与防卡键
- 在 [KeyMapper.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/KeyMapper.ets) 中完整映射：
  - 主键盘字母、数字、标点、编辑与导航键、`F1–F12`、`CapsLock`、`Insert`。
  - **PC 扩展功能键 → Mac 功能键**：`PrintScreen`（`SYSRQ`/`PRINT`/`F13`）→ `f13`（105）、`ScrollLock`（`SCROLL_LOCK`/`F14`）→ `f14`（107）、`Pause/Break`（`BREAK`/`F15`）→ `f15`（113），以及 `F16–F20`。
  - **完整小键盘区**：`NumLock`（Clear 71）、`0–9`、`.`、`+`、`-`、`*`、`/`、`=`、`,`、小键盘 `Enter`。
- **关键踩坑（F13/F14/F15 无法触发 macOS 系统输入法切换或全局监听）**：
  - 通过 `defaults read com.apple.symbolichotkeys` 实证，macOS 对功能键（如 F14 输入法切换 `parameters = (65535, 107, 8388608)`）要求必须携带 **`CGEventFlags.maskSecondaryFn`（`0x800000`）**；小键盘键需携带 **`.maskNumericPad`（`0x200000`）**；方向键需同时携带 `[.maskSecondaryFn, .maskNumericPad]`。
  - 若 `ev.flags = flags` 直接清零，系统快捷键和全局热键监听程序会因标志位不匹配而忽略。现已在 `InputController.swift` 中按按键类型自动补齐固有标志位，并统一使用 `eventSource`。
- **系统热键兼容**：提供 `Ctrl ↔ ⌘` 互换开关，解决通用蓝牙键盘在 HarmonyOS 上 `Win/Meta` 键容易被系统桌面劫持的问题。
- **防卡键兜底**：Mac 端通过 `.flagsChanged` 维护 `activeModifiers` 并附加到所有键盘、鼠标点击/拖动与滚轮事件；在 Pad `onPageHide`、`aboutToDisappear`、退出全屏、切换模式及服务端断连时均自动触发 `releaseAllInputs()`。

---

## 6. 真机闭环排障方法论与工程经验

在本次鼠标拖拽、滚轮和 F14 全局快捷键的排查过程中，前几轮“凭文档/经验盲猜 → 让用户反复手动验证”效率极低且容易走偏；最终通过**端到端真机观测 + 注入闭环**一次性精准根治。沉淀以下可复用的工作方法：

1. **禁止盲猜，先看两端的真实原始事件**
   - **HarmonyOS 侧**：不要假设 SDK 文档里的 `onMouse` / `onAxisEvent` 在平板模式下一定会按桌面习惯触发。第一时间用 `hdc` 拉取系统多模态输入流与业务埋点日志：
     ```bash
     # 查看当前进程 PID 与应用自定义日志（注意使用与业务一致的 domain，如 0x0001）
     hdc -t <device> shell "pidof com.example.macminiremote"
     hdc -t <device> shell "hilog -x -P <pid> | grep -E 'InputKeyFlow|MouseInput|KeyInput' | tail -n 50"
     ```
     通过 `InputKeyFlow` 可以直接看到 MMI 层的原始动作（`ac: button-down BI:0`、`ac: axis-begin`）、ArkUI 命中树（`TTHNI`）和手势识别器（`TTHRTI`），一眼就能分辨事件是“没命中控件”、“被系统转成 Touch”还是“参数不符合预期”。
   - **macOS 侧**：不要凭印象猜系统热键或服务状态，直接检查真实运行环境：
     ```bash
     # 核对实际运行中的服务端进程与启动时间（防止测到旧版常驻进程）
     ps aux | grep -i MacMiniRemote | grep -v grep
     # 查看 macOS 实际存储的系统快捷键参数（键码 + 修饰位掩码）
     defaults read com.apple.symbolichotkeys AppleSymbolicHotKeys
     ```
2. **善用 `hdc shell uinput` 做硬件级自测闭环**
   - HarmonyOS 真机自带 `uinput` 工具，可以直接注入真实的虚拟鼠标移动、左/右键按下抬起、拖拽和滚轮事件，无需用户配合手工点按：
     ```bash
     hdc -t <device> shell "uinput -M -m 500 500 && uinput -M -d 0 && uinput -M -m 150 0 && uinput -M -u 0 && uinput -M -s 30"
     ```
   - 配合紧随其后的 `hilog` 抓取，形成 **「改代码 → 编译安装 → `uinput` 实机注入 → 查日志确认命中路径」** 的自动化闭环，验证通过后再交付用户复测。
3. **核对 SDK 枚举与真机运行时值**
   - 直接检索本地 DevEco Studio SDK 的 `.d.ts`（如 `common.d.ts`、`@ohos.multimodalInput.keyCode.d.ts`）确认 API 签名与枚举名称；同时对运行时可能存在差异的底层枚举（如真机 `sourceTool = 7` 与 `SourceTool.MOUSE`）通过实机日志打印真实数值做双保险兼容。

---

## 7. 核心文件清单

| 端 | 文件 | 职责 |
| :--- | :--- | :--- |
| Mac 服务端 | [InputController.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/InputController.swift) | HID 事件源、鼠标拖拽/中键/多击/滚轮、`keyEvent`、功能键/小键盘固有标志位、修饰键同步与防卡键释放 |
| Mac 服务端 | [ScreenAudioStreamer.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/ScreenAudioStreamer.swift) | 支持动态开关 `showsCursor`（隐藏/显示远程光标） |
| Mac 服务端 | [RemoteServer.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/RemoteServer.swift) | 协议扩展、`key_event` / `release_all` / `showsCursor` 路由与断连释放 |
| MatePad 端 | [Protocol.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/Protocol.ets) / [RemoteClient.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/RemoteClient.ets) | 协议定义与 `sendKeyEvent` / `sendReleaseAll` / `showsCursor` 发送封装 |
| MatePad 端 | [KeyMapper.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/KeyMapper.ets) | HarmonyOS `KeyCode` → Mac 键码映射（含 F13–F20、小键盘区、`Ctrl↔⌘`） |
| MatePad 端 | [Index.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/pages/Index.ets) | 专业化 Dark Pro UI、无遮罩毛玻璃浮层、沉浸式全屏与悬浮胶囊、平板鼠标/滚轮/键盘完整适配 |

---

## 8. 后续演进方向

- **滚轮手感进一步逼近直连 Mac**：
  - 去掉 Mac 端 `InputController.swift` 的 120Hz 二次缓动插值，改为 0 延迟直通（避免与 HarmonyOS `PanGesture` 自带的 60Hz 缓动叠加产生“波浪感”）。
  - 在平板端加入 macOS 风格非线性滚轮加速曲线（慢拨精细 `×1.0~1.2`，连续高速滚动平滑加速至 `×3.0`）。
- **交互瞬时提帧（Interactive Boost）**：在自动画质模式下，检测到键鼠活动时短暂拉高 FPS，静止 2–3 秒后平滑回落省流。
- **物理键绑定语音 PTT**：支持自定义某颗物理键（如 `F12` 或 `Right Option`）按住说话，无需抬手触屏。
- **偏好持久化**：将「隐藏远程光标」「滚轮反转」「`Ctrl→⌘` 映射」「画质档位」持久化到本地 `Preferences`，重开 App 自动恢复。
