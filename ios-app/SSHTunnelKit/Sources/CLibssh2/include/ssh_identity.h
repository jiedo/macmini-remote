#ifndef SSH_IDENTITY_H
#define SSH_IDENTITY_H

#include "libssh2.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Signs `message` with an Ed25519 seed; returns 0 on success. */
typedef int (*ed25519_sign_fn)(const unsigned char seed[32], const unsigned char *message, size_t message_len,
                               unsigned char signature[64]);

/* A parsed private key. libssh2's mbedTLS backend alone only logs in with RSA keys in PEM form: it has no
   Ed25519, cannot derive ECDSA public keys and does not read RSA from the OpenSSH container. */
typedef struct ssh_identity ssh_identity;

/* `key` must be NUL-terminated. Returns NULL for a damaged key or a wrong passphrase. */
ssh_identity *ssh_identity_load(LIBSSH2_SESSION *session, const char *key, const char *passphrase,
                                ed25519_sign_fn sign);
void ssh_identity_free(ssh_identity *identity);

/* Non-blocking public key login; same return values as libssh2_userauth_publickey. */
int ssh_identity_userauth(LIBSSH2_SESSION *session, const char *user, ssh_identity *identity);

#ifdef __cplusplus
}
#endif

#endif
