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
2. **沉浸式全屏投屏**：默认使用全屏黑色画布，远程桌面等比铺满画布，超出部分可平移查看。
3. **完整外接键鼠透传**：支持绝对定位、左/右/中键、原生窗口拖拽、双击/三击、平滑滚轮、长按连发、修饰键+鼠标组合（`⌘+点击`、`⇧+点击`、`⌥+拖拽`）、F13–F20（PrintScreen/ScrollLock/Pause）及完整小键盘区。

---

## 2. UI 信息架构与交互设计

### 2.1 快捷连接与全屏工具栏

未连接时，画布中央显示「办公室」「外出」「SSH 隧道」三个快捷按钮。SSH 使用已保存的配置，缺少必填项时打开连接面板；私钥可在面板中直接生成（Ed25519），下次直连时公钥会自动发给 Mac，在菜单栏批准即可，也可以把「复制授权命令」的内容在 Mac 终端执行一次。每次连接后，远程桌面从最左侧开始显示，超出画布的部分可横向拖动查看。

投屏只保留全屏布局。浮窗操作条按使用频率排列：语音、退格、回车 ｜ 3 个自定义键 ｜ 更多、连接状态与下行速率、收起。

### 2.2 顶部居中设置面板
- 点击操作条中的速率打开「连接」，点击「更多 → 设置」打开「分辨率」，长按自定义键打开「键鼠」。面板顶部可直接切换分页。
- 面板顶部留出 32vp，最大尺寸为 420 × 440vp。切换分页时位置和大小保持一致，超长内容在分页栏下方滚动。
- 面板叠加在画布上，未遮挡的画面仍可操作。点击右上角的 `✕` 关闭面板。

### 2.3 沉浸式全屏与浮窗操作条（Immersive Fullscreen）
- 配合 [EntryAbility.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/entryability/EntryAbility.ets) 已开启的 `setWindowLayoutFullScreen(true)` 与 `setWindowSystemBarEnable([])`，隐藏应用内所有顶栏、底栏、圆角与边框，纯黑 `#000000` 背景 `100% × 100%` 铺满。
- **浮窗操作条（Floating HUD）**：默认展开并停靠在黑边（横屏顶部、竖屏摄像头一侧），点击「−」收起为 48vp 方块。两种形态均可拖动；按住语音键或退格键时不会拖动浮窗。
- **浮窗位置**：横屏、竖屏分别按窗口比例保存。拖回停靠点附近（24vp 内）会吸附并清除自定义位置。
- **语音键**：按住说话、松开结束；300ms 内轻点则锁定，再点一次结束。会话开始时按下 Mac `Fn` 并打开平板麦克风，结束时延迟 220ms 再释放，避免丢尾音。失焦、断线或遥控器语音启动时立即中止。实现见 `PadVoiceController.ets`。
- **自定义键**：动作取自遥控器动作库 `REMOTE_ACTION_CATALOG`，默认 `⌃D`、`F15`、`F14`，长按或在「键鼠」设置页修改。
- **更多面板**：Mac 声音、麦克风常开、隐私遮罩、竖屏分辨率、锁屏、解锁、Fn 单击、设置。点击面板外关闭。

### 2.4 触控手势

| 手势 | 动作 |
| :--- | :--- |
| 轻点 / 双击 | 左键单击 / 双击 |
| 长按（420ms，出现圆环）后松开 | 右键 |
| 长按后移动超过 8vp | 左键拖拽，从手指最初落点开始 |
| 双指轻点（320ms 内） | 右键 |
| 双指滑动 / 捏合 | 滚动 / 缩放 |
| 三指左滑 / 右滑 | `⌃→` / `⌃←` 切换桌面 |
| 三指上滑 | `⌃↑` 调度中心 |

滚轮方向、键位、远程光标、局部高清和画质参数会自动保存，连接、旋转或切换分辨率时不再重置画质。

---

## 3. 通信协议扩展（v1.5.0，向后兼容 `protocolMajor = 1`）

在 [Protocol.ets](file:///Users/hk/astudy/matepad/macmini-remote/pad-app/entry/src/main/ets/services/Protocol.ets) 与 [RemoteServer.swift](file:///Users/hk/astudy/matepad/macmini-remote/mac-server/Sources/MacMiniRemote/RemoteServer.swift) 中保持 `protocolMajor = 1`，客户端通过服务端版本号 `isVersionAtLeast(serverVer, 1, 5)` 自动探测并降级兼容旧服务端：

| 消息类型 | 方向 | 字段说明 | 用途 |
| :--- | :--- | :--- | :--- |
| `key_event` | Pad → Server | `{ code, down, modifiers? }` | 物理按键按下/抬起，支持长按连发与修饰键状态同步 |
| `release_all` | Pad → Server | `{}` | 切后台、窗口失焦或断开连接时释放全部按键与鼠标键，防卡键 |
| `stream_config`（扩展） | Pad → Server | 新增可选 `showsCursor: boolean` | 控制 Mac 端 `SCStreamConfiguration.showsCursor`，消除双光标重影 |

---

## 4. 外接鼠标底层适配与踩坑总结（真机实证版）

连接后外接鼠标直接控制 Mac。画面内的移动、首次点击、拖拽和滚轮均透传，光标不锁定。

点击顶部菜单、底部输入栏或弹窗区域只操作本地控件，不向 Mac 转发鼠标按键。控件外的画面仍可正常操作。

单指快速横滑后，画面沿松手方向减速滑行，到边界即停。滑行中再次按下可停止画面，这次点按不会发送到 Mac。双指缩放以手势中心为锚点，范围为 100%～250%。滚轮合成的首个垂直移动由手势判定，避免同时触发单指平移。

全屏 1 倍时，Mac 合并桌面等比缩放，覆盖整个画布，平移到边界时也不预留黑边。以 10:16 的 Pad 为例，18:16 双屏按高度适配、左右平移，切换到 9:16 单屏后按宽度适配、上下平移。最小倍率仍可用鼠标或单指平移。

鼠标推移按应用窗口边界判断，全屏下对应 Pad 屏幕四边，经过黑边不会触发。根据窗口内指针的实际位移与 `rawDeltaX/Y` 估算移动比例，仅将超出边界的位移用于平移，停手即停。实际速度取决于系统鼠标加速和边界处的增量上报。

窗口失焦或断开连接时释放按键。触屏和物理键盘仍按原规则处理。

### 4.1 HarmonyOS 平板端真实鼠标事件路由机制
在 MatePad Mini（HarmonyOS 6.1.1 / 平板模式，非 PC 桌面模式）上，系统多模态输入子系统（MMI / ArkUI）对蓝牙鼠标做了**触屏兼容转换**，**并非所有鼠标事件都走 `onMouse` / `onAxisEvent`**。通过真机 `InputKeyFlow` 与 `hilog` 实测确认的真实路由如下：

| 物理鼠标操作 | MMI 原始事件 | ArkUI 实际触发回调 | `event.source` / `event.sourceTool` | 备注 |
| :--- | :--- | :--- | :--- | :--- |
| **悬停移动** | `ac: move` | `onMouse (Move)` | `Mouse` | 正常触发，同步记录 `(lastHoverX, lastHoverY)` |
| **右键按下/抬起** | `ac: button-down/up BI:1` | `onMouse (Press/Release)` | `MouseButton.Right` | 正常触发 |
| **左键按下/拖动/抬起** | `ac: button-down/up BI:0` | **`onTouch (Down/Move/Up)`** | **`src=2 (TouchScreen)` + `tool=7 (MOUSE)`** | **不触发 `onMouse Press/Release`！** |
| **滚轮滚动** | `ac: axis-begin/update/end` | **`onTouch (Down/Move/Up)` + `PanGesture`** | **`src=2 (TouchScreen)` + `tool=1 (Finger)`** | **不触发 `onAxisEvent`！** 起点固定在当前光标 `(lastHoverX, lastHoverY)` |

### 4.2 HarmonyOS 端完整处理策略（[ScreenInputController.ets](../pad-app/entry/src/main/ets/services/ScreenInputController.ets)）
1. **左键点击与拖拽（覆盖平板模式 + PC 模式）**：
   - 在 `onTouch` 中识别 `event.source === SourceType.Mouse || event.sourceTool === SourceTool.MOUSE || event.sourceTool === 7`（当 `onMouse` 未已接管时）：
     - `TouchType.Down`（落在视频画面内）：发送 `sendMouseAbs(nx, ny)` + `sendMouseDown('left')`，进入 `touchMouseDragging = true`。
     - `TouchType.Move`：按 `8ms` 节流连续发送 `sendMouseAbs(nx, ny)`。
     - `TouchType.Up / Cancel`：补发最终 `sendMouseAbs(nx, ny)` + `sendMouseUp('left')` 精准对齐落点。
   - 在 `onMouse` 中保留原生 `Press / Move / Release / CANCEL` 处理（兼容右键、中键及 PC 模式左键），并将 `focusScreenCanvas()` 延后到 `Release` 执行，避免按下瞬间焦点变化打断拖拽。
   - 画布内图层（`XComponent` / `Image`）统一设置 `.hitTestBehavior(HitTestMode.None)`（`Image` 需加 `.draggable(false)` 防止触发系统图片拖拽），过滤黑边（Letterbox）区域误触。
2. **鼠标滚轮（60Hz 无损连续滚动，不误移动光标）**：
   - **主路径（平板模式，由 `PanGesture` 统一发射）**：实机连续注入验证发现，一旦第 1 个滚轮脉冲触发 `PAN RACC`，HarmonyOS 会将后续所有连续脉冲以 **60Hz（16ms/帧）平滑流** 发给 `PanGesture.onActionUpdate` 并停止发给 `onTouch`（若只在 `onTouch` 处理会导致 80% 连续脉冲丢失）。因此：
     - `onTouch` 根据落点距光标 ≤6vp 或 `t.id >= 10000` 识别合成的滚轮触摸事件。
     - `PanGesture` 将滚轮增量交给 `routeWheel`，通过 `sendScroll` 发送到 Mac。以 `offsetX === 0 && Math.abs(offsetY) >= 2` 兜底识别刚移动鼠标后的滚动。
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
- **防卡键兜底**：Mac 端通过 `.flagsChanged` 维护 `activeModifiers` 并附加到所有键盘、鼠标点击/拖动与滚轮事件；在 Pad `onPageHide`、`aboutToDisappear`、窗口失焦及服务端断连时均自动触发 `releaseAllInputs()`。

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
| MatePad 主页面 | [Index.ets](../pad-app/entry/src/main/ets/pages/Index.ets) | 连接状态、视频画布、ROI、画布事件绑定与设置面板布局 |
| MatePad 输入处理 | [ScreenInputController.ets](../pad-app/entry/src/main/ets/services/ScreenInputController.ets) | 键鼠透传、触摸手势、惯性平移与按键释放 |
| MatePad 浮窗操作条 | [FloatingHud.ets](../pad-app/entry/src/main/ets/components/FloatingHud.ets) | 操作条布局、更多面板、拖动与位置保存 |
| MatePad 设置分页 | [ConnectionSettings.ets](../pad-app/entry/src/main/ets/components/ConnectionSettings.ets)、[StreamSettings.ets](../pad-app/entry/src/main/ets/components/StreamSettings.ets)、[AudioSettings.ets](../pad-app/entry/src/main/ets/components/AudioSettings.ets) | 连接与诊断、画质与键鼠、语音与音频 |
| MatePad 悬浮按键 | [FloatingKeys.ets](../pad-app/entry/src/main/ets/components/FloatingKeys.ets) | 常用按键与可展开的 ⌘ 快捷键 |

---

## 8. 后续演进方向

- **滚轮手感进一步逼近直连 Mac**：
  - 去掉 Mac 端 `InputController.swift` 的 120Hz 二次缓动插值，改为 0 延迟直通（避免与 HarmonyOS `PanGesture` 自带的 60Hz 缓动叠加产生“波浪感”）。
  - 在平板端加入 macOS 风格非线性滚轮加速曲线（慢拨精细 `×1.0~1.2`，连续高速滚动平滑加速至 `×3.0`）。
- **交互瞬时提帧（Interactive Boost）**：在自动画质模式下，检测到键鼠活动时短暂拉高 FPS，静止 2–3 秒后平滑回落省流。
- **物理键绑定语音 PTT**：支持自定义某颗物理键（如 `F12` 或 `Right Option`）按住说话，无需抬手触屏。
- **偏好持久化**：将「隐藏远程光标」「滚轮反转」「`Ctrl→⌘` 映射」「画质档位」持久化到本地 `Preferences`，重开 App 自动恢复。
