# Mac Remote（iOS / iPadOS 客户端）

与 `pad-app`、`mac-client` 共用 v2 协议（`protocolMajor = 2`）的 iPhone / iPad 客户端：SwiftUI + UIKit，iOS 17+。

## 功能

- **实时投屏**：VideoToolbox 硬解 H.264（`0x07`）+ Metal BT.709 渲染；双指放大后请求局部 1:1 Retina ROI（`0x08`），最大 5×。
- **两种触摸方式**（会话内一键切换）：
  | 手势 | 触屏直点 | 触控板 |
  | --- | --- | --- |
  | 轻点 / 双击 | 在手指处左键单击 / 双击 | 在光标处单击 / 双击 |
  | 双击后按住拖动 | 左键拖拽 | 左键拖拽 |
  | 长按 / 双指轻点 | 右键 | 右键 |
  | 单指拖动 | 放大时平移画面，否则滚动 | 移动光标（带加速） |
  | 双指拖动 / 捏合 | 滚动 / 缩放 | 滚动 / 缩放 |
- **键盘**：
  - 外接蓝牙键盘：`key_event` 按下/抬起原样透传，由 Mac 输入法处理。
  - 软键盘：逐键实时发送；快捷键栏提供 ⌘⌃⌥⇧ 粘滞修饰键、方向/编辑键、F1–F12、常用 Vibe Coding 快捷键。
  - 文本输入栏：原生输入框，支持中文输入法与听写，回车整段注入（可选发送后自动回车）。
- **双向语音**（16kHz IMA-ADPCM + VAD）：按住说话 / 麦克风常开 → Mac `BlackHole 2ch`；Mac 系统声音下行播放；支持 AirPods、来电中断与路由切换后自动恢复，后台可继续播放。
- **会话管理**：多主机配置（支持粘贴 `IP:端口`）、断线指数退避自动重连、进入后台自动暂停视频与释放按键、会话中屏幕常亮、隐私幕布、Mac 显示配置（横屏/竖屏 720p、竖屏 1080p，连接时按手机横竖屏自动选择）、画质预设、锁定 Mac。

## 构建与安装

```bash
make ios                                   # 模拟器编译（无需签名）
make ios-sim                               # 编译并在模拟器启动（IOS_SIM="iPhone 17 Pro"）
make ios-device TEAM=<团队ID> DEVICE=<UDID或名称>   # 签名并安装到真机
make ios-open                              # 在 Xcode 中打开
```

真机首次安装需在 iPhone「设置 → 通用 → VPN 与设备管理」中信任开发者证书，并开启「开发者模式」。如需修改包名，编辑 `MacMiniRemote.xcodeproj` 中的 `PRODUCT_BUNDLE_IDENTIFIER`（默认 `com.example.macminiremote.ios`）。

首次连接时 iOS 会请求 **本地网络** 权限，必须允许，否则无法连接局域网内的 Mac。

## 工程结构

```
ios-app/
├── MacMiniRemote.xcodeproj    # Xcode 16+ 同步文件夹工程（新增文件放入 MacMiniRemote/ 即自动加入编译）
├── Config/Info.plist          # 仅含 UIBackgroundModes 等无法用 INFOPLIST_KEY_* 表达的键
└── MacMiniRemote/
    ├── App/      # 入口、AppViewModel（会话生命周期、重连、前后台）
    ├── Core/     # Protocol / RemoteClient / ImaAdpcmCodec（与 mac-client 同源）、偏好与预设
    ├── Video/    # H264StreamRenderer（与 mac-client 同源）、VideoRendererHub、RemoteViewportView（手势/ROI）
    ├── Input/    # HID 键码映射、键盘转发、软键盘输入视图
    ├── Audio/    # AVAudioSession + AVAudioEngine 双向语音
    └── UI/       # 主机列表、会话界面、快捷键栏、文本输入栏、设置
```

`Core/Protocol.swift`、`Core/RemoteClient.swift`、`Core/ImaAdpcmCodec.swift`、`Video/H264StreamRenderer.swift` 复制自 `mac-client`，修改线协议时两端需同步。iOS 版 `RemoteClient` 额外增加了 `waiting` 状态、连接超时与本地网络权限错误提示。

## 已知限制

- ⌘Tab、⌘Space、⌘H 等组合被 iOS 系统占用，外接键盘无法透传，请使用快捷键栏发送。
- 软键盘直输模式不支持中文组字，中文请用文本输入栏。
- 暂不支持 pad-app 的 SSH 隧道连接；跨网络使用请借助 Tailscale 等 VPN。
