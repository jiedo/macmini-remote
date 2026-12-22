#include "ssh_tunnel_bridge.h"

#include "ssh_identity.h"
#include "ssh_tunnel.h"

#include <memory>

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
    profile.makeAuthenticator = [sign](LIBSSH2_SESSION* session, const SshTunnelProfile& p, const std::string& key)
        -> macmini::ssh::SshAuthenticator {
        const char* passphrase = p.passphrase.empty() ? nullptr : p.passphrase.c_str();
        const std::shared_ptr<ssh_identity> identity(
            ssh_identity_load(session, key.c_str(), passphrase, sign), ssh_identity_free);
        if (!identity) {
            return []() { return LIBSSH2_ERROR_KEYFILE_AUTH_FAILED; };
        }
        return [session, identity, user = p.username]() {
            return ssh_identity_userauth(session, user.c_str(), identity.get());
        };
    };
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
