#pragma once

#include "libssh2.h"

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <vector>

namespace macmini::ssh {

constexpr int32_t kDefaultSshPort = 22;
constexpr int32_t kDefaultRemotePort = 8765;

struct SshTunnelEvent {
    std::string type;
    std::string message;
    std::string state;
};

struct SshTunnelProfile;
// Non-blocking login step, polled until it returns something other than EAGAIN.
using SshAuthenticator = std::function<int()>;

struct SshTunnelProfile {
    std::string host;
    int32_t port = kDefaultSshPort;
    std::string username;
    std::string privateKey;
    std::string passphrase;
    int32_t remotePort = kDefaultRemotePort;
    std::string expectedFingerprint;
    // Optional: handles key types libssh2's mbedTLS backend cannot; an empty result falls back to libssh2.
    std::function<SshAuthenticator(LIBSSH2_SESSION*, const SshTunnelProfile&, const std::string& key)> makeAuthenticator;
    // Optional: receives events on the tunnel thread instead of queueing them for DrainEvents().
    std::function<void(const SshTunnelEvent&)> onEvent;
};

class SshTunnelSession {
public:
    SshTunnelSession() = default;
    ~SshTunnelSession();

    SshTunnelSession(const SshTunnelSession&) = delete;
    SshTunnelSession& operator=(const SshTunnelSession&) = delete;

    void Start(const SshTunnelProfile& profile);
    void Stop();
    std::vector<SshTunnelEvent> DrainEvents();

private:
    struct ForwardConnection {
        LIBSSH2_CHANNEL* channel = nullptr;
        int localFd = -1;
        std::string toChannel;
        std::string toLocal;
        bool localReadClosed = false;
        bool localWriteClosed = false;
        bool channelReadClosed = false;
        bool sentChannelEof = false;
        bool closeRequested = false;
    };

    void Run(const SshTunnelProfile& profile);
    void ValidateProfile(const SshTunnelProfile& profile);
    int ConnectTcp(const std::string& host, int32_t port, int32_t timeoutMs);
    void ConfigureSocket(int fd);
    void LoopLibssh2(
        LIBSSH2_SESSION* session,
        const std::string& label,
        const std::function<int()>& operation,
        bool rejectionIsPermanent = false);
    void RunLocalForward(LIBSSH2_SESSION* session, const SshTunnelProfile& profile);
    void PumpForwardConnections(LIBSSH2_SESSION* session, std::vector<ForwardConnection>& connections);
    void PumpForwardConnection(LIBSSH2_SESSION* session, ForwardConnection& connection);
    void ReadLocal(ForwardConnection& connection);
    void WriteLocal(ForwardConnection& connection);
    void ReadChannel(LIBSSH2_SESSION* session, ForwardConnection& connection);
    void WriteChannel(LIBSSH2_SESSION* session, ForwardConnection& connection);
    void SendChannelEof(LIBSSH2_SESSION* session, ForwardConnection& connection);
    void CloseForwardConnection(ForwardConnection& connection);
    void CloseForwardConnections(std::vector<ForwardConnection>& connections);
    bool ShouldCloseForwardConnection(const ForwardConnection& connection) const;
    void WaitSessionAndLocalSockets(
        LIBSSH2_SESSION* session,
        const std::vector<ForwardConnection>& connections,
        int localListener);
    void WaitSocket(LIBSSH2_SESSION* session);

    int SocketFd();
    void SetSocket(int fd);
    void ShutdownSocket();
    void CloseSocket();
    void ClearEvents();
    void PushError(const std::string& message);
    void PushState(const std::string& state);
    void PushEvent(const SshTunnelEvent& event);

    std::atomic_bool stopRequested_ { false };
    std::thread worker_;
    std::mutex socketMutex_;
    int socketFd_ = -1;
    std::mutex eventMutex_;
    std::queue<SshTunnelEvent> events_;
    std::function<void(const SshTunnelEvent&)> onEvent_;
};

} // namespace macmini::ssh
