#include "ed25519_ohos.h"
#include "ssh_key.h"
#include "ssh_tunnel.h"
#include "mbedtls/platform_util.h"
#include "napi/native_api.h"

#include <cstdint>
#include <memory>
#include <mutex>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

namespace {
using macmini::ssh::SshTunnelEvent;
using macmini::ssh::SshTunnelProfile;
using macmini::ssh::SshTunnelSession;

std::mutex g_sessionsMutex;
std::unordered_map<int32_t, std::shared_ptr<SshTunnelSession>> g_sessions;
int32_t g_nextSessionId = 1;

napi_value Undefined(napi_env env) {
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

int32_t ReadInt(napi_env env, napi_value value, int32_t fallback) {
    int32_t result = fallback;
    napi_get_value_int32(env, value, &result);
    return result;
}

std::string ReadString(napi_env env, napi_value value) {
    napi_valuetype type = napi_undefined;
    napi_typeof(env, value, &type);
    if (type != napi_string) {
        return "";
    }
    size_t length = 0;
    napi_get_value_string_utf8(env, value, nullptr, 0, &length);
    std::string result(length + 1, '\0');
    napi_get_value_string_utf8(env, value, result.data(), result.size(), &length);
    result.resize(length);
    return result;
}

napi_value GetNamedProperty(napi_env env, napi_value object, const char* name) {
    bool hasProperty = false;
    napi_has_named_property(env, object, name, &hasProperty);
    if (!hasProperty) {
        return nullptr;
    }
    napi_value value = nullptr;
    napi_get_named_property(env, object, name, &value);
    return value;
}

std::string ReadObjectString(napi_env env, napi_value object, const char* name) {
    napi_value value = GetNamedProperty(env, object, name);
    return value == nullptr ? "" : ReadString(env, value);
}

int32_t ReadObjectInt(napi_env env, napi_value object, const char* name, int32_t fallback) {
    napi_value value = GetNamedProperty(env, object, name);
    return value == nullptr ? fallback : ReadInt(env, value, fallback);
}

SshTunnelProfile ReadProfile(napi_env env, napi_value object) {
    SshTunnelProfile profile;
    profile.host = ReadObjectString(env, object, "host");
    profile.port = ReadObjectInt(env, object, "port", macmini::ssh::kDefaultSshPort);
    profile.username = ReadObjectString(env, object, "username");
    profile.privateKey = ReadObjectString(env, object, "privateKey");
    profile.passphrase = ReadObjectString(env, object, "passphrase");
    profile.remotePort = ReadObjectInt(env, object, "remotePort", macmini::ssh::kDefaultRemotePort);
    profile.expectedFingerprint = ReadObjectString(env, object, "expectedFingerprint");
    profile.signEd25519 = macmini::ssh::SignEd25519;
    return profile;
}

std::shared_ptr<SshTunnelSession> FindSession(int32_t sessionId) {
    std::lock_guard<std::mutex> lock(g_sessionsMutex);
    auto it = g_sessions.find(sessionId);
    if (it == g_sessions.end()) {
        return nullptr;
    }
    return it->second;
}

napi_value CreateString(napi_env env, const std::string& value) {
    napi_value result = nullptr;
    napi_create_string_utf8(env, value.c_str(), value.size(), &result);
    return result;
}

void SetStringProperty(napi_env env, napi_value object, const char* name, const std::string& value) {
    napi_set_named_property(env, object, name, CreateString(env, value));
}

napi_value CreateSession(napi_env env, napi_callback_info info) {
    (void)info;
    auto session = std::make_shared<SshTunnelSession>();
    std::lock_guard<std::mutex> lock(g_sessionsMutex);
    const int32_t sessionId = g_nextSessionId++;
    g_sessions[sessionId] = session;
    napi_value result = nullptr;
    napi_create_int32(env, sessionId, &result);
    return result;
}

napi_value StartSession(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = { nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return Undefined(env);
    }
    const int32_t sessionId = ReadInt(env, args[0], 0);
    auto session = FindSession(sessionId);
    if (session != nullptr) {
        session->Start(ReadProfile(env, args[1]));
    }
    return Undefined(env);
}

napi_value StopSession(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = { nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc == 0) {
        return Undefined(env);
    }
    auto session = FindSession(ReadInt(env, args[0], 0));
    if (session != nullptr) {
        session->Stop();
    }
    return Undefined(env);
}

napi_value ReadEvents(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = { nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const int32_t sessionId = argc > 0 ? ReadInt(env, args[0], 0) : 0;
    auto session = FindSession(sessionId);
    const std::vector<SshTunnelEvent> events = session == nullptr
        ? std::vector<SshTunnelEvent>()
        : session->DrainEvents();

    napi_value result = nullptr;
    napi_create_array_with_length(env, events.size(), &result);
    for (size_t i = 0; i < events.size(); i++) {
        napi_value item = nullptr;
        napi_create_object(env, &item);
        SetStringProperty(env, item, "type", events[i].type);
        SetStringProperty(env, item, "message", events[i].message);
        SetStringProperty(env, item, "state", events[i].state);
        napi_set_element(env, result, static_cast<uint32_t>(i), item);
    }
    return result;
}

napi_value DestroySession(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = { nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc == 0) {
        return Undefined(env);
    }
    std::shared_ptr<SshTunnelSession> session;
    {
        std::lock_guard<std::mutex> lock(g_sessionsMutex);
        const int32_t sessionId = ReadInt(env, args[0], 0);
        auto it = g_sessions.find(sessionId);
        if (it != g_sessions.end()) {
            session = it->second;
            g_sessions.erase(it);
        }
    }
    if (session != nullptr) {
        session->Stop();
    }
    return Undefined(env);
}

napi_value GenerateEd25519Key(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = { nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string comment = argc > 0 ? ReadString(env, args[0]) : "";
    macmini::ssh::Ed25519Bytes seed {};
    macmini::ssh::Ed25519Bytes publicKey {};
    if (!macmini::ssh::GenerateEd25519(seed, publicKey)) {
        mbedtls_platform_zeroize(seed.data(), seed.size());
        napi_throw_error(env, nullptr, "Ed25519 key generation failed");
        return nullptr;
    }
    const std::string key = macmini::ssh::EncodeOpenSshEd25519(seed, publicKey, std::random_device()(), comment);
    mbedtls_platform_zeroize(seed.data(), seed.size());
    return CreateString(env, key);
}

napi_value PublicKeyOf(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = { nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    return CreateString(env, argc > 0 ? macmini::ssh::PublicKeyOfOpenSsh(ReadString(env, args[0])) : "");
}

napi_value FingerprintOf(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = { nullptr };
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    return CreateString(env, argc > 0 ? macmini::ssh::FingerprintOfPublicKey(ReadString(env, args[0])) : "");
}
} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        { "createSession", nullptr, CreateSession, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "startSession", nullptr, StartSession, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "stopSession", nullptr, StopSession, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "readEvents", nullptr, ReadEvents, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "destroySession", nullptr, DestroySession, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "generateEd25519Key", nullptr, GenerateEd25519Key, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "publicKeyOf", nullptr, PublicKeyOf, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "fingerprintOf", nullptr, FingerprintOf, nullptr, nullptr, nullptr, napi_default, nullptr }
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module sshTunnelModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "sshtunnel",
    .nm_priv = nullptr,
    .reserved = { 0 },
};

extern "C" __attribute__((constructor)) void RegisterSshTunnelModule(void) {
    napi_module_register(&sshTunnelModule);
}
