#include "ssh_key.h"

#include "mbedtls/base64.h"
#include "mbedtls/platform_util.h"
#include "mbedtls/sha256.h"

#include <algorithm>
#include <cctype>

namespace macmini::ssh {
namespace {
const std::string kMagic("openssh-key-v1\0", 15);
const std::string kHeader = "-----BEGIN OPENSSH PRIVATE KEY-----";
const std::string kFooter = "-----END OPENSSH PRIVATE KEY-----";
constexpr size_t kLineLength = 70;

std::string Uint32(uint32_t value) {
    return { static_cast<char>(value >> 24), static_cast<char>(value >> 16),
             static_cast<char>(value >> 8), static_cast<char>(value) };
}

std::string String(const std::string& data) {
    return Uint32(static_cast<uint32_t>(data.size())) + data;
}

std::string ToString(const Ed25519Bytes& bytes) {
    return std::string(bytes.begin(), bytes.end());
}

void Wipe(std::string& data) {
    mbedtls_platform_zeroize(data.data(), data.size());
}

std::string EncodeBase64(const std::string& data) {
    // The capacity includes the terminator mbedTLS writes.
    std::string output((data.size() + 2) / 3 * 4 + 1, '\0');
    size_t length = 0;
    mbedtls_base64_encode(reinterpret_cast<unsigned char*>(output.data()), output.size(), &length,
                          reinterpret_cast<const unsigned char*>(data.data()), data.size());
    output.resize(length);
    return output;
}

// Returns an empty string for invalid input.
std::string DecodeBase64(const std::string& text) {
    std::string output(text.size() / 4 * 3 + 3, '\0');
    size_t length = 0;
    if (mbedtls_base64_decode(reinterpret_cast<unsigned char*>(output.data()), output.size(), &length,
                              reinterpret_cast<const unsigned char*>(text.data()), text.size()) != 0) {
        return "";
    }
    output.resize(length);
    return output;
}

class Reader {
public:
    explicit Reader(const std::string& data) : data_(data) {}

    bool ReadUint32(uint32_t& value) {
        if (data_.size() - offset_ < 4) {
            return false;
        }
        value = 0;
        for (int i = 0; i < 4; i++) {
            value = (value << 8) | static_cast<unsigned char>(data_[offset_++]);
        }
        return true;
    }

    bool ReadString(std::string& value) {
        uint32_t length = 0;
        if (!ReadUint32(length) || length > data_.size() - offset_) {
            return false;
        }
        value = data_.substr(offset_, length);
        offset_ += length;
        return true;
    }

private:
    const std::string& data_;
    size_t offset_ = 0;
};
} // namespace

std::string EncodeOpenSshEd25519(
    const Ed25519Bytes& seed, const Ed25519Bytes& publicKey, uint32_t check, const std::string& comment) {
    const std::string type = "ssh-ed25519";
    const std::string point = ToString(publicKey);

    // Two equal check values let readers detect a wrong passphrase.
    std::string secret = Uint32(check) + Uint32(check);
    secret += String(type) + String(point) + String(ToString(seed) + point) + String(comment);
    for (char padding = 1; secret.size() % 8 != 0; padding++) {
        secret.push_back(padding);
    }

    std::string file = kMagic + String("none") + String("none") + String("");
    file += Uint32(1) + String(String(type) + String(point)) + String(secret);
    std::string body = EncodeBase64(file);

    std::string output = kHeader + "\n";
    for (size_t i = 0; i < body.size(); i += kLineLength) {
        output += body.substr(i, kLineLength) + "\n";
    }
    output += kFooter + "\n";
    Wipe(secret);
    Wipe(file);
    Wipe(body);
    return output;
}

std::string PublicKeyOfOpenSsh(const std::string& privateKey) {
    const size_t header = privateKey.find(kHeader);
    if (header == std::string::npos) {
        return "";
    }
    const size_t start = header + kHeader.size();
    const size_t end = privateKey.find(kFooter, start);
    if (end == std::string::npos) {
        return "";
    }
    std::string body = privateKey.substr(start, end - start);
    body.erase(std::remove_if(body.begin(), body.end(), [](unsigned char c) { return std::isspace(c) != 0; }),
               body.end());
    std::string file = DecodeBase64(body);

    std::string result;
    if (file.compare(0, kMagic.size(), kMagic) == 0) {
        const std::string content = file.substr(kMagic.size());
        Reader reader(content);
        std::string skipped;
        std::string blob;
        std::string type;
        uint32_t count = 0;
        // Cipher name, KDF name and KDF options come before the key count.
        const bool parsed = reader.ReadString(skipped) && reader.ReadString(skipped) && reader.ReadString(skipped) &&
            reader.ReadUint32(count) && count == 1 && reader.ReadString(blob) && Reader(blob).ReadString(type);
        // The type ends up in a shell command, so accept only the characters real names use.
        const bool safeType = !type.empty() && std::all_of(type.begin(), type.end(), [](char c) {
            return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '@';
        });
        if (parsed && safeType) {
            result = type + " " + EncodeBase64(blob);
        }
    }
    Wipe(file);
    Wipe(body);
    return result;
}

std::string FingerprintOfPublicKey(const std::string& publicKey) {
    const size_t separator = publicKey.find(' ');
    const std::string blob = separator == std::string::npos ? "" : DecodeBase64(publicKey.substr(separator + 1));
    std::string digest(32, '\0');
    if (blob.empty() || mbedtls_sha256(reinterpret_cast<const unsigned char*>(blob.data()), blob.size(),
                                       reinterpret_cast<unsigned char*>(digest.data()), 0) != 0) {
        return "";
    }
    const std::string encoded = EncodeBase64(digest);
    return "SHA256:" + encoded.substr(0, encoded.find('='));
}

} // namespace macmini::ssh
