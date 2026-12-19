/**
 * 模块职责：HarmonyOS 原生 NAPI AVIF 解码模块（`libnuwa_avif.so`），基于 `libavif` 提供静态单帧 AVIF 解码与多帧 AVIF 动图按需流式解码能力。
 * 调用链与依赖：
 * - 上游：由 ArkTS 侧 `NativeAvifImage.ets` 与 `NativeAvifPreview.ets` 通过 `libnuwa_avif.so`（类型声明见 `types/libnuwa_avif/index.d.ts`）异步调用；
 * - 下游：调用 `libavif`（`avifDecoder*` / `avifImageYUVToRGB` / `avifCropRectFromCleanApertureBox`）与 OpenHarmony N-API（`napi_async_work`、`napi_create_external_arraybuffer`、`napi_type_tag_object`、`napi_wrap`）。
 * 核心约束：
 * 1. 内存与尺寸硬上限：单边不超过 `8192px`，总像素不超过 `16MP`（单缓冲区上限 64MB RGBA），输入文件不超过 `64MB`；
 * 2. 路径安全：仅接受以 `/` 开头、不含内嵌 NUL 字节且长度 `< PATH_MAX` 的沙箱本地绝对路径；
 * 3. 线程与所有权模型：所有重解码与关闭操作均在 `napi_async_work` 工作线程池执行；`ReadAvifAnimationFrame` 通过 `std::move(animation->decoder)` 临时剥离句柄中的解码器以杜绝同一动图并发读取竞态，同时持有一份 `napi_ref` 防止 JS GC 提前释放 `Animation`；
 * 4. 零拷贝像素传递：解码后的 `uint8_t[]` 通过 `napi_create_external_arraybuffer` 直接暴露给 ArkTS，在 JS ArrayBuffer GC 时由 `FreePixels` 回调执行 `delete[]`。
 */
#include <avif/avif.h>
#include <napi/native_api.h>

#include <climits>
#include <cstdint>
#include <cstring>
#include <memory>
#include <new>
#include <utility>

namespace {

/** 单边最大允许像素尺寸（8192 px）。 */
constexpr uint32_t MAX_IMAGE_SIDE = 8192;
/** 单帧最大允许总像素数（16M 像素，对应 64MB RGBA 缓冲区）。 */
constexpr uint32_t MAX_IMAGE_PIXELS = 16 * 1024 * 1024;
/** 输入 AVIF 文件字节上限（64MB），对齐附件大小上限并约束 libavif 文件读取器内存。 */
constexpr uint64_t MAX_FILE_BYTES = 64 * 1024 * 1024;
/** RGBA8888 每像素字节数。 */
constexpr uint32_t RGBA_BYTES_PER_PIXEL = 4;
/** 用于校验 JS `AvifAnimation` 包装对象真实身份的 128-bit NAPI 类型标签，防止伪造句柄指针解包。 */
constexpr napi_type_tag ANIMATION_TYPE_TAG{0xae962c2177834f24ULL, 0x9d75ff9e434dbac9ULL};

/** `avifDecoder` 的 RAII 自定义删除器。 */
struct DestroyDecoder {
    void operator()(avifDecoder* decoder) const
    {
        avifDecoderDestroy(decoder);
    }
};

using Decoder = std::unique_ptr<avifDecoder, DestroyDecoder>;

/** 转换完成后的单帧 RGBA 像素缓冲区及宽高元数据。 */
struct FramePixels {
    uint32_t width = 0;
    uint32_t height = 0;
    std::unique_ptr<uint8_t[]> pixels;
};

/** 静态首帧解码或动图打开阶段的 NAPI 异步任务上下文。 */
struct DecodeWork {
    char path[PATH_MAX]{};
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    FramePixels frame;
    Decoder decoder;
};

/** 绑定到 JS `AvifAnimation` 对象的原生状态包装体。 */
struct Animation {
    Decoder decoder;
    uint32_t frameCount = 0;
    bool closed = false;
};

/** 动图按帧异步读取任务的上下文，独占借用 `Animation::decoder` 并持有 JS 对象引用。 */
struct ReadFrameWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    napi_ref animationRef = nullptr;
    Animation* animation = nullptr;
    Decoder decoder;
    uint32_t index = 0;
    double durationMs = 0;
    FramePixels frame;
};

/** 后台线程异步销毁 `avifDecoder` 的关闭任务上下文。 */
struct CloseWork {
    napi_async_work work = nullptr;
    Decoder decoder;
};

/**
 * 按 MIAF / ISO 23008-12 规范将 `clap`（裁剪框）、`irot`（逆时针 90 度倍数旋转）与 `imir`（镜像翻转）应用到 RGBA 缓冲区。
 * 若无需任何变换则原地保留，否则分配新缓冲区完成逆向坐标采样并替换 `rgb` 与 `pixels`。
 */
bool ApplyTransforms(avifRGBImage& rgb, std::unique_ptr<uint8_t[]>& pixels, const avifCropRect& crop,
                     uint8_t rotation, int mirrorAxis)
{
    if (crop.width == rgb.width && crop.height == rgb.height && rotation == 0 && mirrorAxis == -1) {
        return true;
    }

    const bool swapAxes = (rotation & 1) != 0;
    const uint32_t width = swapAxes ? crop.height : crop.width;
    const uint32_t height = swapAxes ? crop.width : crop.height;
    const uint32_t rowBytes = width * RGBA_BYTES_PER_PIXEL;
    std::unique_ptr<uint8_t[]> transformed(new (std::nothrow) uint8_t[static_cast<size_t>(rowBytes) * height]);
    if (!transformed) {
        return false;
    }

    // Map output pixels back through the mirror, counterclockwise rotation, and clean aperture.
    const bool reverseCropX = rotation == 1 || rotation == 2;
    const bool reverseCropY = rotation == 2 || rotation == 3;
    for (uint32_t y = 0; y < height; ++y) {
        const uint32_t rotatedY = mirrorAxis == 0 ? height - 1 - y : y;
        uint8_t* destination = transformed.get() + static_cast<size_t>(y) * rowBytes;
        for (uint32_t x = 0; x < width; ++x) {
            const uint32_t rotatedX = mirrorAxis == 1 ? width - 1 - x : x;
            const uint32_t cropX = swapAxes ? rotatedY : rotatedX;
            const uint32_t cropY = swapAxes ? rotatedX : rotatedY;
            const uint32_t sourceX = crop.x + (reverseCropX ? crop.width - 1 - cropX : cropX);
            const uint32_t sourceY = crop.y + (reverseCropY ? crop.height - 1 - cropY : cropY);
            const uint8_t* source = rgb.pixels + static_cast<size_t>(sourceY) * rgb.rowBytes +
                                    sourceX * RGBA_BYTES_PER_PIXEL;
            std::memcpy(destination, source, RGBA_BYTES_PER_PIXEL);
            destination += RGBA_BYTES_PER_PIXEL;
        }
    }

    pixels = std::move(transformed);
    rgb.pixels = pixels.get();
    rgb.width = width;
    rgb.height = height;
    rgb.rowBytes = rowBytes;
    return true;
}

/**
 * 创建并初始化受安全阈值约束的 `avifDecoder`（双线程、忽略 Exif/XMP、校验文件非空且不超过 64MB），完成容器头部解析。
 */
Decoder OpenDecoder(const char* path, avifDecoderSource source)
{
    Decoder decoder(avifDecoderCreate());
    if (!decoder) {
        return nullptr;
    }

    decoder->maxThreads = 2;
    decoder->imageDimensionLimit = MAX_IMAGE_SIDE;
    decoder->imageSizeLimit = MAX_IMAGE_PIXELS;
    decoder->ignoreExif = AVIF_TRUE;
    decoder->ignoreXMP = AVIF_TRUE;
    if (avifDecoderSetSource(decoder.get(), source) != AVIF_RESULT_OK ||
        avifDecoderSetIOFile(decoder.get(), path) != AVIF_RESULT_OK ||
        decoder->io->sizeHint == 0 || decoder->io->sizeHint > MAX_FILE_BYTES ||
        avifDecoderParse(decoder.get()) != AVIF_RESULT_OK) {
        return nullptr;
    }
    return decoder;
}

/** 校验解码图像宽高正值、单边上限及总像素上限，防止整数溢出或超大分配。 */
bool ImageSizeAllowed(const avifImage* image)
{
    return image && image->width > 0 && image->height > 0 &&
           image->width <= MAX_IMAGE_SIDE && image->height <= MAX_IMAGE_SIDE &&
           static_cast<uint64_t>(image->width) * image->height <= MAX_IMAGE_PIXELS;
}

/**
 * 将 `decoder->image` 当前帧从 YUV 转换为 8-bit 直通 Alpha RGBA，并应用容器变换写入 `frame`。
 * @param releaseDecoder 单帧静态解码时设为 `true`，在 YUV->RGB 完成后立即释放解码器以降低做变换时的内存峰值。
 */
void ConvertFrame(Decoder& decoder, FramePixels& frame, bool releaseDecoder = false)
{
    const avifImage* image = decoder->image;
    if (!ImageSizeAllowed(image)) {
        return;
    }

    avifCropRect crop{0, 0, image->width, image->height};
    if (image->transformFlags & AVIF_TRANSFORM_CLAP) {
        avifDiagnostics diagnostics{};
        if (!avifCropRectFromCleanApertureBox(&crop, &image->clap, image->width, image->height, &diagnostics)) {
            return;
        }
    }
    const uint8_t rotation = (image->transformFlags & AVIF_TRANSFORM_IROT) ? image->irot.angle : 0;
    const int mirrorAxis = (image->transformFlags & AVIF_TRANSFORM_IMIR) ? image->imir.axis : -1;

    avifRGBImage rgb{};
    avifRGBImageSetDefaults(&rgb, image);
    rgb.depth = 8;
    rgb.format = AVIF_RGB_FORMAT_RGBA;
    rgb.alphaPremultiplied = AVIF_FALSE;
    rgb.rowBytes = image->width * RGBA_BYTES_PER_PIXEL;
    const size_t byteLength = static_cast<size_t>(rgb.rowBytes) * image->height;
    std::unique_ptr<uint8_t[]> pixels(new (std::nothrow) uint8_t[byteLength]);
    if (!pixels) {
        return;
    }

    rgb.pixels = pixels.get();
    if (avifImageYUVToRGB(image, &rgb) != AVIF_RESULT_OK) {
        return;
    }
    if (releaseDecoder) {
        decoder.reset();
    }
    if (!ApplyTransforms(rgb, pixels, crop, rotation, mirrorAxis)) {
        return;
    }

    frame.width = rgb.width;
    frame.height = rgb.height;
    frame.pixels = std::move(pixels);
}

/** 异步工作线程回调：执行单帧静态 AVIF 解码。 */
void Decode(napi_env, void* data)
{
    auto& work = *static_cast<DecodeWork*>(data);
    auto decoder = OpenDecoder(work.path, AVIF_DECODER_SOURCE_AUTO);
    if (decoder && avifDecoderNextImage(decoder.get()) == AVIF_RESULT_OK) {
        ConvertFrame(decoder, work.frame, true);
    }
}

/** 异步工作线程回调：以轨道模式打开多帧非渐进式 AVIF 序列并校验基础尺寸与时间刻度。 */
void OpenAnimation(napi_env, void* data)
{
    auto& work = *static_cast<DecodeWork*>(data);
    auto decoder = OpenDecoder(work.path, AVIF_DECODER_SOURCE_TRACKS);
    if (decoder && decoder->imageSequenceTrackPresent && decoder->imageCount > 1 && decoder->timescale > 0 &&
        decoder->progressiveState == AVIF_PROGRESSIVE_STATE_UNAVAILABLE && ImageSizeAllowed(decoder->image)) {
        work.decoder = std::move(decoder);
    }
}

/** 异步工作线程回调：定位并解码动图的第 `index` 帧，同时读取以毫秒计的帧持续时间。 */
void ReadFrame(napi_env, void* data)
{
    auto& work = *static_cast<ReadFrameWork*>(data);
    // libavif advances directly for the next frame and seeks from a keyframe when looping or skipping.
    if (avifDecoderNthImage(work.decoder.get(), work.index) == AVIF_RESULT_OK) {
        work.durationMs = work.decoder->imageTiming.duration * 1000;
        ConvertFrame(work.decoder, work.frame);
    }
}

/** NAPI External ArrayBuffer 终结回调：释放转交 JS 托管的 RGBA 像素堆数组。 */
void FreePixels(napi_env, void* data, void*)
{
    delete[] static_cast<uint8_t*>(data);
}

/** 在 JS 主线程将 `FramePixels` 包装为 `{ width, height, rgba, durationMs? }` JS 对象并移交像素内存所有权。 */
napi_value CreateFrame(napi_env env, FramePixels& pixels, double durationMs = -1)
{
    napi_value frame;
    napi_value width;
    napi_value height;
    napi_value rgba;
    const size_t byteLength = static_cast<size_t>(pixels.width) * pixels.height * RGBA_BYTES_PER_PIXEL;
    if (napi_create_object(env, &frame) != napi_ok || napi_create_uint32(env, pixels.width, &width) != napi_ok ||
        napi_create_uint32(env, pixels.height, &height) != napi_ok ||
        napi_create_external_arraybuffer(env, pixels.pixels.get(), byteLength, FreePixels, nullptr, &rgba) != napi_ok) {
        return nullptr;
    }
    pixels.pixels.release();

    const napi_property_descriptor properties[] = {
        {"width", nullptr, nullptr, nullptr, nullptr, width, napi_default_jsproperty, nullptr},
        {"height", nullptr, nullptr, nullptr, nullptr, height, napi_default_jsproperty, nullptr},
        {"rgba", nullptr, nullptr, nullptr, nullptr, rgba, napi_default_jsproperty, nullptr},
    };
    if (napi_define_properties(env, frame, sizeof(properties) / sizeof(properties[0]), properties) != napi_ok) {
        return nullptr;
    }
    if (durationMs >= 0) {
        napi_value duration;
        if (napi_create_double(env, durationMs, &duration) != napi_ok ||
            napi_set_named_property(env, frame, "durationMs", duration) != napi_ok) {
            return nullptr;
        }
    }
    return frame;
}

/** 统一完成 Promise：若存在挂起 JS 异常则 reject，若结果为空则 resolve 为 `null`，否则 resolve 目标值。 */
void ResolveDecode(napi_env env, napi_deferred deferred, napi_value result = nullptr)
{
    if (!result) {
        bool exceptionPending = false;
        napi_value error;
        if (napi_is_exception_pending(env, &exceptionPending) == napi_ok && exceptionPending &&
            napi_get_and_clear_last_exception(env, &error) == napi_ok) {
            napi_reject_deferred(env, deferred, error);
            return;
        }
        if (napi_get_null(env, &result) != napi_ok) {
            return;
        }
    }
    napi_resolve_deferred(env, deferred, result);
}

/** 创建并投递 NAPI 异步工作项；投递成功后释放 `unique_ptr` 所有权交由 `complete` 回调回收。 */
template<typename Work>
bool QueueWork(napi_env env, std::unique_ptr<Work>& work, const char* name,
               napi_async_execute_callback execute, napi_async_complete_callback complete)
{
    napi_value resource;
    if (napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &resource) != napi_ok ||
        napi_create_async_work(env, nullptr, resource, execute, complete, work.get(), &work->work) != napi_ok) {
        return false;
    }
    if (napi_queue_async_work(env, work->work) != napi_ok) {
        napi_delete_async_work(env, work->work);
        return false;
    }
    work.release();
    return true;
}

/** 将非空 `Decoder` 投递至后台工作线程执行销毁，避免在 ArkTS 主线程阻塞关闭文件与编解码上下文。 */
void DisposeDecoder(napi_env env, Decoder decoder)
{
    if (!decoder) {
        return;
    }
    std::unique_ptr<CloseWork> work(new (std::nothrow) CloseWork);
    if (!work) {
        return;
    }
    work->decoder = std::move(decoder);
    QueueWork(env, work, "Nuwa AVIF animation close", [](napi_env, void* data) {
        static_cast<CloseWork*>(data)->decoder.reset();
    }, [](napi_env env, napi_status, void* data) {
        std::unique_ptr<CloseWork> work(static_cast<CloseWork*>(data));
        napi_delete_async_work(env, work->work);
    });
}

/** 静态单帧解码完成回调（JS 主线程）：构造帧对象并决议 Promise。 */
void CompleteDecode(napi_env env, napi_status status, void* data)
{
    std::unique_ptr<DecodeWork> work(static_cast<DecodeWork*>(data));
    napi_value frame = nullptr;
    if (status == napi_ok && work->frame.pixels) {
        frame = CreateFrame(env, work->frame);
    }
    ResolveDecode(env, work->deferred, frame);
    napi_delete_async_work(env, work->work);
}

/** JS `AvifAnimation` 包装对象的 GC 终结回调：释放原生 `Animation` 结构体。 */
void FinalizeAnimation(napi_env, void* data, void*)
{
    delete static_cast<Animation*>(data);
}

/** 将已解析的多帧 `Decoder` 封装为带 NAPI Type Tag 的 JS `AvifAnimation` 句柄对象。 */
napi_value CreateAnimation(napi_env env, Decoder& decoder)
{
    std::unique_ptr<Animation> animation(new (std::nothrow) Animation);
    if (!animation) {
        return nullptr;
    }
    animation->frameCount = static_cast<uint32_t>(decoder->imageCount);
    const uint32_t playCount = decoder->repetitionCount < 0 ? 0 : static_cast<uint32_t>(decoder->repetitionCount) + 1;
    napi_value handle;
    napi_value frameCountValue;
    napi_value playCountValue;
    if (napi_create_object(env, &handle) != napi_ok ||
        napi_create_uint32(env, animation->frameCount, &frameCountValue) != napi_ok ||
        napi_create_uint32(env, playCount, &playCountValue) != napi_ok) {
        return nullptr;
    }
    const napi_property_descriptor properties[] = {
        {"frameCount", nullptr, nullptr, nullptr, nullptr, frameCountValue, napi_enumerable, nullptr},
        {"playCount", nullptr, nullptr, nullptr, nullptr, playCountValue, napi_enumerable, nullptr},
    };
    if (napi_define_properties(env, handle, sizeof(properties) / sizeof(properties[0]), properties) != napi_ok ||
        napi_type_tag_object(env, handle, &ANIMATION_TYPE_TAG) != napi_ok ||
        napi_wrap(env, handle, animation.get(), FinalizeAnimation, nullptr, nullptr) != napi_ok) {
        return nullptr;
    }
    animation->decoder = std::move(decoder);
    animation.release();
    return handle;
}

/** 打开动图异步任务完成回调（JS 主线程）：包装 `AvifAnimation` 对象并决议 Promise。 */
void CompleteOpenAnimation(napi_env env, napi_status status, void* data)
{
    std::unique_ptr<DecodeWork> work(static_cast<DecodeWork*>(data));
    napi_value animation = nullptr;
    if (status == napi_ok && work->decoder) {
        animation = CreateAnimation(env, work->decoder);
    }
    ResolveDecode(env, work->deferred, animation);
    napi_delete_async_work(env, work->work);
}

/** 校验 `ANIMATION_TYPE_TAG` 并安全解包 JS 句柄对应的原生 `Animation` 指针。 */
Animation* GetAnimation(napi_env env, napi_value handle)
{
    bool tagged = false;
    void* animation = nullptr;
    if (napi_check_object_type_tag(env, handle, &ANIMATION_TYPE_TAG, &tagged) != napi_ok || !tagged ||
        napi_unwrap(env, handle, &animation) != napi_ok) {
        return nullptr;
    }
    return static_cast<Animation*>(animation);
}

/**
 * 动图帧读取完成回调（JS 主线程）：若句柄未关闭则归还 `decoder` 所有权并决议帧数据；
 * 若读取期间已调用 `closeAvifAnimation` 或创建帧失败，则通过 `DisposeDecoder` 异步销毁解码器。
 */
void CompleteReadFrame(napi_env env, napi_status status, void* data)
{
    std::unique_ptr<ReadFrameWork> work(static_cast<ReadFrameWork*>(data));
    napi_value frame = nullptr;
    if (status == napi_ok && !work->animation->closed && work->frame.pixels) {
        frame = CreateFrame(env, work->frame, work->durationMs);
        if (frame) {
            work->animation->decoder = std::move(work->decoder);
        }
    }
    ResolveDecode(env, work->deferred, frame);
    napi_delete_reference(env, work->animationRef);
    napi_delete_async_work(env, work->work);
    DisposeDecoder(env, std::move(work->decoder));
}

/** 校验沙箱绝对路径参数（非空、`< PATH_MAX`、以 `/` 开头、无内嵌 `\0`）并派发基于路径的异步解码任务。 */
napi_value QueueDecodePath(napi_env env, napi_callback_info info, const char* name,
                           napi_async_execute_callback execute, napi_async_complete_callback complete)
{
    napi_deferred deferred;
    napi_value promise;
    if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "Cannot create AVIF decode promise");
        return nullptr;
    }

    size_t argc = 1;
    napi_value path;
    size_t length;
    if (napi_get_cb_info(env, info, &argc, &path, nullptr, nullptr) != napi_ok || argc != 1 ||
        napi_get_value_string_utf8(env, path, nullptr, 0, &length) != napi_ok || length == 0 || length >= PATH_MAX) {
        ResolveDecode(env, deferred);
        return promise;
    }

    std::unique_ptr<DecodeWork> work(new (std::nothrow) DecodeWork);
    size_t copied;
    if (!work || napi_get_value_string_utf8(env, path, work->path, length + 1, &copied) != napi_ok || copied != length ||
        work->path[0] != '/' || std::memchr(work->path, '\0', length) != nullptr) {
        ResolveDecode(env, deferred);
        return promise;
    }

    work->deferred = deferred;
    if (!QueueWork(env, work, name, execute, complete)) {
        ResolveDecode(env, deferred);
    }
    return promise;
}

/** NAPI 导出方法 `decodeAvif(path)`：异步解码首帧静态 AVIF。 */
napi_value DecodeAvif(napi_env env, napi_callback_info info)
{
    return QueueDecodePath(env, info, "Nuwa AVIF decode", Decode, CompleteDecode);
}

/** NAPI 导出方法 `openAvifAnimation(path)`：异步打开多帧 AVIF 动图句柄。 */
napi_value OpenAvifAnimation(napi_env env, napi_callback_info info)
{
    return QueueDecodePath(env, info, "Nuwa AVIF animation open", OpenAnimation, CompleteOpenAnimation);
}

/** NAPI 导出方法 `readAvifAnimationFrame(animation, index)`：独占借用解码器按帧索引异步解码动图帧。 */
napi_value ReadAvifAnimationFrame(napi_env env, napi_callback_info info)
{
    napi_deferred deferred;
    napi_value promise;
    if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "Cannot create AVIF frame promise");
        return nullptr;
    }

    size_t argc = 2;
    napi_value args[2];
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        ResolveDecode(env, deferred);
        return promise;
    }
    auto* animation = GetAnimation(env, args[0]);
    double index;
    if (!animation || !animation->decoder || napi_get_value_double(env, args[1], &index) != napi_ok ||
        !(index >= 0 && index < animation->frameCount) || index != static_cast<uint32_t>(index)) {
        ResolveDecode(env, deferred);
        return promise;
    }

    std::unique_ptr<ReadFrameWork> work(new (std::nothrow) ReadFrameWork);
    if (!work || napi_create_reference(env, args[0], 1, &work->animationRef) != napi_ok) {
        ResolveDecode(env, deferred);
        return promise;
    }
    // Moving the decoder into the worker prevents overlapping reads. The JS reference keeps the handle alive.
    work->decoder = std::move(animation->decoder);
    work->animation = animation;
    work->index = static_cast<uint32_t>(index);
    work->deferred = deferred;
    if (!QueueWork(env, work, "Nuwa AVIF frame read", ReadFrame, CompleteReadFrame)) {
        animation->decoder = std::move(work->decoder);
        napi_delete_reference(env, work->animationRef);
        ResolveDecode(env, deferred);
    }
    return promise;
}

/** NAPI 导出方法 `closeAvifAnimation(animation)`：标记动图已关闭并异步销毁空闲解码器。 */
napi_value CloseAvifAnimation(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value handle;
    if (napi_get_cb_info(env, info, &argc, &handle, nullptr, nullptr) == napi_ok && argc == 1) {
        auto* animation = GetAnimation(env, handle);
        if (animation) {
            animation->closed = true;
            DisposeDecoder(env, std::move(animation->decoder));
        }
    }
    napi_value result;
    return napi_get_undefined(env, &result) == napi_ok ? result : nullptr;
}

/** NAPI 模块导出表初始化入口。 */
napi_value Init(napi_env env, napi_value exports)
{
    const napi_property_descriptor methods[] = {
        {"decodeAvif", nullptr, DecodeAvif, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"openAvifAnimation", nullptr, OpenAvifAnimation, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"readAvifAnimationFrame", nullptr, ReadAvifAnimationFrame, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"closeAvifAnimation", nullptr, CloseAvifAnimation, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    return napi_define_properties(env, exports, sizeof(methods) / sizeof(methods[0]), methods) == napi_ok ? exports : nullptr;
}

napi_module module = {NAPI_MODULE_VERSION, 0, nullptr, Init, "nuwa_avif", nullptr, {nullptr}};

/** 动态库加载构造函数：向 OpenHarmony NAPI 运行时注册 `nuwa_avif` 模块。 */
__attribute__((constructor)) void RegisterNuwaAvif()
{
    napi_module_register(&module);
}

} // namespace
