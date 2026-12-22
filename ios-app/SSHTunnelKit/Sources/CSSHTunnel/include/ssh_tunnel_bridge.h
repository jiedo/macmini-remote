#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SshTunnelHandle SshTunnelHandle;

typedef struct {
    const char *host;
    int32_t port;
    const char *username;
    const char *private_key;
    const char *passphrase;
    int32_t remote_port;
    const char *expected_fingerprint; /* empty: accept and report whatever the host presents */
} SshTunnelConfig;

/* `type` is "local-port", "host-fingerprint", "error" or "state"; called on the tunnel thread. */
typedef void (*SshTunnelEventHandler)(void *context, const char *type, const char *value);
typedef int (*SshEd25519Sign)(const unsigned char seed[32], const unsigned char *message, size_t message_len,
                              unsigned char signature[64]);

/* Copies everything in `config` and starts connecting on its own thread. */
SshTunnelHandle *ssh_tunnel_start(const SshTunnelConfig *config, SshEd25519Sign sign, SshTunnelEventHandler handler,
                                  void *context);
/* Waits for the tunnel thread, which can take seconds during a DNS lookup. No events follow. */
void ssh_tunnel_destroy(SshTunnelHandle *handle);

#ifdef __cplusplus
}
#endif
