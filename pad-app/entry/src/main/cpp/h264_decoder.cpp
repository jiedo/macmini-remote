#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <utility>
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

// Undecoded frames tolerated before the queue is dropped (covers decoder start-up at 30 fps).
constexpr size_t kMaxPendingFrames = 8;
constexpr int32_t kMaxSlots = 6; // 0..3 = display 0..3 base full-screen, 4 = ROI buffer A, 5 = ROI buffer B

struct SlotEvent {
    int32_t slot;
    int32_t generation;
};

// One JS callback invoked as cb(slot, generation) from any decoder thread.
class SlotCallback {
public:
    void Set(napi_env env, napi_value jsFunction, const char *name) {
        Release();
        napi_valuetype type = napi_undefined;
        if (napi_typeof(env, jsFunction, &type) != napi_ok || type != napi_function) {
            return;
        }
        napi_value resourceName = nullptr;
        napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &resourceName);
        napi_threadsafe_function tsfn = nullptr;
        if (napi_create_threadsafe_function(
                env, jsFunction, nullptr, resourceName, 0, 1, nullptr, nullptr, nullptr,
                CallJs, &tsfn) == napi_ok) {
            std::lock_guard<std::mutex> lock(mutex_);
            tsfn_ = tsfn;
        }
    }

    void Notify(int32_t slot, int32_t generation) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (tsfn_ == nullptr) {
            return;
        }
        auto *ev = new SlotEvent{slot, generation};
        if (napi_call_threadsafe_function(tsfn_, ev, napi_tsfn_nonblocking) != napi_ok) {
            delete ev;
        }
    }

    void Release() {
        napi_threadsafe_function oldTsfn = nullptr;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            oldTsfn = tsfn_;
            tsfn_ = nullptr;
        }
        if (oldTsfn != nullptr) {
            napi_release_threadsafe_function(oldTsfn, napi_tsfn_abort);
        }
    }

private:
    static void CallJs(napi_env env, napi_value jsCb, void *context, void *data) {
        (void)context;
        auto *ev = static_cast<SlotEvent *>(data);
        if (ev == nullptr) {
            return;
        }
        int32_t slot = ev->slot;
        int32_t gen = ev->generation;
        delete ev;

        if (env == nullptr || jsCb == nullptr) {
            return;
        }
        napi_value argv[2] = {nullptr, nullptr};
        napi_create_int32(env, slot, &argv[0]);
        napi_create_int32(env, gen, &argv[1]);
        napi_value undef = nullptr;
        napi_get_undefined(env, &undef);
        napi_call_function(env, undef, jsCb, 2, argv, nullptr);
    }

    std::mutex mutex_;
    napi_threadsafe_function tsfn_ = nullptr;
};

SlotCallback g_frameRendered;
SlotCallback g_keyFrameNeeded;

struct InputSlot {
    uint32_t index;
    OH_AVBuffer *buffer;
};

struct PendingFrame {
    std::vector<uint8_t> data;
    bool isKeyFrame;
    int64_t ptsUs;
    int32_t generation;
};

class NativeH264Decoder {
public:
    explicit NativeH264Decoder(int32_t slotId) : slotId_(slotId) {}

    ~NativeH264Decoder() {
        DetachSurface();
    }

    bool AttachSurface(uint64_t surfaceId) {
        std::unique_lock<std::mutex> lock(mutex_);
        DestroyDecoder(lock);
        DestroyWindowLocked();

        OHNativeWindow *win = nullptr;
        int32_t ret = OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId, &win);
        if (ret != 0 || win == nullptr) {
            OH_LOG_ERROR(LOG_APP, "[slot %{public}d] CreateNativeWindowFromSurfaceId failed: %{public}d", slotId_, ret);
            return false;
        }
        window_ = win;
        surfaceId_ = surfaceId;
        OH_LOG_INFO(LOG_APP, "[slot %{public}d] Attached surfaceId=%{public}llu",
                    slotId_, static_cast<unsigned long long>(surfaceId));
        return true;
    }

    void DetachSurface() {
        std::unique_lock<std::mutex> lock(mutex_);
        DestroyDecoder(lock);
        DestroyWindowLocked();
    }

    bool DecodeFrame(const uint8_t *bytes, size_t size, bool isKeyFrame, int32_t width, int32_t height, int32_t generation) {
        if (bytes == nullptr || size == 0 || width <= 0 || height <= 0) {
            return false;
        }

        std::unique_lock<std::mutex> lock(mutex_);
        if (window_ == nullptr) {
            return false;
        }

        bool needRecreate = (decoder_ == nullptr) || needsReset_ || (width_ != width) || (height_ != height);
        if (needRecreate) {
            if (!isKeyFrame) {
                return false;
            }
            if (!InitDecoder(lock, width, height)) {
                return false;
            }
        }

        if (isKeyFrame) {
            pendingFrames_.clear();
            awaitingKeyFrame_ = false;
        } else if (awaitingKeyFrame_) {
            return false;
        } else if (pendingFrames_.size() >= kMaxPendingFrames) {
            // Every later P-frame depends on the ones being dropped, so nothing is decodable until the next IDR.
            OH_LOG_WARN(LOG_APP, "[slot %{public}d] Decoder backlog, waiting for keyframe", slotId_);
            WaitForKeyFrameLocked();
            return false;
        }

        PendingFrame frame;
        frame.data.assign(bytes, bytes + size);
        frame.isKeyFrame = isKeyFrame;
        frame.ptsUs = ptsCounterUs_;
        frame.generation = generation;
        ptsCounterUs_ += 33333;
        pendingFrames_.push_back(std::move(frame));

        return DrainQueueLocked();
    }

private:
    static void OnCodecError(OH_AVCodec *codec, int32_t errorCode, void *userData) {
        auto *self = static_cast<NativeH264Decoder *>(userData);
        if (self == nullptr) {
            return;
        }
        OH_LOG_ERROR(LOG_APP, "[slot %{public}d] OH_VideoDecoder error: %{public}d", self->slotId_, errorCode);
        {
            std::lock_guard<std::mutex> lock(self->mutex_);
            if (self->decoder_ != codec || self->needsReset_) {
                return;
            }
            self->needsReset_ = true;
        }
        g_keyFrameNeeded.Notify(self->slotId_, 0);
    }

    static void OnStreamChanged(OH_AVCodec *codec, OH_AVFormat *format, void *userData) {
        (void)codec;
        auto *self = static_cast<NativeH264Decoder *>(userData);
        if (format != nullptr && self != nullptr) {
            int32_t w = 0;
            int32_t h = 0;
            OH_AVFormat_GetIntValue(format, OH_MD_KEY_WIDTH, &w);
            OH_AVFormat_GetIntValue(format, OH_MD_KEY_HEIGHT, &h);
            OH_LOG_INFO(LOG_APP, "[slot %{public}d] Stream changed: %{public}dx%{public}d", self->slotId_, w, h);
        }
    }

    static void OnNeedInputBuffer(OH_AVCodec *codec, uint32_t index, OH_AVBuffer *buffer, void *userData) {
        auto *self = static_cast<NativeH264Decoder *>(userData);
        if (self == nullptr || buffer == nullptr) {
            return;
        }
        bool ok = true;
        {
            std::lock_guard<std::mutex> lock(self->mutex_);
            if (self->decoder_ != codec || self->needsReset_) {
                return;
            }
            self->freeInputSlots_.push_back({index, buffer});
            ok = self->DrainQueueLocked();
        }
        if (!ok) {
            // No DecodeFrame() caller to report to here, and a static screen may never send another frame.
            g_keyFrameNeeded.Notify(self->slotId_, 0);
        }
    }

    static void OnNewOutputBuffer(OH_AVCodec *codec, uint32_t index, OH_AVBuffer *buffer, void *userData) {
        auto *self = static_cast<NativeH264Decoder *>(userData);
        if (self == nullptr) {
            return;
        }

        {
            std::lock_guard<std::mutex> lock(self->mutex_);
            if (self->decoder_ != codec) {
                // Being torn down: Stop() reclaims the buffer, and the codec may no longer be touched.
                return;
            }
            // Keeps the codec alive until the render call below returns (see DestroyDecoder).
            self->activeOutputCalls_++;
        }

        int64_t outPts = -1;
        if (buffer != nullptr) {
            OH_AVCodecBufferAttr attr;
            if (OH_AVBuffer_GetBufferAttr(buffer, &attr) == AV_ERR_OK) {
                outPts = attr.pts;
            }
        }
        // Render directly to the bound XComponent Surface (zero-copy hardware path)
        OH_AVErrCode err = OH_VideoDecoder_RenderOutputBuffer(codec, index);
        if (err != AV_ERR_OK) {
            OH_LOG_WARN(LOG_APP, "[slot %{public}d] RenderOutputBuffer failed: %{public}d",
                        self->slotId_, static_cast<int32_t>(err));
            OH_VideoDecoder_FreeOutputBuffer(codec, index);
        }

        int32_t gen = 0;
        {
            std::lock_guard<std::mutex> lock(self->mutex_);
            gen = self->ResolveGenerationLocked(outPts);
            self->activeOutputCalls_--;
        }
        self->outputIdle_.notify_all();

        if (err == AV_ERR_OK) {
            g_frameRendered.Notify(self->slotId_, gen);
        }
    }

    int32_t ResolveGenerationLocked(int64_t pts) {
        if (pts >= 0) {
            for (auto it = ptsGenerations_.begin(); it != ptsGenerations_.end(); ++it) {
                if (it->first == pts) {
                    int32_t g = it->second;
                    ptsGenerations_.erase(ptsGenerations_.begin(), it + 1);
                    return g;
                }
            }
        }
        return lastSubmittedGen_;
    }

    bool InitDecoder(std::unique_lock<std::mutex> &lock, int32_t width, int32_t height) {
        DestroyDecoder(lock);

        OH_AVCodec *codec = OH_VideoDecoder_CreateByMime(OH_AVCODEC_MIMETYPE_VIDEO_AVC);
        if (codec == nullptr) {
            OH_LOG_ERROR(LOG_APP, "[slot %{public}d] OH_VideoDecoder_CreateByMime(AVC) failed", slotId_);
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
            OH_LOG_ERROR(LOG_APP, "[slot %{public}d] RegisterCallback failed: %{public}d",
                         slotId_, static_cast<int32_t>(ret));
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
            OH_LOG_ERROR(LOG_APP, "[slot %{public}d] Configure failed: %{public}d",
                         slotId_, static_cast<int32_t>(ret));
            OH_VideoDecoder_Destroy(codec);
            return false;
        }

        ret = OH_VideoDecoder_SetSurface(codec, window_);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "[slot %{public}d] SetSurface failed: %{public}d",
                         slotId_, static_cast<int32_t>(ret));
            OH_VideoDecoder_Destroy(codec);
            return false;
        }

        ret = OH_VideoDecoder_Prepare(codec);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "[slot %{public}d] Prepare failed: %{public}d",
                         slotId_, static_cast<int32_t>(ret));
            OH_VideoDecoder_Destroy(codec);
            return false;
        }

        decoder_ = codec;
        width_ = width;
        height_ = height;
        needsReset_ = false;
        ptsCounterUs_ = 0;
        ptsGenerations_.clear();

        ret = OH_VideoDecoder_Start(codec);
        if (ret != AV_ERR_OK) {
            OH_LOG_ERROR(LOG_APP, "[slot %{public}d] Start failed: %{public}d",
                         slotId_, static_cast<int32_t>(ret));
            DestroyDecoder(lock);
            return false;
        }

        OH_LOG_INFO(LOG_APP, "[slot %{public}d] H264 hardware decoder started: %{public}dx%{public}d",
                    slotId_, width, height);
        return true;
    }

    void WaitForKeyFrameLocked() {
        pendingFrames_.clear();
        awaitingKeyFrame_ = true;
    }

    // Returns false when queued frames were lost and decoding can only resume from a new IDR.
    bool DrainQueueLocked() {
        if (decoder_ == nullptr || needsReset_) {
            return false;
        }
        while (!freeInputSlots_.empty() && !pendingFrames_.empty()) {
            InputSlot slot = freeInputSlots_.front();
            PendingFrame frame = std::move(pendingFrames_.front());
            freeInputSlots_.pop_front();
            pendingFrames_.pop_front();

            uint8_t *dst = OH_AVBuffer_GetAddr(slot.buffer);
            int32_t cap = OH_AVBuffer_GetCapacity(slot.buffer);
            if (dst == nullptr || cap <= 0 || static_cast<size_t>(cap) < frame.data.size()) {
                OH_LOG_WARN(LOG_APP, "[slot %{public}d] Input buffer too small: cap=%{public}d, frame=%{public}zu",
                            slotId_, cap, frame.data.size());
                freeInputSlots_.push_front(slot);
                WaitForKeyFrameLocked();
                return false;
            }

            std::memcpy(dst, frame.data.data(), frame.data.size());
            OH_AVCodecBufferAttr attr;
            attr.pts = frame.ptsUs;
            attr.size = static_cast<int32_t>(frame.data.size());
            attr.offset = 0;
            attr.flags = frame.isKeyFrame ? AVCODEC_BUFFER_FLAGS_SYNC_FRAME : AVCODEC_BUFFER_FLAGS_NONE;

            OH_AVBuffer_SetBufferAttr(slot.buffer, &attr);
            lastSubmittedGen_ = frame.generation;
            ptsGenerations_.push_back({frame.ptsUs, frame.generation});
            if (ptsGenerations_.size() > 24) {
                ptsGenerations_.pop_front();
            }

            OH_AVErrCode err = OH_VideoDecoder_PushInputBuffer(decoder_, slot.index);
            if (err != AV_ERR_OK) {
                OH_LOG_ERROR(LOG_APP, "[slot %{public}d] PushInputBuffer failed: %{public}d",
                             slotId_, static_cast<int32_t>(err));
                needsReset_ = true;
                return false;
            }
        }
        return true;
    }

    // Detaches the codec first so new callbacks bail out, then waits for a render call already in progress.
    // Stop() runs unlocked: whether it waits for running callbacks is undocumented, and those need mutex_.
    // Only the JS thread attaches/decodes/detaches, so no other caller can slip in while unlocked.
    void DestroyDecoder(std::unique_lock<std::mutex> &lock) {
        OH_AVCodec *codec = decoder_;
        decoder_ = nullptr;
        if (codec != nullptr) {
            outputIdle_.wait(lock, [this]() { return activeOutputCalls_ == 0; });
            lock.unlock();
            OH_VideoDecoder_Stop(codec);
            OH_VideoDecoder_Destroy(codec);
            lock.lock();
        }
        freeInputSlots_.clear();
        pendingFrames_.clear();
        ptsGenerations_.clear();
        awaitingKeyFrame_ = false;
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

    int32_t slotId_ = 0;
    std::mutex mutex_;
    OHNativeWindow *window_ = nullptr;
    uint64_t surfaceId_ = 0;
    OH_AVCodec *decoder_ = nullptr;
    int32_t width_ = 0;
    int32_t height_ = 0;
    bool needsReset_ = false;
    bool awaitingKeyFrame_ = false;
    int32_t activeOutputCalls_ = 0;
    std::condition_variable outputIdle_;
    int64_t ptsCounterUs_ = 0;
    int32_t lastSubmittedGen_ = 0;
    std::deque<std::pair<int64_t, int32_t>> ptsGenerations_;
    std::deque<InputSlot> freeInputSlots_;
    std::deque<PendingFrame> pendingFrames_;
};

NativeH264Decoder g_decoders[kMaxSlots] = {
    NativeH264Decoder(0), NativeH264Decoder(1), NativeH264Decoder(2),
    NativeH264Decoder(3), NativeH264Decoder(4), NativeH264Decoder(5)
};

napi_value AttachSurface(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    bool ok = false;
    int32_t slot = 0;
    if (argc >= 2 && napi_get_value_int32(env, args[0], &slot) == napi_ok && slot >= 0 && slot < kMaxSlots) {
        size_t strLen = 0;
        if (napi_get_value_string_utf8(env, args[1], nullptr, 0, &strLen) == napi_ok && strLen > 0) {
            std::string idStr(strLen, '\0');
            napi_get_value_string_utf8(env, args[1], &idStr[0], strLen + 1, &strLen);
            uint64_t surfaceId = std::strtoull(idStr.c_str(), nullptr, 10);
            if (surfaceId > 0) {
                ok = g_decoders[slot].AttachSurface(surfaceId);
            }
        }
    }
    napi_value result = nullptr;
    napi_get_boolean(env, ok, &result);
    return result;
}

napi_value DetachSurface(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    int32_t slot = 0;
    if (argc >= 1 && napi_get_value_int32(env, args[0], &slot) == napi_ok && slot >= 0 && slot < kMaxSlots) {
        g_decoders[slot].DetachSurface();
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value DecodeFrame(napi_env env, napi_callback_info info) {
    size_t argc = 6;
    napi_value args[6] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    bool ok = false;
    if (argc >= 6) {
        int32_t slot = 0;
        void *data = nullptr;
        size_t byteLength = 0;
        bool isKeyFrame = false;
        int32_t width = 0;
        int32_t height = 0;
        int32_t generation = 0;

        bool isArrayBuffer = false;
        napi_is_arraybuffer(env, args[1], &isArrayBuffer);
        if (napi_get_value_int32(env, args[0], &slot) == napi_ok &&
            slot >= 0 && slot < kMaxSlots &&
            isArrayBuffer &&
            napi_get_arraybuffer_info(env, args[1], &data, &byteLength) == napi_ok &&
            napi_get_value_bool(env, args[2], &isKeyFrame) == napi_ok &&
            napi_get_value_int32(env, args[3], &width) == napi_ok &&
            napi_get_value_int32(env, args[4], &height) == napi_ok &&
            napi_get_value_int32(env, args[5], &generation) == napi_ok) {
            ok = g_decoders[slot].DecodeFrame(
                static_cast<const uint8_t *>(data), byteLength, isKeyFrame, width, height, generation);
        }
    }
    napi_value result = nullptr;
    napi_get_boolean(env, ok, &result);
    return result;
}

napi_value SetSlotCallback(napi_env env, napi_callback_info info, SlotCallback &callback, const char *name) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 1) {
        callback.Set(env, args[0], name);
    } else {
        callback.Release();
    }

    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value SetFrameRenderedCallback(napi_env env, napi_callback_info info) {
    return SetSlotCallback(env, info, g_frameRendered, "H264FrameRendered");
}

napi_value SetKeyFrameNeededCallback(napi_env env, napi_callback_info info) {
    return SetSlotCallback(env, info, g_keyFrameNeeded, "H264KeyFrameNeeded");
}

napi_value ReleaseAll(napi_env env, napi_callback_info info) {
    (void)info;
    g_frameRendered.Release();
    g_keyFrameNeeded.Release();
    for (int32_t i = 0; i < kMaxSlots; ++i) {
        g_decoders[i].DetachSurface();
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"attachSurface", nullptr, AttachSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"detachSurface", nullptr, DetachSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"decodeFrame", nullptr, DecodeFrame, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFrameRenderedCallback", nullptr, SetFrameRenderedCallback, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setKeyFrameNeededCallback", nullptr, SetKeyFrameNeededCallback, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"release", nullptr, ReleaseAll, nullptr, nullptr, nullptr, napi_default, nullptr}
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
