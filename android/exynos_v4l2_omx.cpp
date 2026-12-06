/*
 * Mainline Linux V4L2 stateful M2M OpenMAX IL Core + Decoder for Exynos 9820 (s5p-mfc-dec).
 * Drop-in replacement for /vendor/lib/libExynosOMX_Core.so (32-bit ARM).
 *
 * Exposes:
 *   OMX.Exynos.avc.dec  (video_decoder.avc  -> V4L2_PIX_FMT_H264)
 *   OMX.Exynos.hevc.dec (video_decoder.hevc -> V4L2_PIX_FMT_HEVC)
 *   OMX.Exynos.vp8.dec  (video_decoder.vp8  -> V4L2_PIX_FMT_VP8)
 *   OMX.Exynos.vp9.dec  (video_decoder.vp9  -> V4L2_PIX_FMT_VP9)
 */
#define LOG_TAG "ExynosV4L2OMX"

#include <OMX_Component.h>
#include <OMX_Core.h>
#include <OMX_IndexExt.h>
#include <OMX_IVCommon.h>
#include <OMX_Video.h>
#include <OMX_VideoExt.h>

#include <android/log.h>
#include <cros_gralloc_handle.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/dma-buf.h>
#include <linux/videodev2.h>
#include <nativebase/nativebase.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#define ALOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define ALOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define ALOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

#ifndef V4L2_PIX_FMT_HEVC
#define V4L2_PIX_FMT_HEVC v4l2_fourcc('H', 'E', 'V', 'C')
#endif
#ifndef V4L2_PIX_FMT_VP9
#define V4L2_PIX_FMT_VP9 v4l2_fourcc('V', 'P', '9', '0')
#endif

static constexpr OMX_U32 kPortInput = 0;
static constexpr OMX_U32 kPortOutput = 1;
static constexpr OMX_U32 kInputBufSize = 2 * 1024 * 1024;
static constexpr OMX_U32 kInputBufCount = 6;
static constexpr OMX_U32 kDefaultOutputBufCount = 8;

// Android OMX extension indices
enum {
    kIndexEnableAndroidNativeBuffers = 0x7F000100,
    kIndexGetAndroidNativeBufferUsage = 0x7F000101,
    kIndexUseAndroidNativeBuffer = 0x7F000102,
    kIndexStoreMetaDataInBuffers = 0x7F000103,
    kIndexStoreANWBufferInMetadata = 0x7F000104,
    kIndexPrepareForAdaptivePlayback = 0x7F000105,
};

static constexpr uint32_t kHalPixelFormatYCbCr420_888 = 0x23;
static constexpr uint32_t kMetadataBufferTypeANWBuffer = 2;

struct EnableAndroidNativeBuffersParams {
    OMX_U32 nSize;
    OMX_VERSIONTYPE nVersion;
    OMX_U32 nPortIndex;
    OMX_BOOL enable;
};

struct GetAndroidNativeBufferUsageParams {
    OMX_U32 nSize;
    OMX_VERSIONTYPE nVersion;
    OMX_U32 nPortIndex;
    OMX_U32 nUsage;
};

struct UseAndroidNativeBufferParams {
    OMX_U32 nSize;
    OMX_VERSIONTYPE nVersion;
    OMX_U32 nPortIndex;
    OMX_PTR pAppPrivate;
    OMX_BUFFERHEADERTYPE **bufferHeader;
    void *const *nativeBuffer; // const sp<ANativeWindowBuffer>&
};

struct StoreMetaDataInBuffersParams {
    OMX_U32 nSize;
    OMX_VERSIONTYPE nVersion;
    OMX_U32 nPortIndex;
    OMX_BOOL bStoreMetaData;
};

struct PrepareForAdaptivePlaybackParams {
    OMX_U32 nSize;
    OMX_VERSIONTYPE nVersion;
    OMX_U32 nPortIndex;
    OMX_BOOL bEnable;
    OMX_U32 nMaxFrameWidth;
    OMX_U32 nMaxFrameHeight;
};

struct VideoNativeMetadata {
    uint32_t eType;
    void *pBuffer; // ANativeWindowBuffer* (== AHardwareBuffer*)
    int32_t nFenceFd;
};

struct CodecInfo {
    const char *name;
    const char *role;
    OMX_VIDEO_CODINGTYPE coding;
    uint32_t v4l2_fourcc;
};

static const CodecInfo kCodecs[] = {
    {"OMX.Exynos.avc.dec",  "video_decoder.avc",  OMX_VIDEO_CodingAVC,  V4L2_PIX_FMT_H264},
    {"OMX.Exynos.hevc.dec", "video_decoder.hevc", OMX_VIDEO_CodingHEVC, V4L2_PIX_FMT_HEVC},
    {"OMX.Exynos.vp8.dec",  "video_decoder.vp8",  OMX_VIDEO_CodingVP8,  V4L2_PIX_FMT_VP8},
    {"OMX.Exynos.vp9.dec",  "video_decoder.vp9",  OMX_VIDEO_CodingVP9,  V4L2_PIX_FMT_VP9},
};

static constexpr size_t kNumCodecs = sizeof(kCodecs) / sizeof(kCodecs[0]);

static uint32_t align_up(uint32_t v, uint32_t a) {
    return (v + a - 1) & ~(a - 1);
}

static std::string find_mfc_dec_device() {
    char path[128], name[128];
    for (int i = 0; i < 16; ++i) {
        snprintf(path, sizeof(path), "/sys/class/video4linux/video%d/name", i);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        if (fgets(name, sizeof(name), f)) {
            fclose(f);
            if (strncmp(name, "s5p-mfc-dec", 11) == 0) {
                snprintf(path, sizeof(path), "/dev/video%d", i);
                return std::string(path);
            }
        } else {
            fclose(f);
        }
    }
    return "/dev/video0";
}

struct V4L2PlaneMap {
    void *addr = nullptr;
    size_t len = 0;
};

struct V4L2Buf {
    std::vector<V4L2PlaneMap> planes;
    bool queued = false;
    OMX_BUFFERHEADERTYPE *omx_in = nullptr;
};

struct CmdItem {
    OMX_COMMANDTYPE cmd;
    OMX_U32 param;
};

struct V4L2DecoderComp {
    OMX_COMPONENTTYPE omx{};
    const CodecInfo *info = nullptr;
    OMX_CALLBACKTYPE cb{};
    OMX_PTR app_data = nullptr;

    std::mutex lock;
    std::condition_variable cv;
    OMX_STATETYPE state = OMX_StateLoaded;
    OMX_STATETYPE target_state = OMX_StateLoaded;
    bool stop_worker = false;
    std::thread worker;

    // Port definitions
    OMX_PARAM_PORTDEFINITIONTYPE port_def[2]{};
    bool port_enabled[2] = {true, true};
    bool port_populated[2] = {false, false};
    std::vector<OMX_BUFFERHEADERTYPE *> port_bufs[2];
    bool port_disabling[2] = {false, false};
    bool port_enabling[2] = {false, false};

    // Queues from client
    std::deque<CmdItem> cmd_queue;
    std::deque<OMX_BUFFERHEADERTYPE *> in_queue;
    std::deque<OMX_BUFFERHEADERTYPE *> out_queue;
    std::vector<uint8_t> csd_cache;

    // Crop & Android ANW buffer mode
    OMX_U32 crop_left = 0, crop_top = 0, crop_width = 1280, crop_height = 720;
    bool native_buffers_enabled = false;
    bool meta_mode_output = false;

    // V4L2 state
    int fd = -1;
    bool out_stream_on = false;
    bool cap_stream_on = false;
    bool head_parsed = false;
    bool input_queued_once = false;
    bool waiting_port_reconfig = false;
    uint32_t decoded_frames = 0;
    bool eos_sent = false;
    bool eos_delivered = false;
    uint32_t v4l2_cap_w = 1280, v4l2_cap_h = 720;
    uint32_t v4l2_y_stride = 1280, v4l2_uv_stride = 1280;
    uint32_t v4l2_min_cap_bufs = 4;
    std::vector<V4L2Buf> v4l2_out_bufs;
    std::vector<V4L2Buf> v4l2_cap_bufs;

    V4L2DecoderComp(const CodecInfo *ci) : info(ci) {
        init_ports();
    }

    ~V4L2DecoderComp() {
        stop_and_join();
        close_v4l2();
    }

    void signal_worker() {
        cv.notify_all();
    }

    void init_ports() {
        memset(port_def, 0, sizeof(port_def));
        for (int p = 0; p < 2; ++p) {
            port_def[p].nSize = sizeof(OMX_PARAM_PORTDEFINITIONTYPE);
            port_def[p].nVersion.s.nVersionMajor = 1;
            port_def[p].nVersion.s.nVersionMinor = 0;
            port_def[p].nPortIndex = p;
            port_def[p].eDomain = OMX_PortDomainVideo;
            port_def[p].bEnabled = OMX_TRUE;
            port_def[p].bPopulated = OMX_FALSE;
            port_def[p].format.video.nFrameWidth = 1280;
            port_def[p].format.video.nFrameHeight = 720;
            port_def[p].format.video.nStride = 1280;
            port_def[p].format.video.nSliceHeight = 720;
            port_def[p].format.video.xFramerate = 30 << 16;
        }
        port_def[0].eDir = OMX_DirInput;
        port_def[0].nBufferCountMin = 4;
        port_def[0].nBufferCountActual = kInputBufCount;
        port_def[0].nBufferSize = kInputBufSize;
        port_def[0].format.video.eCompressionFormat = info->coding;
        port_def[0].format.video.eColorFormat = OMX_COLOR_FormatUnused;

        port_def[1].eDir = OMX_DirOutput;
        port_def[1].nBufferCountMin = 4;
        port_def[1].nBufferCountActual = kDefaultOutputBufCount;
        port_def[1].format.video.eCompressionFormat = OMX_VIDEO_CodingUnused;
        port_def[1].format.video.eColorFormat = OMX_COLOR_FormatYUV420SemiPlanar;
        update_output_buf_size();
    }

    void update_output_buf_size() {
        uint32_t stride = align_up(port_def[1].format.video.nFrameWidth, 16);
        uint32_t slice = align_up(port_def[1].format.video.nFrameHeight, 16);
        port_def[1].format.video.nStride = stride;
        port_def[1].format.video.nSliceHeight = slice;
        port_def[1].nBufferSize = stride * slice * 3 / 2;
    }

    void start_worker() {
        if (!worker.joinable()) {
            stop_worker = false;
            worker = std::thread(&V4L2DecoderComp::worker_loop, this);
        }
    }

    void stop_and_join() {
        {
            std::lock_guard<std::mutex> g(lock);
            stop_worker = true;
            signal_worker();
        }
        if (worker.joinable()) worker.join();
    }

    void unmap_bufs(std::vector<V4L2Buf> &bufs) {
        for (auto &b : bufs) {
            for (auto &p : b.planes) {
                if (p.addr && p.addr != MAP_FAILED) munmap(p.addr, p.len);
            }
            b.planes.clear();
        }
        bufs.clear();
    }

    void stop_cap_stream() {
        if (fd >= 0 && cap_stream_on) {
            enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            ioctl(fd, VIDIOC_STREAMOFF, &type);
            cap_stream_on = false;
        }
        unmap_bufs(v4l2_cap_bufs);
        if (fd >= 0) {
            struct v4l2_requestbuffers req{};
            req.count = 0;
            req.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            req.memory = V4L2_MEMORY_MMAP;
            ioctl(fd, VIDIOC_REQBUFS, &req);
        }
    }

    void stop_out_stream() {
        if (fd >= 0 && out_stream_on) {
            enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
            ioctl(fd, VIDIOC_STREAMOFF, &type);
            out_stream_on = false;
        }
        unmap_bufs(v4l2_out_bufs);
        if (fd >= 0) {
            struct v4l2_requestbuffers req{};
            req.count = 0;
            req.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
            req.memory = V4L2_MEMORY_MMAP;
            ioctl(fd, VIDIOC_REQBUFS, &req);
        }
    }

    void close_v4l2() {
        stop_cap_stream();
        stop_out_stream();
        if (fd >= 0) {
            close(fd);
            fd = -1;
        }
        head_parsed = false;
        input_queued_once = false;
        waiting_port_reconfig = false;
        eos_sent = false;
        eos_delivered = false;
    }

    bool open_v4l2_locked() {
        if (fd >= 0) return true;
        std::string dev = find_mfc_dec_device();
        fd = open(dev.c_str(), O_RDWR | O_NONBLOCK);
        if (fd < 0) {
            ALOGE("Failed to open %s: %s (%d)", dev.c_str(), strerror(errno), errno);
            return false;
        }

        // Subscribe to SOURCE_CHANGE and EOS events
        struct v4l2_event_subscription sub{};
        sub.type = V4L2_EVENT_SOURCE_CHANGE;
        ioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &sub);
        memset(&sub, 0, sizeof(sub));
        sub.type = V4L2_EVENT_EOS;
        ioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &sub);

        // Set OUTPUT format (compressed bitstream)
        struct v4l2_format fmt{};
        fmt.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
        fmt.fmt.pix_mp.pixelformat = info->v4l2_fourcc;
        fmt.fmt.pix_mp.num_planes = 1;
        fmt.fmt.pix_mp.plane_fmt[0].sizeimage = kInputBufSize;
        if (ioctl(fd, VIDIOC_S_FMT, &fmt) < 0) {
            ALOGE("VIDIOC_S_FMT(OUTPUT, %.4s) failed: %s",
                  (char *)&info->v4l2_fourcc, strerror(errno));
            close_v4l2();
            return false;
        }

        // Set preferred CAPTURE format (linear 2-plane NV12M)
        memset(&fmt, 0, sizeof(fmt));
        fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        fmt.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12M;
        fmt.fmt.pix_mp.num_planes = 2;
        if (ioctl(fd, VIDIOC_S_FMT, &fmt) < 0) {
            ALOGW("VIDIOC_S_FMT(CAPTURE, NV12M) pre-header returned %s (will retry post-header)",
                  strerror(errno));
        }

        // Request & mmap OUTPUT buffers
        struct v4l2_requestbuffers req{};
        req.count = kInputBufCount;
        req.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
        req.memory = V4L2_MEMORY_MMAP;
        if (ioctl(fd, VIDIOC_REQBUFS, &req) < 0 || req.count == 0) {
            ALOGE("VIDIOC_REQBUFS(OUTPUT) failed: %s", strerror(errno));
            close_v4l2();
            return false;
        }

        v4l2_out_bufs.resize(req.count);
        for (uint32_t i = 0; i < req.count; ++i) {
            struct v4l2_plane planes[1]{};
            struct v4l2_buffer buf{};
            buf.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
            buf.memory = V4L2_MEMORY_MMAP;
            buf.index = i;
            buf.length = 1;
            buf.m.planes = planes;
            if (ioctl(fd, VIDIOC_QUERYBUF, &buf) < 0) {
                ALOGE("QUERYBUF(OUTPUT %u) failed: %s", i, strerror(errno));
                close_v4l2();
                return false;
            }
            void *p = mmap(nullptr, planes[0].length, PROT_READ | PROT_WRITE, MAP_SHARED,
                           fd, planes[0].m.mem_offset);
            if (p == MAP_FAILED) {
                ALOGE("mmap(OUTPUT %u) failed: %s", i, strerror(errno));
                close_v4l2();
                return false;
            }
            v4l2_out_bufs[i].planes.push_back({p, planes[0].length});
        }

        enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
        if (ioctl(fd, VIDIOC_STREAMON, &type) < 0) {
            ALOGE("STREAMON(OUTPUT) failed: %s", strerror(errno));
            close_v4l2();
            return false;
        }
        out_stream_on = true;
        ALOGI("Opened %s for %s (OUTPUT %zu bufs streaming)",
              dev.c_str(), info->name, v4l2_out_bufs.size());
        return true;
    }

    bool setup_capture_locked() {
        stop_cap_stream();

        struct v4l2_format fmt{};
        fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        if (ioctl(fd, VIDIOC_G_FMT, &fmt) < 0) {
            return false;
        }

        // Ensure linear NV12M
        if (fmt.fmt.pix_mp.pixelformat != V4L2_PIX_FMT_NV12M) {
            fmt.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12M;
            fmt.fmt.pix_mp.num_planes = 2;
            if (ioctl(fd, VIDIOC_S_FMT, &fmt) < 0) {
                ALOGE("VIDIOC_S_FMT(CAPTURE, NV12M) post-header failed: %s", strerror(errno));
                return false;
            }
            if (ioctl(fd, VIDIOC_G_FMT, &fmt) < 0) return false;
        }

        v4l2_cap_w = fmt.fmt.pix_mp.width;
        v4l2_cap_h = fmt.fmt.pix_mp.height;
        v4l2_y_stride = fmt.fmt.pix_mp.plane_fmt[0].bytesperline;
        v4l2_uv_stride = fmt.fmt.pix_mp.plane_fmt[1].bytesperline;

        struct v4l2_selection sel{};
        sel.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        sel.target = V4L2_SEL_TGT_COMPOSE;
        if (ioctl(fd, VIDIOC_G_SELECTION, &sel) == 0 && sel.r.width > 0 && sel.r.height > 0) {
            crop_left = sel.r.left;
            crop_top = sel.r.top;
            crop_width = sel.r.width;
            crop_height = sel.r.height;
        } else {
            crop_left = 0;
            crop_top = 0;
            crop_width = v4l2_cap_w;
            crop_height = v4l2_cap_h;
        }

        struct v4l2_control ctrl{};
        ctrl.id = V4L2_CID_MIN_BUFFERS_FOR_CAPTURE;
        v4l2_min_cap_bufs = 4;
        if (ioctl(fd, VIDIOC_G_CTRL, &ctrl) == 0 && ctrl.value > 0) {
            v4l2_min_cap_bufs = (uint32_t)ctrl.value;
        }

        uint32_t cap_count = std::min<uint32_t>(v4l2_min_cap_bufs + 4, 24);
        struct v4l2_requestbuffers req{};
        req.count = cap_count;
        req.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        req.memory = V4L2_MEMORY_MMAP;
#ifndef V4L2_MEMORY_FLAG_NON_COHERENT
#define V4L2_MEMORY_FLAG_NON_COHERENT (1 << 0)
#endif
        req.flags = V4L2_MEMORY_FLAG_NON_COHERENT;
        if (ioctl(fd, VIDIOC_REQBUFS, &req) < 0 || req.count == 0) {
            req.flags = 0;
            if (ioctl(fd, VIDIOC_REQBUFS, &req) < 0 || req.count == 0) {
                ALOGE("VIDIOC_REQBUFS(CAPTURE %u) failed: %s", cap_count, strerror(errno));
                return false;
            }
        }

        v4l2_cap_bufs.resize(req.count);
        for (uint32_t i = 0; i < req.count; ++i) {
            struct v4l2_plane planes[2]{};
            struct v4l2_buffer buf{};
            buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            buf.memory = V4L2_MEMORY_MMAP;
            buf.index = i;
            buf.length = 2;
            buf.m.planes = planes;
            if (ioctl(fd, VIDIOC_QUERYBUF, &buf) < 0) {
                ALOGE("QUERYBUF(CAPTURE %u) failed: %s", i, strerror(errno));
                stop_cap_stream();
                return false;
            }
            for (int p = 0; p < 2; ++p) {
                void *addr = mmap(nullptr, planes[p].length, PROT_READ | PROT_WRITE, MAP_SHARED,
                                  fd, planes[p].m.mem_offset);
                if (addr == MAP_FAILED) {
                    ALOGE("mmap(CAPTURE %u plane %d) failed: %s", i, p, strerror(errno));
                    stop_cap_stream();
                    return false;
                }
                v4l2_cap_bufs[i].planes.push_back({addr, planes[p].length});
            }
            if (ioctl(fd, VIDIOC_QBUF, &buf) < 0) {
                ALOGE("QBUF(CAPTURE %u) failed: %s", i, strerror(errno));
                stop_cap_stream();
                return false;
            }
            v4l2_cap_bufs[i].queued = true;
        }

        enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        if (ioctl(fd, VIDIOC_STREAMON, &type) < 0) {
            ALOGE("STREAMON(CAPTURE) failed: %s", strerror(errno));
            stop_cap_stream();
            return false;
        }
        cap_stream_on = true;
        head_parsed = true;

        bool changed = (port_def[1].format.video.nFrameWidth != crop_width ||
                        port_def[1].format.video.nFrameHeight != crop_height ||
                        port_def[1].nBufferCountMin < v4l2_min_cap_bufs);
        port_def[1].format.video.nFrameWidth = crop_width;
        port_def[1].format.video.nFrameHeight = crop_height;
        port_def[1].nBufferCountMin = std::max<OMX_U32>(4, v4l2_min_cap_bufs);
        if (port_def[1].nBufferCountActual < port_def[1].nBufferCountMin)
            port_def[1].nBufferCountActual = port_def[1].nBufferCountMin + 2;
        update_output_buf_size();

        ALOGI("MFC header parsed: %ux%u (coded %ux%u, stride Y=%u UV=%u, bufs=%u, changed=%d)",
              crop_width, crop_height, v4l2_cap_w, v4l2_cap_h,
              v4l2_y_stride, v4l2_uv_stride, req.count, (int)changed);

        if (changed) {
            waiting_port_reconfig = true;
            if (cb.EventHandler) {
                lock.unlock();
                cb.EventHandler(&omx, app_data, OMX_EventPortSettingsChanged, kPortOutput, 0, nullptr);
                lock.lock();
            }
        }
        return true;
    }

    void check_state_transitions_locked() {
        if (port_disabling[0] && port_bufs[0].empty()) {
            port_disabling[0] = false;
            port_enabled[0] = false;
            port_def[0].bEnabled = OMX_FALSE;
            port_def[0].bPopulated = OMX_FALSE;
            if (cb.EventHandler) {
                lock.unlock();
                cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandPortDisable, 0, nullptr);
                lock.lock();
            }
        }
        if (port_disabling[1] && port_bufs[1].empty()) {
            port_disabling[1] = false;
            port_enabled[1] = false;
            port_def[1].bEnabled = OMX_FALSE;
            port_def[1].bPopulated = OMX_FALSE;
            if (cb.EventHandler) {
                lock.unlock();
                cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandPortDisable, 1, nullptr);
                lock.lock();
            }
        }
        if (port_enabling[0] && port_bufs[0].size() >= port_def[0].nBufferCountActual) {
            port_enabling[0] = false;
            port_enabled[0] = true;
            port_def[0].bEnabled = OMX_TRUE;
            port_def[0].bPopulated = OMX_TRUE;
            if (cb.EventHandler) {
                lock.unlock();
                cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandPortEnable, 0, nullptr);
                lock.lock();
            }
        }
        if (port_enabling[1] && port_bufs[1].size() >= port_def[1].nBufferCountActual) {
            port_enabling[1] = false;
            port_enabled[1] = true;
            port_def[1].bEnabled = OMX_TRUE;
            port_def[1].bPopulated = OMX_TRUE;
            waiting_port_reconfig = false;
            if (cb.EventHandler) {
                lock.unlock();
                cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandPortEnable, 1, nullptr);
                lock.lock();
            }
        }

        if (state == OMX_StateLoaded && target_state == OMX_StateIdle) {
            bool p0_ok = !port_enabled[0] || port_bufs[0].size() >= port_def[0].nBufferCountActual;
            bool p1_ok = !port_enabled[1] || port_bufs[1].size() >= port_def[1].nBufferCountActual;
            if (p0_ok && p1_ok) {
                state = OMX_StateIdle;
                if (cb.EventHandler) {
                    lock.unlock();
                    cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandStateSet, OMX_StateIdle, nullptr);
                    lock.lock();
                }
            }
        } else if (state == OMX_StateIdle && target_state == OMX_StateLoaded) {
            if (port_bufs[0].empty() && port_bufs[1].empty()) {
                close_v4l2();
                state = OMX_StateLoaded;
                if (cb.EventHandler) {
                    lock.unlock();
                    cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandStateSet, OMX_StateLoaded, nullptr);
                    lock.lock();
                }
            }
        }
    }

    void flush_port_locked(OMX_U32 port) {
        if (port == kPortInput || port == OMX_ALL) {
            std::deque<OMX_BUFFERHEADERTYPE *> to_ret;
            to_ret.swap(in_queue);
            for (auto &b : v4l2_out_bufs) {
                if (b.omx_in) {
                    to_ret.push_back(b.omx_in);
                    b.omx_in = nullptr;
                }
            }
            if (fd >= 0 && out_stream_on) {
                enum v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
                ioctl(fd, VIDIOC_STREAMOFF, &t);
                for (auto &b : v4l2_out_bufs) b.queued = false;
                ioctl(fd, VIDIOC_STREAMON, &t);
            }
            eos_sent = false;
            lock.unlock();
            for (auto *h : to_ret) {
                h->nFilledLen = 0;
                if (cb.EmptyBufferDone) cb.EmptyBufferDone(&omx, app_data, h);
            }
            lock.lock();
        }
        if (port == kPortOutput || port == OMX_ALL) {
            std::deque<OMX_BUFFERHEADERTYPE *> to_ret;
            to_ret.swap(out_queue);
            if (fd >= 0 && cap_stream_on) {
                enum v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
                ioctl(fd, VIDIOC_STREAMOFF, &t);
                for (uint32_t i = 0; i < v4l2_cap_bufs.size(); ++i) {
                    struct v4l2_plane planes[2]{};
                    struct v4l2_buffer buf{};
                    buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
                    buf.memory = V4L2_MEMORY_MMAP;
                    buf.index = i;
                    buf.length = 2;
                    buf.m.planes = planes;
                    if (ioctl(fd, VIDIOC_QBUF, &buf) == 0) v4l2_cap_bufs[i].queued = true;
                }
                ioctl(fd, VIDIOC_STREAMON, &t);
                if (eos_sent || eos_delivered) {
                    struct v4l2_decoder_cmd dcmd{};
                    dcmd.cmd = V4L2_DEC_CMD_START;
                    ioctl(fd, VIDIOC_DECODER_CMD, &dcmd);
                }
            }
            eos_delivered = false;
            lock.unlock();
            for (auto *h : to_ret) {
                if (meta_mode_output && h->pBuffer && h->nAllocLen >= sizeof(VideoNativeMetadata)) {
                    auto *m = reinterpret_cast<VideoNativeMetadata *>(h->pBuffer);
                    if (m->eType == kMetadataBufferTypeANWBuffer && m->nFenceFd >= 0) {
                        close(m->nFenceFd);
                        m->nFenceFd = -1;
                    }
                }
                h->nFilledLen = 0;
                if (cb.FillBufferDone) cb.FillBufferDone(&omx, app_data, h);
            }
            lock.lock();
        }
    }

    void process_commands_locked() {
        while (!cmd_queue.empty()) {
            CmdItem item = cmd_queue.front();
            cmd_queue.pop_front();
            if (item.cmd == OMX_CommandStateSet) {
                OMX_STATETYPE ns = (OMX_STATETYPE)item.param;
                target_state = ns;
                if (ns == OMX_StateExecuting) {
                    open_v4l2_locked();
                    state = OMX_StateExecuting;
                    if (cb.EventHandler) {
                        lock.unlock();
                        cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandStateSet, OMX_StateExecuting, nullptr);
                        lock.lock();
                    }
                } else if (ns == OMX_StatePause) {
                    state = OMX_StatePause;
                    if (cb.EventHandler) {
                        lock.unlock();
                        cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandStateSet, OMX_StatePause, nullptr);
                        lock.lock();
                    }
                } else if (ns == OMX_StateIdle) {
                    if (state == OMX_StateExecuting || state == OMX_StatePause) {
                        flush_port_locked(OMX_ALL);
                        close_v4l2();
                        state = OMX_StateIdle;
                        if (cb.EventHandler) {
                            lock.unlock();
                            cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandStateSet, OMX_StateIdle, nullptr);
                            lock.lock();
                        }
                    } else {
                        check_state_transitions_locked();
                    }
                } else if (ns == OMX_StateLoaded) {
                    check_state_transitions_locked();
                }
            } else if (item.cmd == OMX_CommandFlush) {
                flush_port_locked(item.param);
                if (cb.EventHandler) {
                    lock.unlock();
                    if (item.param == OMX_ALL) {
                        cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandFlush, 0, nullptr);
                        cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandFlush, 1, nullptr);
                    } else {
                        cb.EventHandler(&omx, app_data, OMX_EventCmdComplete, OMX_CommandFlush, item.param, nullptr);
                    }
                    lock.lock();
                }
            } else if (item.cmd == OMX_CommandPortDisable) {
                OMX_U32 p = item.param;
                if (p < 2) {
                    port_disabling[p] = true;
                    flush_port_locked(p);
                    check_state_transitions_locked();
                }
            } else if (item.cmd == OMX_CommandPortEnable) {
                OMX_U32 p = item.param;
                if (p < 2) {
                    port_enabling[p] = true;
                    port_enabled[p] = true;
                    port_def[p].bEnabled = OMX_TRUE;
                    check_state_transitions_locked();
                }
            }
        }
    }

    void feed_v4l2_input_locked() {
        if (fd < 0 || !out_stream_on || state != OMX_StateExecuting) return;
        while (!in_queue.empty()) {
            // Find free V4L2 OUTPUT buffer
            int idx = -1;
            for (size_t i = 0; i < v4l2_out_bufs.size(); ++i) {
                if (!v4l2_out_bufs[i].queued) {
                    idx = (int)i;
                    break;
                }
            }
            if (idx < 0) break;

            OMX_BUFFERHEADERTYPE *hdr = in_queue.front();
            in_queue.pop_front();

            // Cache CSD (SPS/PPS) and prepend to first actual frame
            if ((hdr->nFlags & OMX_BUFFERFLAG_CODECCONFIG) && hdr->nFilledLen > 0) {
                const uint8_t *src = hdr->pBuffer + hdr->nOffset;
                csd_cache.insert(csd_cache.end(), src, src + hdr->nFilledLen);
                hdr->nFilledLen = 0;
                lock.unlock();
                if (cb.EmptyBufferDone) cb.EmptyBufferDone(&omx, app_data, hdr);
                lock.lock();
                continue;
            }

            bool is_eos = (hdr->nFlags & OMX_BUFFERFLAG_EOS) != 0;
            size_t total = csd_cache.size() + hdr->nFilledLen;
            if (total == 0 && is_eos) {
                struct v4l2_decoder_cmd dcmd{};
                dcmd.cmd = V4L2_DEC_CMD_STOP;
                ioctl(fd, VIDIOC_DECODER_CMD, &dcmd);
                eos_sent = true;
                hdr->nFilledLen = 0;
                lock.unlock();
                if (cb.EmptyBufferDone) cb.EmptyBufferDone(&omx, app_data, hdr);
                lock.lock();
                continue;
            }

            size_t max_len = v4l2_out_bufs[idx].planes[0].len;
            if (total > max_len) total = max_len;
            uint8_t *dst = (uint8_t *)v4l2_out_bufs[idx].planes[0].addr;
            size_t pos = 0;
            if (!csd_cache.empty()) {
                size_t c = std::min(csd_cache.size(), total);
                memcpy(dst, csd_cache.data(), c);
                pos += c;
                csd_cache.clear();
            }
            if (hdr->nFilledLen > 0 && pos < total) {
                size_t c = std::min<size_t>(hdr->nFilledLen, total - pos);
                memcpy(dst + pos, hdr->pBuffer + hdr->nOffset, c);
                pos += c;
            }

            struct v4l2_plane plane{};
            plane.bytesused = (uint32_t)pos;
            plane.length = (uint32_t)max_len;
            struct v4l2_buffer buf{};
            buf.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
            buf.memory = V4L2_MEMORY_MMAP;
            buf.index = (uint32_t)idx;
            buf.length = 1;
            buf.m.planes = &plane;
            int64_t pts = hdr->nTimeStamp;
            if (pts < 0) pts = 0;
            buf.timestamp.tv_sec = (long)(pts / 1000000LL);
            buf.timestamp.tv_usec = (long)(pts % 1000000LL);

            if (ioctl(fd, VIDIOC_QBUF, &buf) == 0) {
                v4l2_out_bufs[idx].queued = true;
                v4l2_out_bufs[idx].omx_in = nullptr;
                input_queued_once = true;
                if (is_eos) {
                    struct v4l2_decoder_cmd dcmd{};
                    dcmd.cmd = V4L2_DEC_CMD_STOP;
                    ioctl(fd, VIDIOC_DECODER_CMD, &dcmd);
                    eos_sent = true;
                }
            } else {
                ALOGE("QBUF(OUTPUT %d, %zu bytes) failed: %s", idx, pos, strerror(errno));
            }
            hdr->nFilledLen = 0;
            lock.unlock();
            if (cb.EmptyBufferDone) cb.EmptyBufferDone(&omx, app_data, hdr);
            lock.lock();
        }
    }

    void drain_v4l2_locked() {
        if (fd < 0) return;

        // 1. Dequeue V4L2 events (SOURCE_CHANGE / EOS)
        struct v4l2_event ev{};
        while (ioctl(fd, VIDIOC_DQEVENT, &ev) == 0) {
            if (ev.type == V4L2_EVENT_SOURCE_CHANGE) {
                setup_capture_locked();
            } else if (ev.type == V4L2_EVENT_EOS) {
                if (!eos_delivered && !out_queue.empty()) {
                    OMX_BUFFERHEADERTYPE *oh = out_queue.front();
                    out_queue.pop_front();
                    oh->nFilledLen = 0;
                    oh->nOffset = 0;
                    oh->nFlags = OMX_BUFFERFLAG_EOS;
                    eos_delivered = true;
                    lock.unlock();
                    if (cb.FillBufferDone) cb.FillBufferDone(&omx, app_data, oh);
                    lock.lock();
                }
            }
        }

        // If header parsed without event, try setup_capture ONLY after real input was queued
        if (!head_parsed && out_stream_on && input_queued_once) {
            struct v4l2_format fmt{};
            fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            if (ioctl(fd, VIDIOC_G_FMT, &fmt) == 0 && fmt.fmt.pix_mp.width > 0 && fmt.fmt.pix_mp.height > 0) {
                setup_capture_locked();
            }
        }

        // 2. Dequeue finished OUTPUT buffers
        while (out_stream_on) {
            struct v4l2_plane plane{};
            struct v4l2_buffer buf{};
            buf.type = V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE;
            buf.memory = V4L2_MEMORY_MMAP;
            buf.length = 1;
            buf.m.planes = &plane;
            if (ioctl(fd, VIDIOC_DQBUF, &buf) < 0) break;
            if (buf.index < v4l2_out_bufs.size()) {
                v4l2_out_bufs[buf.index].queued = false;
            }
        }

        // 3. Dequeue decoded CAPTURE frames and copy NV12M -> OMX NV12
        while (cap_stream_on && !waiting_port_reconfig && !out_queue.empty() && state == OMX_StateExecuting) {
            struct v4l2_plane planes[2]{};
            struct v4l2_buffer buf{};
            buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            buf.memory = V4L2_MEMORY_MMAP;
            buf.length = 2;
            buf.m.planes = planes;
            if (ioctl(fd, VIDIOC_DQBUF, &buf) < 0) break;

            uint32_t idx = buf.index;
            v4l2_cap_bufs[idx].queued = false;

            bool last = (buf.flags & V4L2_BUF_FLAG_LAST) != 0;
            bool err_frame = (buf.flags & V4L2_BUF_FLAG_ERROR) != 0;
            if (err_frame && !last) {
                // Re-queue corrupted capture buffer without displaying garbage
                struct v4l2_plane qplanes[2]{};
                struct v4l2_buffer qbuf{};
                qbuf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
                qbuf.memory = V4L2_MEMORY_MMAP;
                qbuf.index = idx;
                qbuf.length = 2;
                qbuf.m.planes = qplanes;
                if (ioctl(fd, VIDIOC_QBUF, &qbuf) == 0) v4l2_cap_bufs[idx].queued = true;
                continue;
            }
            if (planes[0].bytesused > 0) {
                OMX_BUFFERHEADERTYPE *oh = out_queue.front();
                out_queue.pop_front();

                const uint8_t *src_y = (const uint8_t *)v4l2_cap_bufs[idx].planes[0].addr + planes[0].data_offset;
                const uint8_t *src_uv = (const uint8_t *)v4l2_cap_bufs[idx].planes[1].addr + planes[1].data_offset;
                uint32_t w = crop_width;
                uint32_t h = crop_height;
                uint32_t c_left = crop_left;
                uint32_t c_top = crop_top;
                uint32_t sy_stride = v4l2_y_stride;
                uint32_t suv_stride = v4l2_uv_stride;

                const ANativeWindowBuffer *anw = nullptr;
                int32_t fence_fd = -1;
                VideoNativeMetadata *meta = nullptr;
                if (meta_mode_output && oh->pBuffer && oh->nAllocLen >= sizeof(VideoNativeMetadata)) {
                    meta = reinterpret_cast<VideoNativeMetadata *>(oh->pBuffer);
                    if (meta->eType == kMetadataBufferTypeANWBuffer && meta->pBuffer) {
                        anw = reinterpret_cast<const ANativeWindowBuffer *>(meta->pBuffer);
                        fence_fd = meta->nFenceFd;
                        meta->nFenceFd = -1;
                    }
                } else if (native_buffers_enabled && oh->pOutputPortPrivate) {
                    anw = reinterpret_cast<const ANativeWindowBuffer *>(oh->pOutputPortPrivate);
                }

                if (anw && anw->handle) {
                    // Release lock during fence wait, mmap, sync, and memcpy so ACodec never stalls!
                    lock.unlock();
                    if (fence_fd >= 0) {
                        struct pollfd pf{fence_fd, POLLIN, 0};
                        poll(&pf, 1, 50);
                        close(fence_fd);
                    }
                    auto *hnd = reinterpret_cast<const struct cros_gralloc_handle *>(anw->handle);
                    uint32_t cw = std::min(w, hnd->width > 0 ? hnd->width : (uint32_t)anw->width);
                    uint32_t ch = std::min(h, hnd->height > 0 ? hnd->height : (uint32_t)anw->height);
                    int y_fd = hnd->fds[0];
                    size_t map_len = (size_t)hnd->total_size;
                    if (map_len == 0) {
                        map_len = (size_t)hnd->offsets[1] + (size_t)hnd->strides[1] * (ch / 2);
                    }
                    void *mapped = (y_fd >= 0 && map_len > 0)
                        ? mmap(nullptr, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, y_fd, 0)
                        : MAP_FAILED;
                    if (mapped != MAP_FAILED) {
                        struct dma_buf_sync sync_start{DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE};
                        ioctl(y_fd, DMA_BUF_IOCTL_SYNC, &sync_start);

                        uint8_t *base = (uint8_t *)mapped;
                        uint8_t *dst_y = base + hnd->offsets[0];
                        uint32_t y_rs = hnd->strides[0];
                        if (sy_stride == y_rs && c_left == 0 && c_top == 0) {
                            memcpy(dst_y, src_y, (size_t)y_rs * ch);
                        } else {
                            for (uint32_t row = 0; row < ch; ++row) {
                                memcpy(dst_y + (size_t)row * y_rs,
                                       src_y + (size_t)(row + c_top) * sy_stride + c_left,
                                       cw);
                            }
                        }

                        uint32_t uv_h = ch / 2;
                        uint8_t *dst_uv = base + hnd->offsets[1];
                        uint32_t uv_rs = hnd->strides[1];
                        if (hnd->num_planes >= 2 && hnd->offsets[1] + (size_t)uv_rs * uv_h <= map_len) {
                            if (suv_stride == uv_rs && c_left == 0 && c_top == 0) {
                                memcpy(dst_uv, src_uv, (size_t)uv_rs * uv_h);
                            } else {
                                for (uint32_t row = 0; row < uv_h; ++row) {
                                    memcpy(dst_uv + (size_t)row * uv_rs,
                                           src_uv + (size_t)(row + c_top / 2) * suv_stride + c_left,
                                           cw);
                                }
                            }
                        }

                        struct dma_buf_sync sync_end{DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE};
                        ioctl(y_fd, DMA_BUF_IOCTL_SYNC, &sync_end);
                        munmap(mapped, map_len);

                        if (++decoded_frames <= 5) {
                            ALOGI("%s: HW decoded frame #%u -> DMABUF %ux%u (fmt=0x%x planes=%u y_rs=%u uv_off=%u)",
                                  info->name, decoded_frames, cw, ch, hnd->format,
                                  hnd->num_planes, y_rs, hnd->offsets[1]);
                        }
                    } else {
                        ALOGE("mmap(cros_gralloc_handle fd=%d len=%zu) failed: %s",
                              y_fd, map_len, strerror(errno));
                    }
                    lock.lock();
                    oh->nOffset = 0;
                    oh->nFilledLen = meta ? sizeof(VideoNativeMetadata) : 1;
                    oh->nTimeStamp = (OMX_TICKS)buf.timestamp.tv_sec * 1000000LL + buf.timestamp.tv_usec;
                    oh->nFlags = last ? OMX_BUFFERFLAG_EOS : 0;
                    if (last) eos_delivered = true;
                } else {
                    uint32_t dst_stride = port_def[1].format.video.nStride;
                    uint32_t dst_slice = port_def[1].format.video.nSliceHeight;
                    uint32_t cw = std::min(w, dst_stride);
                    uint32_t ch = std::min(h, dst_slice);
                    size_t needed = (size_t)dst_stride * dst_slice * 3 / 2;

                    if (oh->pBuffer && oh->nAllocLen >= needed) {
                        uint8_t *dst_y = oh->pBuffer;
                        uint8_t *dst_uv = oh->pBuffer + (size_t)dst_stride * dst_slice;

                        if (v4l2_y_stride == dst_stride && crop_top == 0 && crop_left == 0) {
                            memcpy(dst_y, src_y, (size_t)dst_stride * ch);
                        } else {
                            for (uint32_t row = 0; row < ch; ++row) {
                                memcpy(dst_y + (size_t)row * dst_stride,
                                       src_y + (size_t)(row + crop_top) * v4l2_y_stride + crop_left,
                                       cw);
                            }
                        }
                        uint32_t uv_h = ch / 2;
                        if (v4l2_uv_stride == dst_stride && crop_top == 0 && crop_left == 0) {
                            memcpy(dst_uv, src_uv, (size_t)dst_stride * uv_h);
                        } else {
                            for (uint32_t row = 0; row < uv_h; ++row) {
                                memcpy(dst_uv + (size_t)row * dst_stride,
                                       src_uv + (size_t)(row + crop_top / 2) * v4l2_uv_stride + crop_left,
                                       cw);
                            }
                        }
                        oh->nOffset = 0;
                        oh->nFilledLen = (OMX_U32)needed;
                        oh->nTimeStamp = (OMX_TICKS)buf.timestamp.tv_sec * 1000000LL + buf.timestamp.tv_usec;
                        oh->nFlags = last ? OMX_BUFFERFLAG_EOS : 0;
                        if (last) eos_delivered = true;
                    } else {
                        oh->nFilledLen = 0;
                        oh->nFlags = last ? OMX_BUFFERFLAG_EOS : 0;
                    }
                }

                // Re-queue CAPTURE buffer immediately (re-check stream after unlocked copy)
                if (fd >= 0 && cap_stream_on && idx < v4l2_cap_bufs.size()) {
                    struct v4l2_plane qplanes[2]{};
                    struct v4l2_buffer qbuf{};
                    qbuf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
                    qbuf.memory = V4L2_MEMORY_MMAP;
                    qbuf.index = idx;
                    qbuf.length = 2;
                    qbuf.m.planes = qplanes;
                    if (ioctl(fd, VIDIOC_QBUF, &qbuf) == 0) v4l2_cap_bufs[idx].queued = true;
                }

                lock.unlock();
                if (cb.FillBufferDone) cb.FillBufferDone(&omx, app_data, oh);
                lock.lock();
            } else {
                if (last && !eos_delivered && !out_queue.empty()) {
                    OMX_BUFFERHEADERTYPE *oh = out_queue.front();
                    out_queue.pop_front();
                    oh->nFilledLen = 0;
                    oh->nOffset = 0;
                    oh->nFlags = OMX_BUFFERFLAG_EOS;
                    eos_delivered = true;
                    lock.unlock();
                    if (cb.FillBufferDone) cb.FillBufferDone(&omx, app_data, oh);
                    lock.lock();
                }
            }
        }
    }

    void worker_loop() {
        std::unique_lock<std::mutex> ul(lock);
        while (!stop_worker) {
            process_commands_locked();
            feed_v4l2_input_locked();
            drain_v4l2_locked();

            if (fd >= 0 && state == OMX_StateExecuting) {
                int pfd = fd;
                short events = POLLPRI;
                if (cap_stream_on && !out_queue.empty() && !waiting_port_reconfig) events |= POLLIN;
                if (!in_queue.empty()) events |= POLLOUT;
                ul.unlock();
                struct pollfd fds{};
                fds.fd = pfd;
                fds.events = events;
                poll(&fds, 1, 2);
                ul.lock();
            } else {
                cv.wait_for(ul, std::chrono::milliseconds(20));
            }
        }
    }
};

// --- OMX_COMPONENTTYPE methods ---

static OMX_ERRORTYPE comp_GetComponentVersion(
    OMX_HANDLETYPE hComp, OMX_STRING name, OMX_VERSIONTYPE *compVer,
    OMX_VERSIONTYPE *specVer, OMX_UUIDTYPE *uuid) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    if (name) strcpy(name, c->info->name);
    if (compVer) { compVer->s.nVersionMajor = 1; compVer->s.nVersionMinor = 0; }
    if (specVer) { specVer->s.nVersionMajor = 1; specVer->s.nVersionMinor = 0; }
    if (uuid) memset(uuid, 0, sizeof(OMX_UUIDTYPE));
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_SendCommand(
    OMX_HANDLETYPE hComp, OMX_COMMANDTYPE cmd, OMX_U32 param, OMX_PTR) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    std::lock_guard<std::mutex> g(c->lock);
    c->cmd_queue.push_back({cmd, param});
    c->signal_worker();
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_GetParameter(OMX_HANDLETYPE hComp, OMX_INDEXTYPE idx, OMX_PTR p) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    std::lock_guard<std::mutex> g(c->lock);
    switch ((uint32_t)idx) {
    case OMX_IndexParamVideoInit: {
        auto *pi = (OMX_PORT_PARAM_TYPE *)p;
        pi->nPorts = 2;
        pi->nStartPortNumber = 0;
        return OMX_ErrorNone;
    }
    case OMX_IndexParamAudioInit:
    case OMX_IndexParamImageInit:
    case OMX_IndexParamOtherInit: {
        auto *pi = (OMX_PORT_PARAM_TYPE *)p;
        pi->nPorts = 0;
        pi->nStartPortNumber = 0;
        return OMX_ErrorNone;
    }
    case OMX_IndexParamPortDefinition: {
        auto *pd = (OMX_PARAM_PORTDEFINITIONTYPE *)p;
        if (pd->nPortIndex >= 2) return OMX_ErrorBadPortIndex;
        *pd = c->port_def[pd->nPortIndex];
        return OMX_ErrorNone;
    }
    case OMX_IndexParamVideoPortFormat: {
        auto *pf = (OMX_VIDEO_PARAM_PORTFORMATTYPE *)p;
        if (pf->nPortIndex >= 2) return OMX_ErrorBadPortIndex;
        if (pf->nIndex > 0) return OMX_ErrorNoMore;
        if (pf->nPortIndex == 0) {
            pf->eCompressionFormat = c->info->coding;
            pf->eColorFormat = OMX_COLOR_FormatUnused;
        } else {
            pf->eCompressionFormat = OMX_VIDEO_CodingUnused;
            pf->eColorFormat = OMX_COLOR_FormatYUV420SemiPlanar;
        }
        pf->xFramerate = 30 << 16;
        return OMX_ErrorNone;
    }
    case OMX_IndexParamStandardComponentRole: {
        auto *r = (OMX_PARAM_COMPONENTROLETYPE *)p;
        strncpy((char *)r->cRole, c->info->role, OMX_MAX_STRINGNAME_SIZE - 1);
        r->cRole[OMX_MAX_STRINGNAME_SIZE - 1] = '\0';
        return OMX_ErrorNone;
    }
    case OMX_IndexParamVideoProfileLevelQuerySupported: {
        auto *pl = (OMX_VIDEO_PARAM_PROFILELEVELTYPE *)p;
        if (c->info->coding == OMX_VIDEO_CodingAVC) {
            static const struct { OMX_U32 p, l; } kAvc[] = {
                {OMX_VIDEO_AVCProfileBaseline, OMX_VIDEO_AVCLevel52},
                {OMX_VIDEO_AVCProfileMain,     OMX_VIDEO_AVCLevel52},
                {OMX_VIDEO_AVCProfileHigh,     OMX_VIDEO_AVCLevel52},
            };
            if (pl->nProfileIndex >= 3) return OMX_ErrorNoMore;
            pl->eProfile = kAvc[pl->nProfileIndex].p;
            pl->eLevel = kAvc[pl->nProfileIndex].l;
            return OMX_ErrorNone;
        } else if (c->info->coding == OMX_VIDEO_CodingHEVC) {
            if (pl->nProfileIndex >= 1) return OMX_ErrorNoMore;
            pl->eProfile = OMX_VIDEO_HEVCProfileMain;
            pl->eLevel = OMX_VIDEO_HEVCMainTierLevel51;
            return OMX_ErrorNone;
        } else if (c->info->coding == OMX_VIDEO_CodingVP8) {
            if (pl->nProfileIndex >= 1) return OMX_ErrorNoMore;
            pl->eProfile = OMX_VIDEO_VP8ProfileMain;
            pl->eLevel = OMX_VIDEO_VP8Level_Version3;
            return OMX_ErrorNone;
        } else if (c->info->coding == OMX_VIDEO_CodingVP9) {
            if (pl->nProfileIndex >= 1) return OMX_ErrorNoMore;
            pl->eProfile = OMX_VIDEO_VP9Profile0;
            pl->eLevel = OMX_VIDEO_VP9Level51;
            return OMX_ErrorNone;
        }
        return OMX_ErrorNoMore;
    }
    case kIndexGetAndroidNativeBufferUsage: {
        auto *u = (GetAndroidNativeBufferUsageParams *)p;
        u->nUsage = 0x00000130; // GRALLOC_USAGE_SW_WRITE_OFTEN | GRALLOC_USAGE_HW_TEXTURE
        return OMX_ErrorNone;
    }
    default:
        return OMX_ErrorUnsupportedIndex;
    }
}

static OMX_ERRORTYPE comp_UseBuffer(
    OMX_HANDLETYPE hComp, OMX_BUFFERHEADERTYPE **ppBuf, OMX_U32 port,
    OMX_PTR appPriv, OMX_U32 size, OMX_U8 *buf);

static OMX_ERRORTYPE comp_SetParameter(OMX_HANDLETYPE hComp, OMX_INDEXTYPE idx, OMX_PTR p) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    if ((uint32_t)idx == kIndexUseAndroidNativeBuffer) {
        auto *u = (UseAndroidNativeBufferParams *)p;
        if (!u || u->nPortIndex != kPortOutput || !u->bufferHeader)
            return OMX_ErrorBadParameter;
        OMX_ERRORTYPE err = comp_UseBuffer(hComp, u->bufferHeader, u->nPortIndex,
                                           u->pAppPrivate, sizeof(void *),
                                           (OMX_U8 *)(u->nativeBuffer ? *u->nativeBuffer : nullptr));
        if (err == OMX_ErrorNone && *u->bufferHeader) {
            (*u->bufferHeader)->pOutputPortPrivate = u->nativeBuffer ? *u->nativeBuffer : nullptr;
        }
        return err;
    }
    std::lock_guard<std::mutex> g(c->lock);
    switch ((uint32_t)idx) {
    case kIndexEnableAndroidNativeBuffers: {
        auto *e = (EnableAndroidNativeBuffersParams *)p;
        if (e->nPortIndex != kPortOutput) return OMX_ErrorBadPortIndex;
        c->native_buffers_enabled = (e->enable == OMX_TRUE);
        c->port_def[1].format.video.eColorFormat = c->native_buffers_enabled
            ? (OMX_COLOR_FORMATTYPE)kHalPixelFormatYCbCr420_888
            : OMX_COLOR_FormatYUV420SemiPlanar;
        ALOGI("%s: enableAndroidNativeBuffers=%d", c->info->name, (int)c->native_buffers_enabled);
        return OMX_ErrorNone;
    }
    case kIndexStoreMetaDataInBuffers:
    case kIndexStoreANWBufferInMetadata: {
        auto *s = (StoreMetaDataInBuffersParams *)p;
        if (s->nPortIndex != kPortOutput) return OMX_ErrorUnsupportedIndex;
        c->meta_mode_output = (s->bStoreMetaData == OMX_TRUE);
        if (c->meta_mode_output) {
            c->native_buffers_enabled = true;
            c->port_def[1].format.video.eColorFormat =
                (OMX_COLOR_FORMATTYPE)kHalPixelFormatYCbCr420_888;
        }
        ALOGI("%s: storeANWBufferInMetadata=%d", c->info->name, (int)c->meta_mode_output);
        return OMX_ErrorNone;
    }
    case kIndexPrepareForAdaptivePlayback:
        return OMX_ErrorNone;
    case OMX_IndexParamPortDefinition: {
        auto *pd = (OMX_PARAM_PORTDEFINITIONTYPE *)p;
        if (pd->nPortIndex >= 2) return OMX_ErrorBadPortIndex;
        c->port_def[pd->nPortIndex].nBufferCountActual =
            std::max(pd->nBufferCountActual, c->port_def[pd->nPortIndex].nBufferCountMin);
        OMX_U32 w = pd->format.video.nFrameWidth;
        OMX_U32 h = pd->format.video.nFrameHeight;
        if (pd->nPortIndex == 0) {
            if (pd->nBufferSize > 0) c->port_def[0].nBufferSize = std::max<OMX_U32>(pd->nBufferSize, 512 * 1024);
            if (w > 0 && h > 0) {
                c->port_def[0].format.video.nFrameWidth = w;
                c->port_def[0].format.video.nFrameHeight = h;
                c->port_def[1].format.video.nFrameWidth = w;
                c->port_def[1].format.video.nFrameHeight = h;
                c->crop_width = w;
                c->crop_height = h;
                c->update_output_buf_size();
            }
        } else {
            if (w > 0 && h > 0) {
                c->port_def[1].format.video.nFrameWidth = w;
                c->port_def[1].format.video.nFrameHeight = h;
                c->update_output_buf_size();
            }
        }
        ALOGI("%s: SetPortDef[%u] %ux%u fmt=0x%x bufs=%u/%u",
              c->info->name, pd->nPortIndex,
              c->port_def[pd->nPortIndex].format.video.nFrameWidth,
              c->port_def[pd->nPortIndex].format.video.nFrameHeight,
              (unsigned)c->port_def[pd->nPortIndex].format.video.eColorFormat,
              c->port_def[pd->nPortIndex].nBufferCountMin,
              c->port_def[pd->nPortIndex].nBufferCountActual);
        return OMX_ErrorNone;
    }
    case OMX_IndexParamVideoPortFormat:
    case OMX_IndexParamStandardComponentRole:
        return OMX_ErrorNone;
    default:
        return OMX_ErrorUnsupportedIndex;
    }
}

static OMX_ERRORTYPE comp_GetConfig(OMX_HANDLETYPE hComp, OMX_INDEXTYPE idx, OMX_PTR p) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    std::lock_guard<std::mutex> g(c->lock);
    if (idx == OMX_IndexConfigCommonOutputCrop) {
        auto *r = (OMX_CONFIG_RECTTYPE *)p;
        r->nLeft = (OMX_S32)c->crop_left;
        r->nTop = (OMX_S32)c->crop_top;
        r->nWidth = c->crop_width;
        r->nHeight = c->crop_height;
        return OMX_ErrorNone;
    }
    return OMX_ErrorUnsupportedIndex;
}

static OMX_ERRORTYPE comp_SetConfig(OMX_HANDLETYPE, OMX_INDEXTYPE, OMX_PTR) {
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_GetExtensionIndex(OMX_HANDLETYPE, OMX_STRING name, OMX_INDEXTYPE *idx) {
    if (!name || !idx) return OMX_ErrorBadParameter;
    if (strcmp(name, "OMX.google.android.index.enableAndroidNativeBuffers") == 0) {
        *idx = (OMX_INDEXTYPE)kIndexEnableAndroidNativeBuffers;
        return OMX_ErrorNone;
    }
    if (strcmp(name, "OMX.google.android.index.getAndroidNativeBufferUsage") == 0) {
        *idx = (OMX_INDEXTYPE)kIndexGetAndroidNativeBufferUsage;
        return OMX_ErrorNone;
    }
    if (strcmp(name, "OMX.google.android.index.useAndroidNativeBuffer") == 0) {
        *idx = (OMX_INDEXTYPE)kIndexUseAndroidNativeBuffer;
        return OMX_ErrorNone;
    }
    if (strcmp(name, "OMX.google.android.index.storeMetaDataInBuffers") == 0) {
        *idx = (OMX_INDEXTYPE)kIndexStoreMetaDataInBuffers;
        return OMX_ErrorNone;
    }
    if (strcmp(name, "OMX.google.android.index.storeANWBufferInMetadata") == 0) {
        *idx = (OMX_INDEXTYPE)kIndexStoreANWBufferInMetadata;
        return OMX_ErrorNone;
    }
    if (strcmp(name, "OMX.google.android.index.prepareForAdaptivePlayback") == 0) {
        *idx = (OMX_INDEXTYPE)kIndexPrepareForAdaptivePlayback;
        return OMX_ErrorNone;
    }
    return OMX_ErrorUnsupportedIndex;
}

static OMX_ERRORTYPE comp_GetState(OMX_HANDLETYPE hComp, OMX_STATETYPE *st) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    std::lock_guard<std::mutex> g(c->lock);
    *st = c->state;
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_TunnelRequest(
    OMX_HANDLETYPE, OMX_U32, OMX_HANDLETYPE, OMX_U32, OMX_TUNNELSETUPTYPE *) {
    return OMX_ErrorNotImplemented;
}

static OMX_ERRORTYPE comp_UseBuffer(
    OMX_HANDLETYPE hComp, OMX_BUFFERHEADERTYPE **ppBuf, OMX_U32 port,
    OMX_PTR appPriv, OMX_U32 size, OMX_U8 *buf) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    if (port >= 2) return OMX_ErrorBadPortIndex;
    auto *hdr = (OMX_BUFFERHEADERTYPE *)calloc(1, sizeof(OMX_BUFFERHEADERTYPE));
    if (!hdr) return OMX_ErrorInsufficientResources;
    hdr->nSize = sizeof(OMX_BUFFERHEADERTYPE);
    hdr->nVersion.s.nVersionMajor = 1;
    hdr->pBuffer = buf;
    hdr->nAllocLen = size;
    hdr->pAppPrivate = appPriv;
    hdr->pPlatformPrivate = (OMX_PTR)0; // external buffer
    if (port == 0) hdr->nInputPortIndex = 0; else hdr->nOutputPortIndex = 1;
    *ppBuf = hdr;

    std::lock_guard<std::mutex> g(c->lock);
    c->port_bufs[port].push_back(hdr);
    if (c->port_bufs[port].size() >= c->port_def[port].nBufferCountActual) {
        c->port_def[port].bPopulated = OMX_TRUE;
    }
    c->check_state_transitions_locked();
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_AllocateBuffer(
    OMX_HANDLETYPE hComp, OMX_BUFFERHEADERTYPE **ppBuf, OMX_U32 port,
    OMX_PTR appPriv, OMX_U32 size) {
    OMX_U8 *mem = (OMX_U8 *)calloc(1, size > 0 ? size : 16);
    if (!mem) return OMX_ErrorInsufficientResources;
    OMX_ERRORTYPE err = comp_UseBuffer(hComp, ppBuf, port, appPriv, size, mem);
    if (err != OMX_ErrorNone) {
        free(mem);
        return err;
    }
    (*ppBuf)->pPlatformPrivate = (OMX_PTR)1; // owned by us
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_FreeBuffer(
    OMX_HANDLETYPE hComp, OMX_U32 port, OMX_BUFFERHEADERTYPE *hdr) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    if (port >= 2 || !hdr) return OMX_ErrorBadParameter;
    std::lock_guard<std::mutex> g(c->lock);
    auto &vec = c->port_bufs[port];
    vec.erase(std::remove(vec.begin(), vec.end(), hdr), vec.end());
    if (hdr->pPlatformPrivate == (OMX_PTR)1) free(hdr->pBuffer);
    free(hdr);
    if (vec.empty()) c->port_def[port].bPopulated = OMX_FALSE;
    c->check_state_transitions_locked();
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_EmptyThisBuffer(OMX_HANDLETYPE hComp, OMX_BUFFERHEADERTYPE *hdr) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    std::lock_guard<std::mutex> g(c->lock);
    c->in_queue.push_back(hdr);
    c->signal_worker();
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_FillThisBuffer(OMX_HANDLETYPE hComp, OMX_BUFFERHEADERTYPE *hdr) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    std::lock_guard<std::mutex> g(c->lock);
    if (c->waiting_port_reconfig && !c->port_disabling[1] && !c->port_enabling[1]) {
        c->waiting_port_reconfig = false;
    }
    c->out_queue.push_back(hdr);
    c->signal_worker();
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_SetCallbacks(
    OMX_HANDLETYPE hComp, OMX_CALLBACKTYPE *cb, OMX_PTR appData) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    std::lock_guard<std::mutex> g(c->lock);
    c->cb = *cb;
    c->app_data = appData;
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE comp_DeInit(OMX_HANDLETYPE hComp) {
    auto *c = (V4L2DecoderComp *)((OMX_COMPONENTTYPE *)hComp)->pComponentPrivate;
    delete c;
    return OMX_ErrorNone;
}

// --- Exported Exynos OMX Core C API ---

extern "C" {

OMX_ERRORTYPE Exynos_OMX_Init(void) {
    ALOGI("Exynos_OMX_Init (mainline V4L2 s5p-mfc-dec)");
    return OMX_ErrorNone;
}

OMX_ERRORTYPE Exynos_OMX_Deinit(void) {
    return OMX_ErrorNone;
}

OMX_ERRORTYPE Exynos_OMX_ComponentNameEnum(
    OMX_STRING cComponentName, OMX_U32 nNameLength, OMX_U32 nIndex) {
    if (nIndex >= kNumCodecs) return OMX_ErrorNoMore;
    strncpy(cComponentName, kCodecs[nIndex].name, nNameLength - 1);
    cComponentName[nNameLength - 1] = '\0';
    return OMX_ErrorNone;
}

OMX_ERRORTYPE Exynos_OMX_GetHandle(
    OMX_HANDLETYPE *pHandle, OMX_STRING cComponentName,
    OMX_PTR pAppData, OMX_CALLBACKTYPE *pCallBacks) {
    if (!pHandle || !cComponentName || !pCallBacks) return OMX_ErrorBadParameter;
    const CodecInfo *ci = nullptr;
    for (size_t i = 0; i < kNumCodecs; ++i) {
        if (strcmp(cComponentName, kCodecs[i].name) == 0) {
            ci = &kCodecs[i];
            break;
        }
    }
    if (!ci) return OMX_ErrorComponentNotFound;

    auto *c = new V4L2DecoderComp(ci);
    c->cb = *pCallBacks;
    c->app_data = pAppData;
    c->omx.nSize = sizeof(OMX_COMPONENTTYPE);
    c->omx.nVersion.s.nVersionMajor = 1;
    c->omx.pComponentPrivate = c;
    c->omx.pApplicationPrivate = pAppData;
    c->omx.GetComponentVersion = comp_GetComponentVersion;
    c->omx.SendCommand = comp_SendCommand;
    c->omx.GetParameter = comp_GetParameter;
    c->omx.SetParameter = comp_SetParameter;
    c->omx.GetConfig = comp_GetConfig;
    c->omx.SetConfig = comp_SetConfig;
    c->omx.GetExtensionIndex = comp_GetExtensionIndex;
    c->omx.GetState = comp_GetState;
    c->omx.ComponentTunnelRequest = comp_TunnelRequest;
    c->omx.UseBuffer = comp_UseBuffer;
    c->omx.AllocateBuffer = comp_AllocateBuffer;
    c->omx.FreeBuffer = comp_FreeBuffer;
    c->omx.EmptyThisBuffer = comp_EmptyThisBuffer;
    c->omx.FillThisBuffer = comp_FillThisBuffer;
    c->omx.SetCallbacks = comp_SetCallbacks;
    c->omx.ComponentDeInit = comp_DeInit;
    c->start_worker();

    *pHandle = &c->omx;
    ALOGI("Created V4L2 OMX decoder instance: %s", ci->name);
    return OMX_ErrorNone;
}

OMX_ERRORTYPE Exynos_OMX_FreeHandle(OMX_HANDLETYPE hComponent) {
    if (!hComponent) return OMX_ErrorBadParameter;
    auto *omx = (OMX_COMPONENTTYPE *)hComponent;
    return omx->ComponentDeInit(hComponent);
}

OMX_ERRORTYPE Exynos_OMX_GetRolesOfComponent(
    OMX_STRING compName, OMX_U32 *pNumRoles, OMX_U8 **roles) {
    if (!compName || !pNumRoles) return OMX_ErrorBadParameter;
    for (size_t i = 0; i < kNumCodecs; ++i) {
        if (strcmp(compName, kCodecs[i].name) == 0) {
            if (roles != nullptr && *pNumRoles >= 1) {
                strncpy((char *)roles[0], kCodecs[i].role, OMX_MAX_STRINGNAME_SIZE - 1);
                roles[0][OMX_MAX_STRINGNAME_SIZE - 1] = '\0';
            }
            *pNumRoles = 1;
            return OMX_ErrorNone;
        }
    }
    *pNumRoles = 0;
    return OMX_ErrorComponentNotFound;
}

OMX_ERRORTYPE Exynos_OMX_SetupTunnel(OMX_HANDLETYPE, OMX_U32, OMX_HANDLETYPE, OMX_U32) {
    return OMX_ErrorNotImplemented;
}

// Standard OMX aliases
OMX_ERRORTYPE OMX_Init(void) { return Exynos_OMX_Init(); }
OMX_ERRORTYPE OMX_Deinit(void) { return Exynos_OMX_Deinit(); }
OMX_ERRORTYPE OMX_ComponentNameEnum(OMX_STRING n, OMX_U32 l, OMX_U32 i) {
    return Exynos_OMX_ComponentNameEnum(n, l, i);
}
OMX_ERRORTYPE OMX_GetHandle(OMX_HANDLETYPE *h, OMX_STRING n, OMX_PTR a, OMX_CALLBACKTYPE *c) {
    return Exynos_OMX_GetHandle(h, n, a, c);
}
OMX_ERRORTYPE OMX_FreeHandle(OMX_HANDLETYPE h) { return Exynos_OMX_FreeHandle(h); }
OMX_ERRORTYPE OMX_GetRolesOfComponent(OMX_STRING n, OMX_U32 *c, OMX_U8 **r) {
    return Exynos_OMX_GetRolesOfComponent(n, c, r);
}
OMX_ERRORTYPE OMX_SetupTunnel(OMX_HANDLETYPE a, OMX_U32 b, OMX_HANDLETYPE c, OMX_U32 d) {
    return Exynos_OMX_SetupTunnel(a, b, c, d);
}

} // extern "C"
