import Foundation

/// Turns the tunnel's diagnostic text into something the user can act on.
enum SSHErrorText {
    /// The login worked but the Mac did not open the service port.
    static func describeForwardFailure(_ reason: String, servicePort: Int) -> String {
        if reason.contains("prohibited") {
            return "Mac 的 SSH 服务禁止端口转发：请在 sshd 配置中允许 AllowTcpForwarding"
        }
        return "SSH 已连接，但 Mac 的 \(servicePort) 端口没有响应：请确认 MacMiniRemote 服务已启动、端口正确"
    }

    static func describe(_ reason: String) -> String {
        if reason.contains("主机指纹不匹配") {
            return "Mac 的 SSH 主机密钥与首次连接时不同，已停止连接。如果你重装过系统或更换了 Mac，请编辑主机并清除已信任的指纹；否则可能有人冒充。（\(reason)）"
        }
        // -48 and -16 also mean the key cannot be read. -18 and -19: the server turned it down.
        if reason.contains("无法读取 SSH 私钥") || reason.contains("rc=-48") || reason.contains("rc=-16") {
            return "无法读取 SSH 私钥：口令错误、文件损坏或格式不受支持（推荐用 ssh-keygen -t ed25519 生成）"
        }
        if reason.contains("认证失败"), reason.contains("rc=-18") || reason.contains("rc=-19") {
            return "Mac 拒绝了 SSH 登录：请确认用户名，并把对应公钥加入该用户的 ~/.ssh/authorized_keys"
        }
        if reason.contains("Connection refused") {
            return "SSH 连接被拒绝：请在 Mac「系统设置 → 通用 → 共享」中开启「远程登录」，并检查 SSH 端口"
        }
        if reason.contains("No route to host") {
            return "无法访问 SSH 主机：请检查网络；连接局域网地址时，需在 设置 → 隐私与安全性 → 本地网络 中允许 Mac Remote"
        }
        return reason
    }
}
