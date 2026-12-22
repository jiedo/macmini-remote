#include "ssh_tunnel_bridge.h"

#include "ssh_tunnel.h"

using macmini::ssh::SshTunnelEvent;
using macmini::ssh::SshTunnelProfile;
using macmini::ssh::SshTunnelSession;

struct SshTunnelHandle {
    SshTunnelSession session;
};

SshTunnelHandle* ssh_tunnel_start(
    const SshTunnelConfig* config, SshEd25519Sign sign, SshTunnelEventHandler handler, void* context) {
    SshTunnelProfile profile;
    profile.host = config->host;
    profile.port = config->port;
    profile.username = config->username;
    profile.privateKey = config->private_key;
    profile.passphrase = config->passphrase;
    profile.remotePort = config->remote_port;
    profile.expectedFingerprint = config->expected_fingerprint;
    profile.signEd25519 = sign;
    profile.onEvent = [handler, context](const SshTunnelEvent& event) {
        handler(context, event.type.c_str(), (event.type == "state" ? event.state : event.message).c_str());
    };
    auto* handle = new SshTunnelHandle();
    handle->session.Start(profile);
    return handle;
}

void ssh_tunnel_destroy(SshTunnelHandle* handle) {
    delete handle;
}
