# Mac Remote（iOS / iPadOS 客户端）

与 `pad-app`、`mac-client` 共用 v2 协议（`protocolMajor = 2`）的 iPhone / iPad 客户端：SwiftUI + UIKit，iOS 17+。

## 功能

- **实时投屏**：VideoToolbox 硬解 H.264（`0x07`）+ Metal BT.709 渲染；双指放大后请求局部 1:1 Retina 画面（`0x08`），最大 5×。
- **自适应帧率**：画质预设「均衡」「清晰」默认使用自动帧率，静止 4fps，操作时由服务端升到 30fps；「省流」固定 4fps，「流畅」固定 30fps。宽度、帧率、质量可在「设置 → 显示 → 高级」单独调整。
- **两种触摸方式**（会话内一键切换）：
  | 手势 | 触屏直点 | 触控板 |
  | --- | --- | --- |
  | 轻点 / 双击 | 在手指处左键单击 / 双击 | 在光标处单击 / 双击 |
  | 长按（出现圆环）后松开 / 双指轻点 | 右键 | 右键 |
  | 长按后移动 / 双击后按住移动 | 左键拖拽 | 左键拖拽 |
  | 单指拖动 | 放大时平移画面，否则滚动（均带惯性） | 移动光标（带加速） |
  | 双指拖动 / 捏合 | 滚动 / 缩放 | 滚动 / 缩放 |
  | 三指左滑 / 右滑 / 上滑 | `⌃→` / `⌃←` / `⌃↑` | 同左 |
- **外接鼠标 / 触控板**：移动、左中右键、拖拽和滚动直接作用于 Mac。
- **键盘**：
  - 外接键盘：`key_event` 按下/抬起原样透传，由 Mac 输入法处理。
  - 软键盘：逐键实时发送。快捷键栏提供 ⌘⌃⌥⇧（点一次只作用于下一个键，点两次锁定）、方向/编辑键（按住连发）、F1–F15 和常用快捷键。
  - 文本输入栏：原生输入框，支持中文输入法与听写，回车整段注入（可选发送后自动回车）。
- **语音键**：按住说话、松开结束；300ms 内轻点则锁定，再点一次结束。会话期间按住 Mac 的 `Fn`（可在设置中关闭）并打开手机麦克风，结束时延迟 220ms 释放以免丢尾音。
- **双向语音**（16kHz IMA-ADPCM + VAD）：手机麦克风 → Mac `BlackHole 2ch`，Mac 系统声音 → 手机；支持 AirPods、来电中断与路由切换后自动恢复，后台可继续播放。
- **断线重连**：1s 起、上限 15s 退避，网络恢复时立即重试。期间保留最后一帧和缩放，恢复后还原隐私幕布、Mac 声音、分辨率和局部高清；麦克风不自动恢复。4s 一次心跳，10s 无任何数据视为断线。版本不兼容或被其他设备接管时不重试，首次连接失败直接返回列表。
- **SSH 连接**：主机可选「局域网直连」或「SSH」。SSH 模式下全部数据经 SSH 端口转发到 Mac 本机的服务端口，只需 SSH 端口可达。
  - 私钥支持 Ed25519、ECDSA、RSA（OpenSSH 或 PEM，可带口令），可在 App 内生成 Ed25519 密钥，也可从剪贴板或文件导入，只存在本机钥匙串中，不同步 iCloud。
  - 首次连接自动记录主机指纹，之后不一致则拒绝连接；可在编辑主机时清除。
  - 断线后连同隧道一起重连；登录被拒、私钥无效或指纹不符时不重试。
- **会话管理**：多主机配置（支持粘贴 `IP:端口`、`用户名@主机:端口`）、进入后台自动暂停视频与释放按键、会话中屏幕常亮、隐私幕布、Mac 分辨率（横屏/竖屏 720p、竖屏 1080p，连接时按手机横竖屏自动选择）、锁定 Mac。

## 构建与安装

```bash
make ios                                   # 模拟器编译（无需开发者账号）
make ios-test                              # SSH 隧道测试：在本机启动临时 sshd，不改动系统设置
make ios-sim                               # 编译并在模拟器启动（IOS_SIM="iPhone 17 Pro"）
make ios-device TEAM=<团队ID> DEVICE=<UDID或名称>   # 签名并安装到真机
make ios-open                              # 在 Xcode 中打开
```

真机首次安装需在 iPhone「设置 → 通用 → VPN 与设备管理」中信任开发者证书，并开启「开发者模式」。如需修改包名，编辑 `MacMiniRemote.xcodeproj` 中的 `PRODUCT_BUNDLE_IDENTIFIER`（默认 `com.example.macminiremote.ios`）。

首次连接时 iOS 会请求 **本地网络** 权限，必须允许，否则无法连接局域网内的 Mac。

### 准备 SSH

1. 在 Mac「系统设置 → 通用 → 共享」中开启「远程登录」。
2. 在主机编辑页选择「SSH」，点「生成新密钥」，保存主机。
3. 用另一条「局域网直连」的主机配置连接同一台 Mac，公钥会自动发送。点 Mac 菜单栏的「待授权」，核对指纹后批准（公钥追加到运行服务的用户的 `~/.ssh/authorized_keys`）。

无法直连时，在主机编辑页点「复制授权命令」或「分享授权命令」发到 Mac，以要登录的用户在「终端」中执行。

也可以导入已有密钥：

1. 在 Mac 上生成并授权：`ssh-keygen -t ed25519 -f ~/.ssh/mac_remote`，再执行 `cat ~/.ssh/mac_remote.pub >> ~/.ssh/authorized_keys`。
2. 把私钥 `mac_remote`（不是 `.pub`）用隔空投送存到手机「文件」，在主机编辑页导入，然后删掉手机上的文件。

## 工程结构

```
ios-app/
├── MacMiniRemote.xcodeproj    # Xcode 16+ 同步文件夹工程（新增文件放入 MacMiniRemote/ 即自动加入编译）
├── Config/Info.plist          # 仅含 UIBackgroundModes 等无法用 INFOPLIST_KEY_* 表达的键
├── SSHTunnelKit/              # 本地 Swift 包：SSH 登录、端口转发与密钥生成，附测试
└── MacMiniRemote/
    ├── App/      # 入口、AppViewModel（会话生命周期、重连、前后台）
    ├── Core/     # Protocol / RemoteClient / ImaAdpcmCodec（与 mac-client 同源）、ReconnectScheduler、SSH 密钥存储与授权命令、偏好与预设
    ├── Video/    # H264StreamRenderer（与 mac-client 同源）、VideoRendererHub、RemoteViewportView（手势/ROI）
    ├── Input/    # HID 键码映射、键盘转发、软键盘输入视图、语音键状态机
    ├── Audio/    # AVAudioSession + AVAudioEngine 双向语音
    └── UI/       # 主机列表、会话界面、快捷键栏、文本输入栏、设置、Theme（统一尺寸与颜色）
```

`Core/Protocol.swift`、`Core/RemoteClient.swift`、`Core/ImaAdpcmCodec.swift`、`Video/H264StreamRenderer.swift` 复制自 `mac-client`，修改线协议时两端需同步。iOS 版 `RemoteClient` 额外增加了 `waiting` 状态、连接超时与本地网络权限错误提示。

`SSHTunnelKit` 通过符号链接编译 `pad-app` 的 `ssh_tunnel.cpp`、`ssh_identity.c`、libssh2 和 mbedTLS，两端共用一份实现。libssh2 的 mbedTLS 后端单独只能用 PEM 格式的 RSA 私钥登录，其余类型由 `ssh_identity.c` 补齐（Ed25519 签名在 iOS 上用 CryptoKit，在 Pad 上用系统的 `libohcrypto`）。

## 已知限制

- ⌘Tab、⌘Space、⌘H 等组合被 iOS 系统占用，外接键盘无法透传，请使用快捷键栏发送。
- 软键盘直输模式不支持中文组字，中文请用文本输入栏。
- SSH 只支持私钥登录，不支持密码、跳板机和硬件密钥（`sk-*`）。macOS 的 `ssh-keygen -t ecdsa -m PEM` 生成的私钥无法读取，请用默认格式。

## 待真机验证

以下行为模拟器或假服务端无法覆盖：

- [ ] 与真实 `mac-server` 联调：自动帧率升降、放大后的清晰度、静止画面下的关键帧恢复
- [ ] 语音键配合 Mac 语音输入，开头和结尾是否丢字；AirPods 切换
- [ ] 三指手势（未做自动化测试）是否与 iPadOS 系统手势冲突
- [ ] iPad 外接鼠标 / 触控板的移动、右键、中键、拖拽和滚动方向
- [ ] 未接外接键盘时，打开「更多」菜单不应弹出软键盘；接上键盘后按键能直接传给 Mac
- [ ] 经公网 / 蜂窝网络用 SSH 连接真实 `mac-server`：延迟、画面流畅度、长时间稳定性，以及从「文件」导入私钥
- [ ] Wi-Fi 与蜂窝切换、锁屏后回到前台能否恢复
