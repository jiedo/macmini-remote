#include "ssh_tunnel.h"
#include "mbedtls/base64.h"

#include <algorithm>
#include <arpa/inet.h>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdexcept>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>
#include <utility>

namespace macmini::ssh {
namespace {
constexpr int kConnectTimeoutMs = 10000;
constexpr int kLibssh2OperationTimeoutMs = 20000;
constexpr int kSocketWaitMs = 50;
constexpr int kConnectPollSliceMs = 100;
constexpr size_t kChunkBufferSize = 32 * 1024;
constexpr size_t kForwardBufferLimit = 2 * 1024 * 1024;
constexpr size_t kMaxForwardConnections = 8;

// A failure that retrying with the same profile cannot fix (bad key, rejected login, fingerprint mismatch).
class PermanentError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

std::once_flag g_libssh2InitOnce;

void EnsureLibssh2Initialized() {
    std::call_once(g_libssh2InitOnce, []() {
        libssh2_init(0);
    });
}

std::string TrimWhitespace(const std::string& value) {
    size_t start = 0;
    while (start < value.size() && std::isspace(static_cast<unsigned char>(value[start])) != 0) {
        start++;
    }
    size_t end = value.size();
    while (end > start && std::isspace(static_cast<unsigned char>(value[end - 1])) != 0) {
        end--;
    }
    return value.substr(start, end - start);
}

std::string DecodeBase64(const std::string& input) {
    static constexpr unsigned char kInvalid = 255;
    unsigned char table[256];
    std::fill(std::begin(table), std::end(table), kInvalid);
    for (int i = 0; i < 26; i++) {
        table[static_cast<unsigned char>('A' + i)] = static_cast<unsigned char>(i);
        table[static_cast<unsigned char>('a' + i)] = static_cast<unsigned char>(26 + i);
    }
    for (int i = 0; i < 10; i++) {
        table[static_cast<unsigned char>('0' + i)] = static_cast<unsigned char>(52 + i);
    }
    table[static_cast<unsigned char>('+')] = 62;
    table[static_cast<unsigned char>('/')] = 63;
    table[static_cast<unsigned char>('-')] = 62;
    table[static_cast<unsigned char>('_')] = 63;

    std::string compact;
    compact.reserve(input.size());
    const size_t comma = input.find(',');
    const size_t offset = comma == std::string::npos ? 0 : comma + 1;
    for (size_t i = offset; i < input.size(); i++) {
        const unsigned char c = static_cast<unsigned char>(input[i]);
        if (std::isspace(c) == 0) {
            compact.push_back(static_cast<char>(c));
        }
    }

    std::string output;
    output.reserve((compact.size() * 3) / 4);
    unsigned int value = 0;
    int bits = -8;
    for (char ch : compact) {
        if (ch == '=') {
            break;
        }
        const unsigned char decoded = table[static_cast<unsigned char>(ch)];
        if (decoded == kInvalid) {
            throw PermanentError("SSH 私钥格式无效（需要 PEM 原文或 Base64 编码）");
        }
        value = (value << 6) + decoded;
        bits += 6;
        if (bits >= 0) {
            output.push_back(static_cast<char>((value >> bits) & 0xFF));
            bits -= 8;
        }
    }
    if (output.empty()) {
        throw PermanentError("SSH 私钥解码后为空");
    }
    return output;
}

std::string DecodePrivateKey(const std::string& rawValue) {
    const std::string trimmed = TrimWhitespace(rawValue);
    if (trimmed.find("-----BEGIN") != std::string::npos) {
        return trimmed + "\n";
    }
    return DecodeBase64(trimmed);
}

std::string HostFingerprint(LIBSSH2_SESSION* session) {
    const char* hash = libssh2_hostkey_hash(session, LIBSSH2_HOSTKEY_HASH_SHA256);
    unsigned char encoded[48];
    size_t length = 0;
    if (hash == nullptr || mbedtls_base64_encode(
            encoded, sizeof(encoded), &length,
            reinterpret_cast<const unsigned char*>(hash), 32) != 0) {
        throw std::runtime_error("无法获取 SSH 主机指纹");
    }
    std::string digest(reinterpret_cast<const char*>(encoded), length);
    return "SHA256:" + digest.substr(0, digest.find('='));
}

std::string Libssh2LastError(LIBSSH2_SESSION* session, const std::string& prefix, int rc) {
    char* message = nullptr;
    int length = 0;
    int lastErrno = rc;
    if (session != nullptr) {
        lastErrno = libssh2_session_last_errno(session);
        libssh2_session_last_error(session, &message, &length, 0);
    }
    std::string result = prefix + " (rc=" + std::to_string(rc) + ", last=" + std::to_string(lastErrno) + ")";
    if (message != nullptr && length > 0) {
        return result + ": " + std::string(message, static_cast<size_t>(length));
    }
    return result;
}

bool IsTransportError(int rc) {
    switch (rc) {
        case LIBSSH2_ERROR_SOCKET_NONE:
        case LIBSSH2_ERROR_SOCKET_SEND:
        case LIBSSH2_ERROR_SOCKET_RECV:
        case LIBSSH2_ERROR_SOCKET_DISCONNECT:
        case LIBSSH2_ERROR_SOCKET_TIMEOUT:
        case LIBSSH2_ERROR_BAD_SOCKET:
        case LIBSSH2_ERROR_TIMEOUT:
        case LIBSSH2_ERROR_EAGAIN:
            return true;
        default:
            return false;
    }
}

bool IsLibssh2Waitable(int rc) {
    return rc == LIBSSH2_ERROR_EAGAIN || rc == LIBSSH2_ERROR_SOCKET_NONE;
}
} // namespace

SshTunnelSession::~SshTunnelSession() {
    Stop();
}

void SshTunnelSession::Start(const SshTunnelProfile& profile) {
    Stop();
    ClearEvents();
    stopRequested_ = false;
    onEvent_ = profile.onEvent;
    PushState("connecting");
    worker_ = std::thread([this, profile]() {
        Run(profile);
    });
}

void SshTunnelSession::Stop() {
    stopRequested_ = true;
    // Only the worker closes the descriptor: it may still be using the number, which could be reused.
    ShutdownSocket();
    if (worker_.joinable() && worker_.get_id() != std::this_thread::get_id()) {
        worker_.join();
    }
}

std::vector<SshTunnelEvent> SshTunnelSession::DrainEvents() {
    std::vector<SshTunnelEvent> events;
    std::lock_guard<std::mutex> lock(eventMutex_);
    while (!events_.empty()) {
        events.push_back(events_.front());
        events_.pop();
    }
    return events;
}

void SshTunnelSession::Run(const SshTunnelProfile& profile) {
    EnsureLibssh2Initialized();
    LIBSSH2_SESSION* session = nullptr;
    int socketFd = -1;
    bool failed = false;

    try {
        ValidateProfile(profile);
        const std::string privateKey = DecodePrivateKey(profile.privateKey);

        socketFd = ConnectTcp(profile.host, profile.port, kConnectTimeoutMs);
        SetSocket(socketFd);

        session = libssh2_session_init();
        if (session == nullptr) {
            throw std::runtime_error("创建 SSH 会话失败");
        }
        libssh2_session_set_blocking(session, 0);

        LoopLibssh2(session, "SSH 握手", [&]() {
            return libssh2_session_handshake(session, socketFd);
        });

        const std::string fingerprint = HostFingerprint(session);
        if (!profile.expectedFingerprint.empty() && fingerprint != profile.expectedFingerprint) {
            throw PermanentError("SSH 主机指纹不匹配，服务端返回: " + fingerprint);
        }
        PushEvent({ "host-fingerprint", fingerprint, "" });

        const SshAuthenticator authenticator = profile.makeAuthenticator
            ? profile.makeAuthenticator(session, profile, privateKey) : nullptr;
        LoopLibssh2(session, "SSH 私钥认证", [&]() {
            if (authenticator) {
                return authenticator();
            }
            return libssh2_userauth_publickey_frommemory(
                session,
                profile.username.c_str(),
                profile.username.size(),
                nullptr,
                0,
                privateKey.c_str(),
                privateKey.size(),
                profile.passphrase.empty() ? nullptr : profile.passphrase.c_str());
        }, true);

        RunLocalForward(session, profile);
    } catch (const PermanentError& error) {
        failed = true;
        if (!stopRequested_) {
            PushError(error.what());
            PushState("rejected");
        }
    } catch (const std::exception& error) {
        failed = true;
        if (!stopRequested_) {
            PushError(error.what());
            PushState("failed");
        }
    }

    if (session != nullptr) {
        libssh2_session_disconnect(session, "client disconnect");
        libssh2_session_free(session);
    }
    CloseSocket();
    if (stopRequested_ || !failed) {
        PushState("disconnected");
    }
}

void SshTunnelSession::ValidateProfile(const SshTunnelProfile& profile) {
    if (TrimWhitespace(profile.host).empty()) {
        throw PermanentError("请输入外网 IP 或域名");
    }
    if (profile.port < 1 || profile.port > 65535) {
        throw PermanentError("SSH 端口无效");
    }
    if (TrimWhitespace(profile.username).empty()) {
        throw PermanentError("请输入 SSH 用户名");
    }
    if (TrimWhitespace(profile.privateKey).empty()) {
        throw PermanentError("请输入 SSH 私钥");
    }
    if (profile.remotePort < 1 || profile.remotePort > 65535) {
        throw PermanentError("远端服务端口无效");
    }
}

int SshTunnelSession::ConnectTcp(const std::string& host, int32_t port, int32_t timeoutMs) {
    addrinfo hints {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    addrinfo* addresses = nullptr;
    const std::string portString = std::to_string(port);
    const std::string trimmedHost = TrimWhitespace(host);
    const int gai = getaddrinfo(trimmedHost.c_str(), portString.c_str(), &hints, &addresses);
    if (gai != 0) {
        throw std::runtime_error("域名解析失败: " + std::string(gai_strerror(gai)));
    }

    int connectedFd = -1;
    std::string lastError = "无可用地址";
    for (addrinfo* current = addresses; current != nullptr && !stopRequested_; current = current->ai_next) {
        int fd = socket(current->ai_family, current->ai_socktype, current->ai_protocol);
        if (fd < 0) {
            lastError = std::strerror(errno);
            continue;
        }
        ConfigureSocket(fd);
        int rc = connect(fd, current->ai_addr, current->ai_addrlen);
        if (rc == 0 || errno == EINPROGRESS) {
            int waitedMs = 0;
            while (!stopRequested_ && waitedMs < timeoutMs) {
                pollfd item {};
                item.fd = fd;
                item.events = POLLOUT;
                rc = poll(&item, 1, kConnectPollSliceMs);
                if (rc > 0) {
                    int socketError = 0;
                    socklen_t length = sizeof(socketError);
                    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 && socketError == 0) {
                        connectedFd = fd;
                        break;
                    }
                    lastError = std::strerror(socketError);
                    break;
                }
                if (rc < 0) {
                    lastError = std::strerror(errno);
                    break;
                }
                waitedMs += kConnectPollSliceMs;
            }
            if (connectedFd >= 0) {
                break;
            }
            if (stopRequested_) {
                lastError = "连接已取消";
            } else if (waitedMs >= timeoutMs) {
                lastError = "连接超时";
            }
        } else {
            lastError = std::strerror(errno);
        }
        close(fd);
    }
    freeaddrinfo(addresses);

    if (connectedFd < 0) {
        if (stopRequested_) {
            throw std::runtime_error("连接已取消");
        }
        throw std::runtime_error("SSH 连接失败: " + lastError);
    }
    return connectedFd;
}

void SshTunnelSession::ConfigureSocket(int fd) {
    const int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    const int enabled = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
#endif
}

void SshTunnelSession::LoopLibssh2(
    LIBSSH2_SESSION* session,
    const std::string& label,
    const std::function<int()>& operation,
    bool rejectionIsPermanent) {
    int rc = 0;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(kLibssh2OperationTimeoutMs);
    while (!stopRequested_) {
        rc = operation();
        if (!IsLibssh2Waitable(rc)) {
            break;
        }
        if (std::chrono::steady_clock::now() >= deadline) {
            throw std::runtime_error(label + "超时");
        }
        WaitSocket(session);
    }
    if (stopRequested_) {
        throw std::runtime_error(label + "已取消");
    }
    if (rc != 0) {
        const std::string message = Libssh2LastError(session, label + "失败", rc);
        if (rejectionIsPermanent && !IsTransportError(rc)) {
            throw PermanentError(message);
        }
        throw std::runtime_error(message);
    }
}

void SshTunnelSession::RunLocalForward(LIBSSH2_SESSION* session, const SshTunnelProfile& profile) {
    const int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) {
        throw std::runtime_error("无法创建本地转发监听 socket");
    }

    std::vector<ForwardConnection> connections;
    try {
        sockaddr_in address {};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = 0;
        socklen_t size = sizeof(address);
        if (bind(listener, reinterpret_cast<sockaddr*>(&address), size) != 0 ||
            listen(listener, 8) != 0 ||
            getsockname(listener, reinterpret_cast<sockaddr*>(&address), &size) != 0) {
            throw std::runtime_error("绑定本地转发端口失败: " + std::string(std::strerror(errno)));
        }

        const int flags = fcntl(listener, F_GETFL, 0);
        if (flags >= 0) {
            fcntl(listener, F_SETFL, flags | O_NONBLOCK);
        }

        PushEvent({ "local-port", std::to_string(ntohs(address.sin_port)), "" });
        PushState("connected");

        libssh2_keepalive_config(session, 0, 20);
        while (!stopRequested_) {
            const int keepalive = libssh2_keepalive_send(session, nullptr);
            if (keepalive != 0) {
                throw std::runtime_error(Libssh2LastError(session, "SSH 保活失败", keepalive));
            }

            const int localFd = accept(listener, nullptr, nullptr);
            if (localFd >= 0) {
                if (connections.size() >= kMaxForwardConnections) {
                    close(localFd);
                } else {
                    ConfigureSocket(localFd);
                    LIBSSH2_CHANNEL* channel = nullptr;
                    try {
                        LoopLibssh2(session, "SSH 本地端口转发", [&]() {
                            channel = libssh2_channel_direct_tcpip(session, "127.0.0.1", profile.remotePort);
                            return channel != nullptr ? 0 : libssh2_session_last_errno(session);
                        });
                    } catch (const std::exception& error) {
                        // Report first: closing makes the local client fail and look for the reason.
                        PushError(error.what());
                        close(localFd);
                        continue;
                    }
                    ForwardConnection connection;
                    connection.channel = channel;
                    connection.localFd = localFd;
                    connections.push_back(std::move(connection));
                }
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                throw std::runtime_error("本地监听异常: " + std::string(std::strerror(errno)));
            }

            PumpForwardConnections(session, connections);
            WaitSessionAndLocalSockets(session, connections, listener);
        }
    } catch (...) {
        CloseForwardConnections(connections);
        close(listener);
        throw;
    }

    CloseForwardConnections(connections);
    close(listener);
}

void SshTunnelSession::PumpForwardConnections(LIBSSH2_SESSION* session, std::vector<ForwardConnection>& connections) {
    for (ForwardConnection& connection : connections) {
        PumpForwardConnection(session, connection);
    }

    auto it = connections.begin();
    while (it != connections.end()) {
        if (ShouldCloseForwardConnection(*it)) {
            CloseForwardConnection(*it);
            it = connections.erase(it);
        } else {
            ++it;
        }
    }
}

void SshTunnelSession::PumpForwardConnection(LIBSSH2_SESSION* session, ForwardConnection& connection) {
    if (connection.closeRequested) {
        return;
    }

    ReadLocal(connection);
    ReadChannel(session, connection);
    WriteLocal(connection);
    WriteChannel(session, connection);
    SendChannelEof(session, connection);
}

void SshTunnelSession::ReadLocal(ForwardConnection& connection) {
    if (connection.localReadClosed || connection.localFd < 0 || connection.toChannel.size() >= kForwardBufferLimit) {
        return;
    }

    char buffer[kChunkBufferSize];
    while (connection.toChannel.size() < kForwardBufferLimit) {
        const ssize_t rc = recv(connection.localFd, buffer, sizeof(buffer), 0);
        if (rc > 0) {
            connection.toChannel.append(buffer, static_cast<size_t>(rc));
            continue;
        }
        if (rc == 0) {
            connection.localReadClosed = true;
            return;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            return;
        }
        connection.closeRequested = true;
        return;
    }
}

void SshTunnelSession::WriteLocal(ForwardConnection& connection) {
    if (connection.localWriteClosed || connection.localFd < 0) {
        return;
    }

    while (!connection.toLocal.empty()) {
        int flags = 0;
#ifdef MSG_NOSIGNAL
        flags = MSG_NOSIGNAL;
#endif
        const ssize_t rc = send(connection.localFd, connection.toLocal.data(), connection.toLocal.size(), flags);
        if (rc > 0) {
            connection.toLocal.erase(0, static_cast<size_t>(rc));
            continue;
        }
        if (rc == 0) {
            return;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            return;
        }
        connection.closeRequested = true;
        return;
    }

    if (connection.channelReadClosed) {
        shutdown(connection.localFd, SHUT_WR);
        connection.localWriteClosed = true;
    }
}

void SshTunnelSession::ReadChannel(LIBSSH2_SESSION* session, ForwardConnection& connection) {
    if (connection.channelReadClosed || connection.channel == nullptr || connection.toLocal.size() >= kForwardBufferLimit) {
        return;
    }

    char buffer[kChunkBufferSize];
    while (connection.toLocal.size() < kForwardBufferLimit) {
        const ssize_t rc = libssh2_channel_read(connection.channel, buffer, sizeof(buffer));
        if (rc > 0) {
            connection.toLocal.append(buffer, static_cast<size_t>(rc));
            continue;
        }
        if (rc == LIBSSH2_ERROR_EAGAIN) {
            return;
        }
        if (rc == 0) {
            if (libssh2_channel_eof(connection.channel) != 0) {
                connection.channelReadClosed = true;
            }
            return;
        }
        PushError(Libssh2LastError(session, "SSH 隧道读取失败", static_cast<int>(rc)));
        connection.closeRequested = true;
        return;
    }
}

void SshTunnelSession::WriteChannel(LIBSSH2_SESSION* session, ForwardConnection& connection) {
    if (connection.channel == nullptr || connection.toChannel.empty()) {
        return;
    }

    while (!connection.toChannel.empty()) {
        const ssize_t rc = libssh2_channel_write(
            connection.channel, connection.toChannel.data(), connection.toChannel.size());
        if (rc > 0) {
            connection.toChannel.erase(0, static_cast<size_t>(rc));
            continue;
        }
        if (rc == LIBSSH2_ERROR_EAGAIN) {
            return;
        }
        PushError(Libssh2LastError(session, "SSH 隧道写入失败", static_cast<int>(rc)));
        connection.closeRequested = true;
        return;
    }
}

void SshTunnelSession::SendChannelEof(LIBSSH2_SESSION* session, ForwardConnection& connection) {
    if (!connection.localReadClosed || connection.sentChannelEof ||
        !connection.toChannel.empty() || connection.channel == nullptr) {
        return;
    }
    const int rc = libssh2_channel_send_eof(connection.channel);
    if (rc == 0) {
        connection.sentChannelEof = true;
        return;
    }
    if (rc != LIBSSH2_ERROR_EAGAIN) {
        PushError(Libssh2LastError(session, "SSH 隧道 EOF 失败", rc));
        connection.closeRequested = true;
    }
}

void SshTunnelSession::CloseForwardConnection(ForwardConnection& connection) {
    if (connection.localFd >= 0) {
        shutdown(connection.localFd, SHUT_RDWR);
        close(connection.localFd);
        connection.localFd = -1;
    }
    if (connection.channel != nullptr) {
        libssh2_channel_close(connection.channel);
        libssh2_channel_free(connection.channel);
        connection.channel = nullptr;
    }
    connection.toChannel.clear();
    connection.toLocal.clear();
}

void SshTunnelSession::CloseForwardConnections(std::vector<ForwardConnection>& connections) {
    for (ForwardConnection& connection : connections) {
        CloseForwardConnection(connection);
    }
    connections.clear();
}

bool SshTunnelSession::ShouldCloseForwardConnection(const ForwardConnection& connection) const {
    if (connection.closeRequested) {
        return true;
    }
    return connection.localReadClosed && connection.channelReadClosed &&
        connection.toChannel.empty() && connection.toLocal.empty();
}

void SshTunnelSession::WaitSessionAndLocalSockets(
    LIBSSH2_SESSION* session,
    const std::vector<ForwardConnection>& connections,
    int localListener) {
    std::vector<pollfd> items;

    int sshFd = SocketFd();
    if (sshFd >= 0) {
        pollfd item {};
        item.fd = sshFd;
        item.events = 0;
        const int directions = libssh2_session_block_directions(session);
        if ((directions & LIBSSH2_SESSION_BLOCK_INBOUND) != 0) {
            item.events |= POLLIN;
        }
        if ((directions & LIBSSH2_SESSION_BLOCK_OUTBOUND) != 0) {
            item.events |= POLLOUT;
        }
        if (item.events == 0) {
            item.events = POLLIN;
        }
        items.push_back(item);
    }

    if (localListener >= 0) {
        items.push_back({ localListener, POLLIN, 0 });
    }

    for (const ForwardConnection& connection : connections) {
        if (connection.localFd < 0) {
            continue;
        }
        pollfd item {};
        item.fd = connection.localFd;
        item.events = 0;
        if (!connection.localReadClosed && connection.toChannel.size() < kForwardBufferLimit) {
            item.events |= POLLIN;
        }
        if (!connection.localWriteClosed && !connection.toLocal.empty()) {
            item.events |= POLLOUT;
        }
        if (item.events != 0) {
            items.push_back(item);
        }
    }

    if (items.empty()) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
        return;
    }

    const int result = poll(items.data(), items.size(), kSocketWaitMs);
    if (result > 0 && sshFd >= 0 && !stopRequested_) {
        const short events = items.front().revents;
        char byte = 0;
        if ((events & (POLLERR | POLLHUP | POLLNVAL)) != 0 ||
            ((events & POLLIN) != 0 && recv(sshFd, &byte, 1, MSG_PEEK) == 0)) {
            throw std::runtime_error("SSH 网络连接已断开");
        }
    }
}

void SshTunnelSession::WaitSocket(LIBSSH2_SESSION* session) {
    int fd = SocketFd();
    if (fd < 0) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
        return;
    }
    pollfd item {};
    item.fd = fd;
    item.events = 0;
    const int directions = libssh2_session_block_directions(session);
    if ((directions & LIBSSH2_SESSION_BLOCK_INBOUND) != 0) {
        item.events |= POLLIN;
    }
    if ((directions & LIBSSH2_SESSION_BLOCK_OUTBOUND) != 0) {
        item.events |= POLLOUT;
    }
    if (item.events == 0) {
        item.events = POLLIN | POLLOUT;
    }
    poll(&item, 1, kSocketWaitMs);
}

int SshTunnelSession::SocketFd() {
    std::lock_guard<std::mutex> lock(socketMutex_);
    return socketFd_;
}

void SshTunnelSession::SetSocket(int fd) {
    std::lock_guard<std::mutex> lock(socketMutex_);
    socketFd_ = fd;
}

void SshTunnelSession::ShutdownSocket() {
    std::lock_guard<std::mutex> lock(socketMutex_);
    if (socketFd_ >= 0) {
        shutdown(socketFd_, SHUT_RDWR);
    }
}

void SshTunnelSession::CloseSocket() {
    int fd = -1;
    {
        std::lock_guard<std::mutex> lock(socketMutex_);
        fd = socketFd_;
        socketFd_ = -1;
    }
    if (fd >= 0) {
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }
}

void SshTunnelSession::ClearEvents() {
    std::lock_guard<std::mutex> lock(eventMutex_);
    std::queue<SshTunnelEvent> empty;
    events_.swap(empty);
}

void SshTunnelSession::PushError(const std::string& message) {
    PushEvent({ "error", message, "" });
}

void SshTunnelSession::PushState(const std::string& state) {
    PushEvent({ "state", "", state });
}

void SshTunnelSession::PushEvent(const SshTunnelEvent& event) {
    if (onEvent_) {
        onEvent_(event);
        return;
    }
    std::lock_guard<std::mutex> lock(eventMutex_);
    events_.push(event);
}

} // namespace macmini::ssh
