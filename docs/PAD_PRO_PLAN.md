# Pad 端专业化改造计划

供新对话接手使用。行号以写入时的代码为准，动手前先核对。

## 已确认的方向（不要再提议）

- 优先级：界面与操作的便捷性、专业性。
- **不做**：安全加固（后续完全走 SSH 通道）、Pad 本地文本输入框（中文靠 Mac 端语音输入）、剪贴板同步。
- 默认 4fps 是为省流量特意选的（`6510bbc`），空闲时应保留，只在操作时升帧。
- 不新增 v1.x 兼容逻辑，其余约束见 `AGENTS.md`。

## 第一批：操作层（代码已完成，待真机验证）

内容：浮窗操作条、语音键（Fn + 麦克风）、触控手势、震动、设置持久化。行为说明见 [IMMERSIVE_KVM_UI.md](IMMERSIVE_KVM_UI.md) 2.3、2.4。

已验证：`make a` 通过；用桩对象模拟了手势和语音状态机的事件序列（临时脚本，未入库）。
未验证：任何真机行为。`make i` 安装后检查：

- [ ] 语音键：首次授权后需再按一次；开头、结尾是否丢字（尾音延迟 `TAIL_RELEASE_MS` = 220ms）；轻点锁定（300ms 内）是否顺手
- [ ] 按住语音键或退格键时手指漂移，浮窗不会被拖走，也不会中断
- [ ] 三指左右滑 / 上滑是否与鸿蒙系统手势冲突；冲突则去掉或改手势
- [ ] 长按 420ms 拖拽：选文字、拖窗口；松开为右键；圆环位置正确
- [ ] 双指轻点右键，与双指滚动、捏合不互相误触
- [ ] 外接鼠标左键拖拽和滚轮没有回归（鸿蒙会把滚轮合成为单指触摸）
- [ ] 竖屏 / 横屏浮窗与「更多」面板的位置、图标；拖动后重启位置仍在；拖回停靠点吸附
- [ ] 重启后滚轮方向、键位、远程光标、局部高清、画质仍保留
- [ ] 设备是否有马达（震动失败会静默忽略）

先按真机反馈调整，再开始第二批。

## 第二批：连接与流畅度

按顺序做；**丢帧恢复必须先于自适应帧率**，否则提帧后更容易花屏。

### 2.1 丢帧恢复（`mac-server` + `h264_decoder.cpp`）
- 静止画面停在旧帧：`RemoteServer.sendH264Frame` / `sendH264RoiFrame` 拥塞丢帧后只调用 `requestKeyFrame()`，而它只标记“下一帧为 IDR”；屏幕静止时 ScreenCaptureKit 不再出帧，就永远补不上。客户端 `request_keyframe` 有同样问题。
  - 做法：`DisplayCaptureSession` 保留最后一个 `CVPixelBuffer` 及其 ROI 元数据，收到关键帧请求且短时间内没有新帧时，用它重新编码一帧 IDR；拥塞恢复后同样触发。注意重编码的 PTS 必须递增，并遵守 `isReconfiguring` / `videoPaused`。
- 解码队列静默丢帧：`DecodeFrame` 在 `pendingFrames_.size() >= 4` 时直接丢最老的帧却仍返回 true；`DrainQueueLocked` 在输入缓冲不足时也静默丢弃。
  - 做法：丢帧后清空队列并进入“等待 IDR”状态，拒绝 P 帧并返回 false，让 ArkTS 现有逻辑请求关键帧；对关键帧请求限频，避免每个 P 帧都发一次。
- 解码器竞态（推断，未复现）：`OnNewOutputBuffer` 释放锁后仍使用 `codec`，此时另一线程可能正在 Stop / Destroy。先查 OH_VideoDecoder 文档确认 Stop 是否等待回调返回，再定方案，避免持锁 Stop 造成死锁。

### 2.2 SSH 自动连接与重连（`Index.ets`、`RemoteClient.ets`、`SshTunnelService.ets`、`ssh_tunnel.cpp`）
- 持久化 `connectionMode`，启动后用上次的 SSH 配置自动连接；用户手动断开后不自动重连。
- 断线后指数退避重连（建议 1s 起、上限 15s），回到前台时立即重试。认证失败、指纹不匹配、版本不兼容不重试。
- 重连期间保留最后一帧并显示“重连中”。现状：`isConnected` 为 false 时画布整块切到首页，XComponent 被销毁，需要把“会话存在”和“已连接”拆开。
- Pad 发送 `ping`（服务端已支持 `ping` / `pong`，mac-client 为 4 秒一次），超时未收到 `pong` 视为断线。`RemoteClient.handleText` 目前不处理 `pong`。
- `libssh2_keepalive_config(session, 0, 20)` 不要求回复，无法发现假死链路；以应用层心跳为准。
- 进入后台时停止视频流，回前台恢复；连接期间保持屏幕常亮（`setWindowKeepScreenOn`），断开后取消。

### 2.3 自适应帧率（`mac-server` 为主）
- 收到键鼠、滚动等输入时升到 30fps，停手约 1 秒后回落到用户设置的帧率。
- 升降帧只改 `minInterval`、`minimumFrameInterval` 和编码器帧率，不要走会触发 `requestKeyFrame()` 的完整重配路径，否则每次操作都会多发一个大 IDR。
- 该行为需要开关：用户手动选定帧率时不升帧，或提供“自动”档。走 SSH / 4G 时关注码率变化。
- 服务端 `NWParameters.tcp` 未开 `noDelay`，改用 `NWProtocolTCP.Options` 并设 `noDelay = true`。
- `ScreenInputController.handleScreenMouse` 的 Move 节流没有补发末点，悬停位置可能停偏，补一个尾沿发送。

验收：断网 10 秒能自动恢复；弱网下不花屏、不停在旧画面；局域网操作时明显跟手，静止时仍为零流量。改协议或共享文件时同步 `mac-client` 与 `ios-app`。

## 第三批：设置面板与视觉统一

- 分为连接、显示、操作、语音四页；去掉重复的屏幕模式（现在「连接」和「分辨率」页各有一份）。
- “XX: 开”按钮改为标准开关，互斥项改为分段选择，触控高度至少 44vp。
- 画质只留“省流 / 自动 / 清晰”，宽度、帧率、质量收进“高级”；避免 ROI、PTT、BlackHole 等术语直接面向用户。
- 抽出统一的颜色、字号、圆角、动效常量，替换各组件里的硬编码值。
- 顺带拆分 `Index.ets`（约 2400 行），合并重复的 preferences 写入代码（已有 `savePref`）。

## 其他待定

- `pad-app/build-profile.json5` 已被 Git 跟踪且含签名密码字段，与 `AGENTS.md` 的规定冲突；是否移出版本库由用户决定。
- 收包、拷贝和送解码仍在 UI 线程；第二批完成后先实测，确有掉帧再处理。
