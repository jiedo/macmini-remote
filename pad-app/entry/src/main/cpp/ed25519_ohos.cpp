#include "ed25519_ohos.h"

#include "mbedtls/platform_util.h"

#include <CryptoArchitectureKit/crypto_architecture_kit.h>

#include <algorithm>
#include <cstring>
#include <memory>

namespace macmini::ssh {
namespace {
constexpr char kAlgorithm[] = "Ed25519";
constexpr size_t kKeySize = 32;
constexpr size_t kSignatureSize = 64;

// Fixed DER headers in front of the raw key (RFC 8410).
constexpr unsigned char kPkcs8Prefix[] = {
    0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20
};
constexpr unsigned char kSpkiPrefix[] = {
    0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00
};

using Generator = std::unique_ptr<OH_CryptoAsymKeyGenerator, decltype(&OH_CryptoAsymKeyGenerator_Destroy)>;
using KeyPair = std::unique_ptr<OH_CryptoKeyPair, decltype(&OH_CryptoKeyPair_Destroy)>;
using Signer = std::unique_ptr<OH_CryptoSign, decltype(&OH_CryptoSign_Destroy)>;

struct Blob {
    Crypto_DataBlob value = { nullptr, 0 };
    ~Blob() {
        if (value.data != nullptr) {
            mbedtls_platform_zeroize(value.data, value.len);
            OH_Crypto_FreeDataBlob(&value);
        }
    }
};

Generator CreateGenerator() {
    OH_CryptoAsymKeyGenerator* generator = nullptr;
    if (OH_CryptoAsymKeyGenerator_Create(kAlgorithm, &generator) != CRYPTO_SUCCESS) {
        generator = nullptr;
    }
    return Generator(generator, OH_CryptoAsymKeyGenerator_Destroy);
}

template <size_t N>
bool ExtractKey(const Crypto_DataBlob& der, const unsigned char (&prefix)[N], Ed25519Bytes& key) {
    if (der.data == nullptr || der.len != N + kKeySize || std::memcmp(der.data, prefix, N) != 0) {
        return false;
    }
    std::copy_n(der.data + N, kKeySize, key.begin());
    return true;
}
} // namespace

bool GenerateEd25519(Ed25519Bytes& seed, Ed25519Bytes& publicKey) {
    const Generator generator = CreateGenerator();
    OH_CryptoKeyPair* rawPair = nullptr;
    if (!generator || OH_CryptoAsymKeyGenerator_Generate(generator.get(), &rawPair) != CRYPTO_SUCCESS) {
        return false;
    }
    const KeyPair pair(rawPair, OH_CryptoKeyPair_Destroy);
    Blob privateDer;
    Blob publicDer;
    // The system rejects an explicit encoding standard for Ed25519; NULL selects PKCS#8 and X.509.
    return OH_CryptoPrivKey_Encode(OH_CryptoKeyPair_GetPrivKey(pair.get()), CRYPTO_DER, nullptr, nullptr,
                                   &privateDer.value) == CRYPTO_SUCCESS &&
        OH_CryptoPubKey_Encode(OH_CryptoKeyPair_GetPubKey(pair.get()), CRYPTO_DER, nullptr,
                               &publicDer.value) == CRYPTO_SUCCESS &&
        ExtractKey(privateDer.value, kPkcs8Prefix, seed) && ExtractKey(publicDer.value, kSpkiPrefix, publicKey);
}

int SignEd25519(const unsigned char seed[32], const unsigned char* message, size_t messageLength,
                unsigned char signature[64]) {
    unsigned char der[sizeof(kPkcs8Prefix) + kKeySize];
    std::memcpy(der, kPkcs8Prefix, sizeof(kPkcs8Prefix));
    std::memcpy(der + sizeof(kPkcs8Prefix), seed, kKeySize);
    Crypto_DataBlob privateDer = { der, sizeof(der) };

    const Generator generator = CreateGenerator();
    OH_CryptoKeyPair* rawPair = nullptr;
    const bool converted = generator && OH_CryptoAsymKeyGenerator_Convert(
        generator.get(), CRYPTO_DER, nullptr, &privateDer, &rawPair) == CRYPTO_SUCCESS;
    mbedtls_platform_zeroize(der, sizeof(der));
    if (!converted) {
        return -1;
    }
    const KeyPair pair(rawPair, OH_CryptoKeyPair_Destroy);

    OH_CryptoSign* rawSigner = nullptr;
    if (OH_CryptoSign_Create(kAlgorithm, &rawSigner) != CRYPTO_SUCCESS) {
        return -1;
    }
    const Signer signer(rawSigner, OH_CryptoSign_Destroy);
    // Ed25519 is one-shot: the whole message goes to Final, without Update.
    const Crypto_DataBlob input = { const_cast<unsigned char*>(message), messageLength };
    Blob output;
    if (OH_CryptoSign_Init(signer.get(), OH_CryptoKeyPair_GetPrivKey(pair.get())) != CRYPTO_SUCCESS ||
        OH_CryptoSign_Final(signer.get(), &input, &output.value) != CRYPTO_SUCCESS ||
        output.value.len != kSignatureSize) {
        return -1;
    }
    std::memcpy(signature, output.value.data, kSignatureSize);
    return 0;
}

} // namespace macmini::ssh
