#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <vector>

#include <hilog/log.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avbuffer_info.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avcodec_videodecoder.h>
#include <multimedia/player_framework/native_avformat.h>
#include <napi/native_api.h>
#include <native_window/external_window.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x0001
#define LOG_TAG "H264Decoder"

namespace {

struct InputSlot {
    uint32_t index;
    OH_AVBuffer *buffer;
};

struct PendingFrame {
    std::vector<uint8_t> data;
    bool isKeyFrame;
    int64_t ptsUs;
};

class NativeH264Decoder {
public:
    ~NativeH264Decoder() {
        DetachSurface();
    }

    bool AttachSurface(uint64_t surfaceId) {
        std::lock_guard<std::mutex> lock(mutex_);
        DestroyDecoderLocked();
        DestroyWindowLocked();

        OHNativeWindow *win = nullptr;
        int32_t ret = OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId, &win);
        if (ret != 0 || win == nullptr) {
            OH_LOG_ERROR(LOG_APP, "CreateNativeWindowFromSurfaceId failed: %{public}d", ret);
            return false;
        }
        window_ = win;
        surfaceId_ = surfaceId;
        OH_LOG_INFO(LOG_APP, "Attached surfaceId=%{public}llu", static_cast<unsigned long long>(surfaceId));
        return true;
    }

    void DetachSurface() {
        std::lock_guard<std::mutex> lock(mutex_);
        DestroyDecoderLocked();
        DestroyWindowLocked();
    }

    bool DecodeFrame(const uint8_t *bytes, size_t size, bool isKeyFrame, int32_t width, int32_t height) {
        if (bytes == nullptr || size == 0 || width <= 0 || height <= 0) {
            return false;
        }

        std::lock_guard<std::mutex> lock(mutex_);
        if (window_ == nullptr) {
            return false;
        }

        bool needRecreate = (decoder_ == nullptr) || needsReset_ || (width_ != width) || (height_ != height);
        if (needRecreate) {
            if (!isKeyFrame) {
                // Wait for an IDR keyframe (which includes SPS/PPS) before initializing/recreating
                return false;
            }
            if (!InitDecoderLocked(width, height)) {
                return false;
            }
        }

        if (isKeyFrame && !pendingFrames_.empty()) {
            // Drop stale queued frames on a fresh keyframe to minimize glass-to-glass latency
            pendingFrames_.clear();
        } else if (pendingFrames_.size() >= 4) {
            // Avoid unbounded queue growth if decoder is temporarily busy
            pendingFrames_.pop_front();
        }

        PendingFrame frame;
        frame.data.assign(bytes, bytes + size);
        frame.isKeyFrame = isKeyFrame;
        frame.ptsUs = ptsCounterUs_;
        ptsCounterUs_ += 33333;
        pendingFrames_.push_back(std::move(frame));

        DrainQueueLocked();
        return true;
    }

private:
    static void OnCodecError(OH_AVCodec *codec, int32_t errorCode, void *userData) {
        auto *self = static_cast<NativeH264Decoder *>(userData);
        if (self == nullptr) {
            return;
        }
        OH_LOG_ERROR(LOG_APP, "OH_VideoDecoder error: %{public}d", errorCode);
        std::lock_guard<std::mutex> lock(self->mutex_);
        if (self->decoder_ == codec) {
            self->needsReset_ = true;
        }
    }

    static void OnStreamChanged(OH_AVCodec *codec, OH_AVFormat *format, void *userData) {
        (void)codec;
        (void)userData;
        if (format != nullptr) {
            int32_t w = 0;
            int32_t h = 0;
            OH_AVFormat_GetIntValue(format, OH_MD_KEY_WIDTH, &w);
            OH_AVFormat_GetIntValue(format, OH_MD_KEY_HEIGHT, &h);
            OH_LOG_INFO(LOG_APP, "Stream changed: %{public}dx%{public}d", w, h);
        }
    }

    static void OnNeedInputBuffer(OH_AVCodec *codec, uint32_t index, OH_AVBuffer *buffer, void *userData) {
        auto *self = static_cast<NativeH264Decoder *>(userData);
        if (self == nullptr || buffer == nullptr) {
            return;
        }
        std::lock_guard<std::mutex> lock(self->mutex_);
        if (self->decoder_ != codec || self->needsReset_) {
            return;
        }
        self->freeInputSlots_.push_back({index, buffer});
        self->DrainQueueLocked();
    }

    static void OnNewOutputBuffer(OH_AVCodec *codec, uint32_t index, OH_AVBuffer *buffer, void *userData) {
        (void)buffer;
        auto *self = static_cast<NativeH264Decoder *>(userData);
        if (self == nullptr) {
            return;
        }
        // Render directly to the bound XComponent Surface (zero-copy hardware path)
        OH_AVErrCode err = OH_VideoDecoder_RenderOutputBuffer(codec, index);
        if (err != AV_ERR_OK) {
            OH_LOG_WARN(LOG_APP, "RenderOutputBuffer failed: %{public}d", static_cast<int32_t>(err));
            OH_VideoDecoder_FreeOutputBuffer(codec, index);
        }
    }

    bool InitDecoderLocked(int32_t width, int32_t height) {
        DestroyDecoderLocked();

        OH_AVCodec *codec = OH_VideoDecoder_CreateByMime(OH_AVCODEC_MIMETYPE_VIDEO_AVC);
        if (codec == nullptr) {
            OH_LOG_ERROR(LOG_APP, "OH_VideoDecoder_CreateByMime(AVC) failed");
            return false;
        }

        OH_AVCodecCallback cb = {
            &NativeH264Decoder::OnCodecError,
            &NativeH264Decoder::OnStreamChanged,
            &NativeH264Decoder::OnNeedInputBuffer,
            &NativeH264Decoder::OnNewOutputBuffer
        };
        OH_AVErrCode ret = OH_VideoDecoder_RegisterCallback(codec, cb, this);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "RegisterCallback failed: %{public}d", static_cast<int32_t>(ret));
            OH_VideoDecoder_Destroy(codec);
            return false;
        }

        OH_AVFormat *format = OH_AVFormat_Create();
        OH_AVFormat_SetIntValue(format, OH_MD_KEY_WIDTH, width);
        OH_AVFormat_SetIntValue(format, OH_MD_KEY_HEIGHT, height);
        OH_AVFormat_SetIntValue(format, OH_MD_KEY_VIDEO_ENABLE_LOW_LATENCY, 1);

        ret = OH_VideoDecoder_Configure(codec, format);
        OH_AVFormat_Destroy(format);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "Configure failed: %{public}d", static_cast<int32_t>(ret));
            OH_VideoDecoder_Destroy(codec);
            return false;
        }

        ret = OH_VideoDecoder_SetSurface(codec, window_);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "SetSurface failed: %{public}d", static_cast<int32_t>(ret));
            OH_VideoDecoder_Destroy(codec);
            return false;
        }

        ret = OH_VideoDecoder_Prepare(codec);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "Prepare failed: %{public}d", static_cast<int32_t>(ret));
            OH_VideoDecoder_Destroy(codec);
            return false;
        }

        decoder_ = codec;
        width_ = width;
        height_ = height;
        needsReset_ = false;
        ptsCounterUs_ = 0;

        ret = OH_VideoDecoder_Start(codec);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "Start failed: %{public}d", static_cast<int32_t>(ret));
            DestroyDecoderLocked();
            return false;
        }

        OH_LOG_INFO(LOG_APP, "H264 hardware decoder started: %{public}dx%{public}d", width, height);
        return true;
    }

    void DrainQueueLocked() {
        if (decoder_ == nullptr || needsReset_) {
            return;
        }
        while (!freeInputSlots_.empty() && !pendingFrames_.empty()) {
            InputSlot slot = freeInputSlots_.front();
            PendingFrame frame = std::move(pendingFrames_.front());
            freeInputSlots_.pop_front();
            pendingFrames_.pop_front();

            uint8_t *dst = OH_AVBuffer_GetAddr(slot.buffer);
            int32_t cap = OH_AVBuffer_GetCapacity(slot.buffer);
            if (dst == nullptr || cap <= 0 || static_cast<size_t>(cap) < frame.data.size()) {
                OH_LOG_WARN(LOG_APP, "Input buffer too small: cap=%{public}d, frame=%{public}zu", cap, frame.data.size());
                // Put slot back and skip oversized frame
                freeInputSlots_.push_front(slot);
                continue;
            }

            std::memcpy(dst, frame.data.data(), frame.data.size());
            OH_AVCodecBufferAttr attr;
            attr.pts = frame.ptsUs;
            attr.size = static_cast<int32_t>(frame.data.size());
            attr.offset = 0;
            attr.flags = frame.isKeyFrame ? AVCODEC_BUFFER_FLAGS_SYNC_FRAME : AVCODEC_BUFFER_FLAGS_NONE;

            OH_AVBuffer_SetBufferAttr(slot.buffer, &attr);
            OH_AVErrCode err = OH_VideoDecoder_PushInputBuffer(decoder_, slot.index);
            if (err != AV_ERR_OK) {
                OH_LOG_ERROR(LOG_APP, "PushInputBuffer failed: %{public}d", static_cast<int32_t>(err));
                needsReset_ = true;
                break;
            }
        }
    }

    void DestroyDecoderLocked() {
        freeInputSlots_.clear();
        pendingFrames_.clear();
        if (decoder_ != nullptr) {
            OH_AVCodec *codec = decoder_;
            decoder_ = nullptr;
            OH_VideoDecoder_Stop(codec);
            OH_VideoDecoder_Destroy(codec);
        }
        width_ = 0;
        height_ = 0;
        needsReset_ = false;
    }

    void DestroyWindowLocked() {
        if (window_ != nullptr) {
            OH_NativeWindow_DestroyNativeWindow(window_);
            window_ = nullptr;
        }
        surfaceId_ = 0;
    }

    std::mutex mutex_;
    OHNativeWindow *window_ = nullptr;
    uint64_t surfaceId_ = 0;
    OH_AVCodec *decoder_ = nullptr;
    int32_t width_ = 0;
    int32_t height_ = 0;
    bool needsReset_ = false;
    int64_t ptsCounterUs_ = 0;
    std::deque<InputSlot> freeInputSlots_;
    std::deque<PendingFrame> pendingFrames_;
};

NativeH264Decoder g_decoder;

napi_value AttachSurface(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    bool ok = false;
    if (argc >= 1) {
        size_t strLen = 0;
        if (napi_get_value_string_utf8(env, args[0], nullptr, 0, &strLen) == napi_ok && strLen > 0) {
            std::string idStr(strLen, '\0');
            napi_get_value_string_utf8(env, args[0], &idStr[0], strLen + 1, &strLen);
            uint64_t surfaceId = std::strtoull(idStr.c_str(), nullptr, 10);
            if (surfaceId > 0) {
                ok = g_decoder.AttachSurface(surfaceId);
            }
        }
    }
    napi_value result = nullptr;
    napi_get_boolean(env, ok, &result);
    return result;
}

napi_value DetachSurface(napi_env env, napi_callback_info info) {
    (void)info;
    g_decoder.DetachSurface();
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value DecodeFrame(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    bool ok = false;
    if (argc >= 4) {
        void *data = nullptr;
        size_t byteLength = 0;
        bool isKeyFrame = false;
        int32_t width = 0;
        int32_t height = 0;

        bool isArrayBuffer = false;
        napi_is_arraybuffer(env, args[0], &isArrayBuffer);
        if (isArrayBuffer &&
            napi_get_arraybuffer_info(env, args[0], &data, &byteLength) == napi_ok &&
            napi_get_value_bool(env, args[1], &isKeyFrame) == napi_ok &&
            napi_get_value_int32(env, args[2], &width) == napi_ok &&
            napi_get_value_int32(env, args[3], &height) == napi_ok) {
            ok = g_decoder.DecodeFrame(static_cast<const uint8_t *>(data), byteLength, isKeyFrame, width, height);
        }
    }
    napi_value result = nullptr;
    napi_get_boolean(env, ok, &result);
    return result;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"attachSurface", nullptr, AttachSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"detachSurface", nullptr, DetachSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"decodeFrame", nullptr, DecodeFrame, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"release", nullptr, DetachSurface, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "h264decoder",
    .nm_priv = nullptr,
    .reserved = {0}
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterH264DecoderModule(void) {
    napi_module_register(&g_module);
}
