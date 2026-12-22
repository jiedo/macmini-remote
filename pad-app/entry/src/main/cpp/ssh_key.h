#pragma once

#include <array>
#include <cstdint>
#include <string>

namespace macmini::ssh {

using Ed25519Bytes = std::array<unsigned char, 32>;

// Builds an unencrypted OpenSSH private key file. `check` is any random value.
std::string EncodeOpenSshEd25519(
    const Ed25519Bytes& seed, const Ed25519Bytes& publicKey, uint32_t check, const std::string& comment);

// Returns "type base64" for an authorized_keys line. OpenSSH files keep the public key in clear text, so no
// passphrase is needed. Returns an empty string for PEM formats and damaged files.
std::string PublicKeyOfOpenSsh(const std::string& privateKey);

// Same text as `ssh-keygen -l`; takes the result of PublicKeyOfOpenSsh. Returns an empty string for other input.
std::string FingerprintOfPublicKey(const std::string& publicKey);

} // namespace macmini::ssh
