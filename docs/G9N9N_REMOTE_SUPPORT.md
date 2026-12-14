# Google G9N9N 蓝牙遥控器在 HarmonyOS（MatePad）上的实测与接入文档

> 验证日期：2026-12-14  
> 验证设备：HUAWEI MatePad Mini（HarmonyOS 6.1.1 / API 24） + Google Chromecast Voice Remote（`G9N9N`）  
> 参考实现：`remote-buddy`（`G9N9NProtocol.swift` / `ATVVProtocol.swift`）

---

## 1. 实测结论总览

在 HarmonyOS MatePad 上，通过 **系统按键事件通道（`KeyEvent` + `onBackPress`）** 与 **BLE GATT 通道（`@kit.ConnectivityKit`）** 双通道结合，已经完成对 Google G9N9N 遥控器的全量验证：

1. **15 / 15 颗物理按键全部可检测**：
   - 方向键（上/下/左/右）、OK 确认、返回、电源、输入源、YouTube、Netflix、音量+、音量-、静音均可在 App 前台通过 HarmonyOS 系统事件直接捕获；
   - 主页键虽由系统强制返回桌面，但在 BLE GATT 订阅 HID Report（`0x2A4D`）后仍可收到原始报文（`0A 00`）；
   - 语音键走 BLE GATT **ATVV 语音服务（`AB5E0001-...`）**，按下直接触发 `AUDIO_START (0x04)` 并开始推送音频流。
2. **ATVV 16 kHz IMA-ADPCM 语音流可在 HarmonyOS 端实时解码与播放**：
   - 实测固件 `HID 0x0110 / 26.5`（`VID:PID = 18D1:9450`）每包发送 240 字节 ADPCM 数据（解码出 480 个 16-bit PCM 采样 ≈ 30 ms）；
   - 经 `AtvvImaAdpcmDecoder`（high-nibble-first + `AUDIO_SYNC 0x0A` 同步 + 3 点二项平滑滤波）实时解码为 16 kHz 单声道 PCM16LE 后，在 MatePad 扬声器回放可清晰听清人声，音质与桌面端一致；
   - 实测存在较明显底噪，与电脑端一致，属于 G9N9N 廉价 MEMS 麦克风 + 4-bit ADPCM 压缩的硬件固有特性，不影响语音识别（ASR / 听写）使用。
3. **HarmonyOS 能力边界（与桌面端的区别）**：
   - **App 前台内**：可完整拦截绝大多数按键并接收 BLE GATT ATVV 语音流，适合作为 `macmini-remote` 远程桌面的无线快捷键 + 无线麦克风；
   - **系统全局（后台/跨应用）**：HarmonyOS 沙盒不允许普通第三方 App 在后台全局拦截其他应用的按键或向其他应用注入文本/快捷键，因此无法直接做成桌面端那种系统全局快捷语音输入工具。

---

## 2. G9N9N 15 颗按键在 HarmonyOS 上的实测映射表

> 实测设备参数：`src=4`、`dev=9`（BLE HID 蓝牙遥控器）。

| 物理按键 | HID Consumer Usage | HarmonyOS 实测事件 / `keyCode` | 触发通道 | 行为备注 |
| :--- | :--- | :--- | :--- | :--- |
| **↑ 上** | `0x0042` | `2012` (`KEYCODE_DPAD_UP`) | `onKeyEventDispatch` | DOWN / UP 均正常下发 |
| **↓ 下** | `0x0043` | `2013` (`KEYCODE_DPAD_DOWN`) | `onKeyEventDispatch` | DOWN / UP 均正常下发 |
| **← 左** | `0x0044` | `2014` (`KEYCODE_DPAD_LEFT`) | `onKeyEventDispatch` | DOWN / UP 均正常下发 |
| **→ 右** | `0x0045` | `2015` (`KEYCODE_DPAD_RIGHT`) | `onKeyEventDispatch` | DOWN / UP 均正常下发 |
| **OK 确认** | `0x0041` | `2016` (`KEYCODE_DPAD_CENTER`) | `onKeyEventDispatch` | 注意不是 `KEYCODE_ENTER` |
| **返回** | `0x0224` | `onBackPress()` | 页面返回钩子 | 返回 `true` 即可在页面内拦截 |
| **电源** | `0x019E` | `2809` (`KEYCODE_SCREENLOCK`) | `onKeyEventDispatch` | DOWN / UP 均正常下发，不会锁屏 |
| **输入源** | `0x0089` / `0x0189` | `2672` (`KEYCODE_TV`) | `onKeyEventDispatch` | DOWN / UP 均正常下发 |
| **YouTube** | `0x0077` | `10588` (`KEYCODE_INVALID`) | `onKeyEventDispatch` | DOWN / UP 均正常下发，可直接自定义 |
| **Netflix** | `0x0078` | `10589` (`KEYCODE_INVALID`) | `onKeyEventDispatch` | DOWN / UP 均正常下发，可直接自定义 |
| **音量 +** | `0x00E9` | `16` (`KEYCODE_VOLUME_UP`) | `onKeyEventDispatch` | 系统消费 `DOWN` 调音量，仅下发 `UP` |
| **音量 -** | `0x00EA` | `17` (`KEYCODE_VOLUME_DOWN`) | `onKeyEventDispatch` | 系统消费 `DOWN` 调音量，仅下发 `UP` |
| **静音** | `0x00E2` | `22` (`KEYCODE_VOLUME_MUTE`) | `onKeyEventDispatch` | 系统消费 `DOWN`，`UP` 下发给 App |
| **主页** | `0x0223` | GATT Report `0A 00` / `00 00` | `BLE HID (0x2A4D)` | 系统层强制返回桌面，App 无法拦截回桌面 |
| **语音键** | `ATVV` / `0x0221` | `AUDIO_START (04 03 02 xx)` / `AUDIO_STOP (00 xx)` | `BLE ATVV (AB5E0004)` | 不走 `KeyEvent`，必须经 BLE GATT ATVV 通道 |

### 为什么之前在桌面或普通页面按上下左右没反应？
1. 平板桌面与普通触屏页面未激活硬件焦点态，方向键属于焦点导航键，不会触发点击；
2. 在 ArkUI 页面中，接收容器必须设置 `.focusable(true)`、`.defaultFocus(true)`，并在 `onPageShow()` 时主动 `focusControl.requestFocus(...)`，且子按钮设为 `.focusable(false)` 防止抢走焦点。

---

## 3. BLE GATT 与 ATVV 语音协议细节

### 3.1 相关 GATT Service / Characteristic UUID

| 服务 / 特征 | UUID | 用途 |
| :--- | :--- | :--- |
| Device Information Service | `0000180A-...` | 读取厂商(`2A29`)、型号(`2A24`)、固件(`2A26`)、硬件(`2A27`)、**PnP ID(`2A50`)** |
| Battery Service | `0000180F-...` | 读取遥控器电量百分比（`2A19`） |
| HID Service | `00001812-...` | 订阅 HID Report（`2A4D`），可接收 2 字节索引或 16-bit LE 原始报文 |
| **ATVV Service** | `AB5E0001-5A21-4F05-BC7D-AF01F617B664` | Google Android TV Voice 语音服务 |
| ├ ATVV TX（写命令） | `AB5E0002-5A21-4F05-BC7D-AF01F617B664` | 发送 `GET_CAPS` / `MIC_OPEN` / `MIC_CLOSE` / `MIC_EXTEND` |
| ├ ATVV Audio（通知） | `AB5E0003-5A21-4F05-BC7D-AF01F617B664` | 接收 16 kHz IMA-ADPCM 语音音频包（实测每包 240 B） |
| └ ATVV Control（通知） | `AB5E0004-5A21-4F05-BC7D-AF01F617B664` | 接收 `CAPS_RESP` / `START_SEARCH` / `AUDIO_START` / `AUDIO_SYNC` / `AUDIO_STOP` |

### 3.2 ATVV 交互与解码流程

1. **握手**：订阅 `AB5E0004`（Control）和 `AB5E0003`（Audio）通知后，向 `AB5E0002`（TX）写入 `GET_CAPS v1.0`：`0A 01 00 00 03 03`。
2. **能力返回（`0x0B`）**：解析协议版本（`bytes[1..2]`）、支持的 codec（`bytes[3]`）与 `frameSize`（`bytes[5..6]`，常见 `134` 或 `240`）。
3. **开始推流（`0x04`）**：按住语音键收到 `04 <interaction> <codec> <sessionID>`（实测 `04 03 02 21`，`codec=0x02` 表示 16 kHz IMA-ADPCM），重置解码器并开始接收音频帧。
4. **帧边界同步（`0x0A`）**：收到 `AUDIO_SYNC`（长度 ≥ 7）时，取大端有符号 `Int16` `predictor = (bytes[4] << 8) | bytes[5]` 与 `stepIndex = bytes[6]`，在下一帧边界同步解码器状态。
5. **IMA-ADPCM 解码**：
   - 每个字节按 **高 4 bit 在前、低 4 bit 在后（high-nibble-first）** 解码出 2 个 16-bit PCM 采样；
   - 解码后经 3 点因果二项平滑滤波 `(beforeLast + 2 * last + sample) >> 2` 与增益缩放，输出标准 **16 kHz / Mono / S16LE** PCM 音频。
6. **结束推流（`0x00`）**：松开语音键收到 `00 <sessionID>`，flush 剩余缓冲并结束本次录音。

---

## 4. 连接方式与功耗评估

### 4.1 无需手动扫描
- 遥控器已与 HarmonyOS 系统配对连接，正式接入时**不需要**做蓝牙空口扫描（BLE Scan）。
- App 启动或进入远程桌面时，通过 `connection.getPairedDevices()` + `ble.getConnectedBLEDevices()` 做毫秒级本地查询（或匹配已保存的设备地址），自动静默建立 GATT 会话即可。
- 若仅使用普通按键（不需要语音键），则完全无需蓝牙权限和 GATT 连接。

### 4.2 功耗与省电策略
- **待机几乎不增加额外耗电**：App 创建 `GattClientDevice` 复用的是系统已建立的同一条 BLE ACL 物理链路，待机期间零心跳、零数据包，遥控器正常按原休眠策略省电。
- **耗电集中在开麦期间**：仅按下语音键、白灯亮起持续传音频（~8 KB/s）时耗电明显。
- **工程省电约定**：
  1. App 切到后台或退出时主动 `disconnect()` + `close()` 释放 GATT 客户端，不在后台轮询重连；
  2. 若后续支持“点按免提”模式，需加最长录音时长保护（如 60 秒或静音超时自动发送 `MIC_CLOSE`）。

---

## 5. 当前代码结构与后续接入规划

### 5.1 已实现的检查工具代码

| 文件 | 职责 |
| :--- | :--- |
| [RemoteInspector.ets](../pad-app/entry/src/main/ets/pages/RemoteInspector.ets) | 遥控器检查独立分页：15 键实时高亮矩阵、BLE GATT 硬件批次探测、ATVV 音量电平与回放、实时日志流 |
| [RemoteInspectorService.ets](../pad-app/entry/src/main/ets/services/RemoteInspectorService.ets) | G9N9N 按键映射、`KeyCode` 解析、BLE GATT 设备列表/DIS/电量/HID/ATVV 协议交互 |
| [AtvvAudioPlayer.ets](../pad-app/entry/src/main/ets/services/AtvvAudioPlayer.ets) | 16 kHz High-Nibble-First IMA-ADPCM 解码器与 `@kit.AudioKit` `AudioRenderer` 扬声器回放器 |
| [Index.ets](../pad-app/entry/src/main/ets/pages/Index.ets) | 顶部导航栏 `🎮 遥控器` 入口与设置弹窗入口 |
| [module.json5](../pad-app/entry/src/main/module.json5) | 声明 `ohos.permission.ACCESS_BLUETOOTH` 权限 |

### 5.2 后续正式接入 `macmini-remote` 建议

1. **自动静默连接管理器**：在主界面按需连接已绑定的 G9N9N，监听前后台切换自动连接/释放。
2. **遥控器语音直推 Mac 虚拟麦克风**：
   - 将 G9N9N 解码后的 16 kHz PCM16LE 经项目现有的 `ImaAdpcmEncoder`（或高通滤波 + VAD 静音门限去底噪）直接复用 WebSocket `0x05` 上行通道发往 Mac `BlackHole 2ch`；
   - 可选配置：按下/松开语音键时自动向 Mac 发送指定的语音听写快捷键（如 `Fn` / `⌥Space`），实现“按住遥控器说话 → 直接上屏文字”。
3. **自定义按键映射**：
   - 为方向键、OK、返回、电源、输入源、YouTube、Netflix 提供可配置动作（Mac 组合键、滚轮翻页、切换局部高清 ROI、切换显示器、切换沉浸全屏等），并支持单击 / 长按区分。
