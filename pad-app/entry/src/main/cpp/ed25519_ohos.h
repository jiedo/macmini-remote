#pragma once

#include "ssh_key.h"

#include <cstddef>

namespace macmini::ssh {

// Ed25519 from the system crypto library, which mbedTLS lacks.
bool GenerateEd25519(Ed25519Bytes& seed, Ed25519Bytes& publicKey);

// Matches ed25519_sign_fn; returns 0 on success.
int SignEd25519(const unsigned char seed[32], const unsigned char* message, size_t messageLength,
                unsigned char signature[64]);

} // namespace macmini::ssh
