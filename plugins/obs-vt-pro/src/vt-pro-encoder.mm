#import <CoreFoundation/CoreFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include <obs-avc.h>
#include <obs-module.h>
#include <obs-nal.h>

OBS_DECLARE_MODULE()
OBS_MODULE_AUTHOR("obs-apple-pro-streamer")
OBS_MODULE_USE_DEFAULT_LOCALE("obs-vt-pro", "en-US")

struct VtProEncoder {
    obs_encoder_t *encoder{nullptr};
    bool is_hevc{false};
    CMVideoCodecType codec_type{kCMVideoCodecType_H264};
    CFStringRef encoder_id{nullptr};

    uint32_t width{0};
    uint32_t height{0};
    uint32_t fps_num{60};
    uint32_t fps_den{1};
    enum video_format obs_pix_fmt{VIDEO_FORMAT_NV12};
    enum video_colorspace colorspace{VIDEO_CS_709};
    enum video_range_type range{VIDEO_RANGE_PARTIAL};
    OSType vt_pix_fmt{kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange};

    std::string rate_control{"VBR"};
    int bitrate{7700};
    int max_bitrate{7950};
    double vbv_duration{3.0};
    int lookahead{20};
    int qsm_preset{6};
    bool spatial_aq{true};
    bool bframes{true};
    int keyint_sec{2};
    std::string profile{"high"};

    VTCompressionSessionRef session{nullptr};
    CMSimpleQueueRef queue{nullptr};

    std::vector<uint8_t> packet_data;
    std::vector<uint8_t> extra_data;

    bool has_prev_dts{false};
    int64_t prev_dts{0};
};

static inline CFStringRef vt_primaries(enum video_colorspace cs) {
    switch (cs) {
    case VIDEO_CS_601:
        return kCVImageBufferColorPrimaries_SMPTE_C;
    case VIDEO_CS_2100_PQ:
    case VIDEO_CS_2100_HLG:
        return kCVImageBufferColorPrimaries_ITU_R_2020;
    case VIDEO_CS_709:
    case VIDEO_CS_SRGB:
    default:
        return kCVImageBufferColorPrimaries_ITU_R_709_2;
    }
}

static inline CFStringRef vt_transfer(enum video_colorspace cs) {
    switch (cs) {
    case VIDEO_CS_SRGB:
        return kCVImageBufferTransferFunction_sRGB;
    case VIDEO_CS_2100_PQ:
        return kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ;
    case VIDEO_CS_2100_HLG:
        return kCVImageBufferTransferFunction_ITU_R_2100_HLG;
    case VIDEO_CS_601:
    case VIDEO_CS_709:
    default:
        return kCVImageBufferTransferFunction_ITU_R_709_2;
    }
}

static inline CFStringRef vt_matrix(enum video_colorspace cs) {
    switch (cs) {
    case VIDEO_CS_601:
        return kCVImageBufferYCbCrMatrix_ITU_R_601_4;
    case VIDEO_CS_2100_PQ:
    case VIDEO_CS_2100_HLG:
        return kCVImageBufferYCbCrMatrix_ITU_R_2020;
    case VIDEO_CS_709:
    case VIDEO_CS_SRGB:
    default:
        return kCVImageBufferYCbCrMatrix_ITU_R_709_2;
    }
}

static inline OSType map_obs_to_vt_pixfmt(enum video_format fmt, enum video_range_type range) {
    const bool full = (range == VIDEO_RANGE_FULL);
    switch (fmt) {
    case VIDEO_FORMAT_I420:
        return full ? kCVPixelFormatType_420YpCbCr8PlanarFullRange : kCVPixelFormatType_420YpCbCr8Planar;
    case VIDEO_FORMAT_P010:
        return full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    case VIDEO_FORMAT_NV12:
    default:
        return full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }
}

static inline CFStringRef map_profile(bool is_hevc, const std::string &profile) {
    if (is_hevc) {
        return (profile == "main10") ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel;
    }
    return (profile == "main") ? kVTProfileLevel_H264_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel;
}

static void set_prop_int(VTCompressionSessionRef s, CFStringRef key, int val, const char *label) {
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &val);
    OSStatus st = VTSessionSetProperty(s, key, num);
    CFRelease(num);
    if (st != noErr) {
        blog(LOG_WARNING, "[obs-vt-pro] %s=%d failed: %d", label, val, static_cast<int>(st));
    }
}

static void set_prop_double(VTCompressionSessionRef s, CFStringRef key, double val, const char *label) {
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &val);
    OSStatus st = VTSessionSetProperty(s, key, num);
    CFRelease(num);
    if (st != noErr) {
        blog(LOG_WARNING, "[obs-vt-pro] %s=%.2f failed: %d", label, val, static_cast<int>(st));
    }
}

static void set_prop_bool(VTCompressionSessionRef s, CFStringRef key, bool val, const char *label) {
    OSStatus st = VTSessionSetProperty(s, key, val ? kCFBooleanTrue : kCFBooleanFalse);
    if (st != noErr) {
        blog(LOG_WARNING, "[obs-vt-pro] %s=%d failed: %d", label, val ? 1 : 0, static_cast<int>(st));
    }
}

static void apply_rate_control(VtProEncoder *enc, VTCompressionSessionRef s) {
    int avg_bps = std::max(500, enc->bitrate) * 1000;
    int max_bps = std::max(enc->max_bitrate, enc->bitrate) * 1000;

    if (enc->rate_control == "VBR") {
        if (@available(macOS 26.0, *)) {
            set_prop_int(s, kVTCompressionPropertyKey_VariableBitRate, avg_bps, "VariableBitRate");
            set_prop_int(s, kVTCompressionPropertyKey_VBVMaxBitRate, max_bps, "VBVMaxBitRate");
            set_prop_double(s, CFSTR("VBVBufferDuration"), enc->vbv_duration, "VBVBufferDuration");
            set_prop_int(s, CFSTR("VBVInitialDelayPercentage"), 90, "VBVInitialDelayPercentage");
            return;
        }
        blog(LOG_WARNING, "[obs-vt-pro] VBR+VBV requires macOS 26+, falling back to CBR");
    }

    set_prop_int(s, kVTCompressionPropertyKey_ConstantBitRate, avg_bps, "ConstantBitRate");
}

static void sample_encoded_callback(void *outputCallbackRefCon,
                                    void *sourceFrameRefCon,
                                    OSStatus status,
                                    VTEncodeInfoFlags,
                                    CMSampleBufferRef sampleBuffer) {
    if (sourceFrameRefCon) {
        CVPixelBufferRelease(reinterpret_cast<CVPixelBufferRef>(sourceFrameRefCon));
    }
    if (status != noErr || !sampleBuffer) {
        if (status != noErr) {
            blog(LOG_WARNING, "[obs-vt-pro] encode callback error: %d", static_cast<int>(status));
        }
        return;
    }

    auto *enc = static_cast<VtProEncoder *>(outputCallbackRefCon);
    if (!enc || !enc->queue) {
        return;
    }

    CFRetain(sampleBuffer);
    if (CMSimpleQueueEnqueue(enc->queue, sampleBuffer) != noErr) {
        blog(LOG_WARNING, "[obs-vt-pro] sample queue full, dropping frame");
        CFRelease(sampleBuffer);
    }
}

static inline void append_start_code(std::vector<uint8_t> &buf, size_t len) {
    if (len == 4) {
        static const uint8_t sc4[4] = {0, 0, 0, 1};
        buf.insert(buf.end(), sc4, sc4 + 4);
    } else {
        static const uint8_t sc3[3] = {0, 0, 1};
        buf.insert(buf.end(), sc3, sc3 + 3);
    }
}

static bool is_sample_keyframe(CMSampleBufferRef buffer) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, false);
    if (!attachments || CFArrayGetCount(attachments) == 0) {
        return true;
    }
    CFDictionaryRef dict = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(attachments, 0));
    CFBooleanRef depends =
        static_cast<CFBooleanRef>(CFDictionaryGetValue(dict, kCMSampleAttachmentKey_DependsOnOthers));
    if (depends != NULL) {
        return depends == kCFBooleanFalse;
    }
    CFBooleanRef not_sync = static_cast<CFBooleanRef>(CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync));
    return (!not_sync || not_sync == kCFBooleanFalse);
}

static bool convert_to_annexb(VtProEncoder *enc, CMSampleBufferRef buffer, bool keyframe) {
    enc->packet_data.clear();
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(buffer);
    if (!fmt) {
        return false;
    }

    size_t param_count = 0;
    int nal_len_bytes = 4;
    OSStatus st =
        enc->is_hevc
            ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, nullptr, nullptr, &param_count, &nal_len_bytes)
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, nullptr, nullptr, &param_count, &nal_len_bytes);
    if (st != noErr) {
        param_count = enc->is_hevc ? 3 : 2;
        nal_len_bytes = 4;
    }

    if (keyframe) {
        for (size_t i = 0; i < param_count; ++i) {
            const uint8_t *ps = nullptr;
            size_t ps_size = 0;
            st = enc->is_hevc
                     ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &ps_size, nullptr, nullptr)
                     : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &ps_size, nullptr, nullptr);
            if (st != noErr || !ps || ps_size == 0) {
                return false;
            }
            append_start_code(enc->packet_data, 4);
            enc->packet_data.insert(enc->packet_data.end(), ps, ps + ps_size);
        }
        if (enc->extra_data.empty() && !enc->packet_data.empty()) {
            enc->extra_data = enc->packet_data;
        }
    }

    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(buffer);
    if (!block) {
        return false;
    }

    size_t total_len = 0;
    char *raw_ptr = nullptr;
    if (CMBlockBufferGetDataPointer(block, 0, nullptr, &total_len, &raw_ptr) != kCMBlockBufferNoErr || !raw_ptr) {
        return false;
    }

    const uint8_t *p = reinterpret_cast<const uint8_t *>(raw_ptr);
    size_t rem = total_len;
    while (rem >= static_cast<size_t>(nal_len_bytes)) {
        uint32_t nal_size = 0;
        if (nal_len_bytes == 4) {
            memcpy(&nal_size, p, 4);
            nal_size = CFSwapInt32BigToHost(nal_size);
        } else if (nal_len_bytes == 2) {
            uint16_t s = 0;
            memcpy(&s, p, 2);
            nal_size = CFSwapInt16BigToHost(s);
        } else if (nal_len_bytes == 1) {
            nal_size = p[0];
        } else {
            return false;
        }
        p += nal_len_bytes;
        rem -= nal_len_bytes;
        if (nal_size > rem) {
            blog(LOG_ERROR, "[obs-vt-pro] invalid NAL size %u > remaining %zu", nal_size, rem);
            return false;
        }
        append_start_code(enc->packet_data, 3);
        enc->packet_data.insert(enc->packet_data.end(), p, p + nal_size);
        p += nal_size;
        rem -= nal_size;
    }

    // VideoToolbox emits lower nal_ref_idc than RTMP expects for drop recovery;
    // align with OBS mac-videotoolbox H.264 priority fixup.
    if (!enc->is_hevc && !enc->packet_data.empty()) {
        uint8_t *start = enc->packet_data.data();
        uint8_t *end = start + enc->packet_data.size();
        start = const_cast<uint8_t *>(obs_avc_find_startcode(start, end));
        while (start < end) {
            while (start < end && !*(start++)) {
            }
            if (start >= end) {
                break;
            }
            const int type = start[0] & 0x1F;
            if (type == OBS_NAL_SLICE_IDR || type == OBS_NAL_SLICE) {
                uint8_t prev_idc = (start[0] >> 5) & 0x3;
                start[0] &= static_cast<uint8_t>(~(3 << 5));
                if (type == OBS_NAL_SLICE_IDR) {
                    start[0] |= static_cast<uint8_t>(OBS_NAL_PRIORITY_HIGHEST << 5);
                } else if (prev_idc != OBS_NAL_PRIORITY_DISPOSABLE) {
                    start[0] |= static_cast<uint8_t>(OBS_NAL_PRIORITY_HIGH << 5);
                } else {
                    start[0] |= static_cast<uint8_t>(prev_idc << 5);
                }
            }
            start = const_cast<uint8_t *>(obs_avc_find_startcode(start, end));
        }
    }

    return true;
}

static bool create_session(VtProEncoder *enc) {
    NSDictionary *enc_spec = @{
        (__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES,
        (__bridge NSString *)kVTVideoEncoderSpecification_EncoderID: (__bridge NSString *)enc->encoder_id,
    };

    NSDictionary *pix_spec = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(enc->vt_pix_fmt),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(enc->width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(enc->height),
    };

    if (CMSimpleQueueCreate(kCFAllocatorDefault, 256, &enc->queue) != noErr || !enc->queue) {
        blog(LOG_ERROR, "[obs-vt-pro] failed to create CMSimpleQueue");
        return false;
    }

    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, static_cast<int32_t>(enc->width),
                                             static_cast<int32_t>(enc->height), enc->codec_type,
                                             (__bridge CFDictionaryRef)enc_spec, (__bridge CFDictionaryRef)pix_spec,
                                             nullptr, sample_encoded_callback, enc, &enc->session);
    if (st != noErr || !enc->session) {
        blog(LOG_ERROR, "[obs-vt-pro] VTCompressionSessionCreate failed: %d", static_cast<int>(st));
        CFRelease(enc->queue);
        enc->queue = nullptr;
        return false;
    }

    VTCompressionSessionRef s = enc->session;
    int fps = std::max(1, static_cast<int>(std::lround(static_cast<double>(enc->fps_num) / std::max(1u, enc->fps_den))));

    set_prop_int(s, kVTCompressionPropertyKey_ExpectedFrameRate, fps, "ExpectedFrameRate");
    if (enc->keyint_sec > 0) {
        set_prop_int(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, enc->keyint_sec * fps, "MaxKeyFrameInterval");
        set_prop_int(s, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, enc->keyint_sec,
                     "MaxKeyFrameIntervalDuration");
    }
    set_prop_bool(s, kVTCompressionPropertyKey_AllowFrameReordering, enc->bframes, "AllowFrameReordering");
    set_prop_bool(s, kVTCompressionPropertyKey_RealTime, false, "RealTime");
    set_prop_bool(s, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, false,
                  "PrioritizeEncodingSpeedOverQuality");

    st = VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel, map_profile(enc->is_hevc, enc->profile));
    if (st != noErr) {
        blog(LOG_WARNING, "[obs-vt-pro] ProfileLevel failed: %d", static_cast<int>(st));
    }

    if (!enc->is_hevc) {
        st = VTSessionSetProperty(s, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC);
        if (st != noErr) {
            blog(LOG_WARNING, "[obs-vt-pro] H264EntropyMode=CABAC failed: %d", static_cast<int>(st));
        }
    }

    apply_rate_control(enc, s);

    if (@available(macOS 15.0, *)) {
        int aq = enc->spatial_aq ? kVTQPModulationLevel_Default : kVTQPModulationLevel_Disable;
        set_prop_int(s, kVTCompressionPropertyKey_SpatialAdaptiveQPLevel, aq, "SpatialAdaptiveQPLevel");
        if (enc->lookahead > 0 && enc->rate_control == "VBR") {
            set_prop_int(s, kVTCompressionPropertyKey_SuggestedLookAheadFrameCount, enc->lookahead, "LookAheadFrames");
        }
    }

    // Apple Silicon AVE H.264 supports QuantizationScalingMatrixPreset values
    // 1, 2 (default), 3, 6, and 7. Presets 6 and 7 materially improve VMAF/SSIM.
    if (!enc->is_hevc) {
        set_prop_int(s, CFSTR("QuantizationScalingMatrixPreset"), enc->qsm_preset, "QuantizationScalingMatrixPreset");
    }

    VTSessionSetProperty(s, kVTCompressionPropertyKey_ColorPrimaries, vt_primaries(enc->colorspace));
    VTSessionSetProperty(s, kVTCompressionPropertyKey_TransferFunction, vt_transfer(enc->colorspace));
    VTSessionSetProperty(s, kVTCompressionPropertyKey_YCbCrMatrix, vt_matrix(enc->colorspace));

    st = VTCompressionSessionPrepareToEncodeFrames(s);
    if (st != noErr) {
        blog(LOG_ERROR, "[obs-vt-pro] VTCompressionSessionPrepareToEncodeFrames failed: %d", static_cast<int>(st));
        return false;
    }

    blog(LOG_INFO,
         "[obs-vt-pro] %s initialized: %ux%u@%u/%u rc=%s avg=%dk max=%dk vbv=%.1fs lookahead=%d qsm=%d aq=%d bframes=%d "
         "keyint=%ds profile=%s",
         enc->is_hevc ? "HEVC" : "H.264", enc->width, enc->height, enc->fps_num, enc->fps_den, enc->rate_control.c_str(),
         enc->bitrate, enc->max_bitrate, enc->vbv_duration, (enc->rate_control == "VBR") ? enc->lookahead : 0,
         enc->is_hevc ? -1 : enc->qsm_preset, enc->spatial_aq ? 1 : 0, enc->bframes ? 1 : 0, enc->keyint_sec,
         enc->profile.c_str());

    return true;
}

static void read_settings(VtProEncoder *enc, obs_data_t *settings) {
    enc->rate_control = obs_data_get_string(settings, "rate_control");
    if (enc->rate_control.empty()) {
        enc->rate_control = "VBR";
    }
    enc->bitrate = static_cast<int>(obs_data_get_int(settings, "bitrate"));
    enc->max_bitrate = static_cast<int>(obs_data_get_int(settings, "max_bitrate"));
    enc->vbv_duration = obs_data_get_double(settings, "vbv_duration");
    enc->lookahead = static_cast<int>(obs_data_get_int(settings, "lookahead"));
    enc->qsm_preset = static_cast<int>(obs_data_get_int(settings, "qsm_preset"));
    enc->spatial_aq = obs_data_get_bool(settings, "spatial_aq");
    enc->bframes = obs_data_get_bool(settings, "bframes");
    enc->keyint_sec = static_cast<int>(obs_data_get_int(settings, "keyint_sec"));
    enc->profile = obs_data_get_string(settings, "profile");
    if (enc->profile.empty()) {
        enc->profile = enc->is_hevc ? "main" : "high";
    }
}

static void *vt_pro_create_common(obs_data_t *settings, obs_encoder_t *encoder, bool is_hevc) {
    auto *enc = new VtProEncoder();
    enc->encoder = encoder;
    enc->is_hevc = is_hevc;
    enc->codec_type = is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    enc->encoder_id = is_hevc ? CFSTR("com.apple.videotoolbox.videoencoder.ave.hevc")
                              : CFSTR("com.apple.videotoolbox.videoencoder.ave.avc");

    video_t *video = obs_encoder_video(encoder);
    const struct video_output_info *voi = video_output_get_info(video);
    if (!voi) {
        delete enc;
        return nullptr;
    }

    enc->width = obs_encoder_get_width(encoder);
    enc->height = obs_encoder_get_height(encoder);
    enc->fps_num = voi->fps_num;
    enc->fps_den = voi->fps_den;
    enc->obs_pix_fmt = voi->format;
    enc->colorspace = voi->colorspace;
    enc->range = voi->range;
    enc->vt_pix_fmt = map_obs_to_vt_pixfmt(voi->format, voi->range);

    read_settings(enc, settings);

    if (!create_session(enc)) {
        if (enc->session) {
            VTCompressionSessionInvalidate(enc->session);
            CFRelease(enc->session);
        }
        if (enc->queue) {
            CFRelease(enc->queue);
        }
        delete enc;
        return nullptr;
    }

    return enc;
}

static void *vt_pro_h264_create(obs_data_t *settings, obs_encoder_t *encoder) {
    return vt_pro_create_common(settings, encoder, false);
}

static void *vt_pro_hevc_create(obs_data_t *settings, obs_encoder_t *encoder) {
    return vt_pro_create_common(settings, encoder, true);
}

static void vt_pro_destroy(void *data) {
    auto *enc = static_cast<VtProEncoder *>(data);
    if (!enc) {
        return;
    }

    if (enc->session) {
        VTCompressionSessionCompleteFrames(enc->session, kCMTimeInvalid);
        VTCompressionSessionInvalidate(enc->session);
        CFRelease(enc->session);
        enc->session = nullptr;
    }

    if (enc->queue) {
        while (const void *elem = CMSimpleQueueDequeue(enc->queue)) {
            CFRelease(static_cast<CMSampleBufferRef>(const_cast<void *>(elem)));
        }
        CFRelease(enc->queue);
        enc->queue = nullptr;
    }

    delete enc;
}

static bool vt_pro_encode(void *data,
                          struct encoder_frame *frame,
                          struct encoder_packet *packet,
                          bool *received_packet) {
    auto *enc = static_cast<VtProEncoder *>(data);
    *received_packet = false;

    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(enc->session);
    if (!pool) {
        blog(LOG_ERROR, "[obs-vt-pro] missing pixel buffer pool");
        return false;
    }

    CVPixelBufferRef pixbuf = nullptr;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixbuf) != kCVReturnSuccess || !pixbuf) {
        blog(LOG_ERROR, "[obs-vt-pro] CVPixelBufferPoolCreatePixelBuffer failed");
        return false;
    }

    CVBufferSetAttachment(pixbuf, kCVImageBufferYCbCrMatrixKey, vt_matrix(enc->colorspace),
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixbuf, kCVImageBufferColorPrimariesKey, vt_primaries(enc->colorspace),
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixbuf, kCVImageBufferTransferFunctionKey, vt_transfer(enc->colorspace),
                          kCVAttachmentMode_ShouldPropagate);

    if (CVPixelBufferLockBaseAddress(pixbuf, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(pixbuf);
        return false;
    }

    for (int i = 0; i < MAX_AV_PLANES; ++i) {
        if (!frame->data[i]) {
            break;
        }
        uint8_t *dst = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixbuf, i));
        const uint8_t *src = frame->data[i];
        size_t dst_stride = CVPixelBufferGetBytesPerRowOfPlane(pixbuf, i);
        size_t plane_h = CVPixelBufferGetHeightOfPlane(pixbuf, i);
        size_t copy_bytes = std::min(dst_stride, static_cast<size_t>(frame->linesize[i]));
        for (size_t row = 0; row < plane_h; ++row) {
            memcpy(dst, src, copy_bytes);
            dst += dst_stride;
            src += frame->linesize[i];
        }
    }

    CVPixelBufferUnlockBaseAddress(pixbuf, 0);

    CMTime dur = CMTimeMake(enc->fps_den, enc->fps_num);
    // Offset DTS by 2 frames when B-frames are enabled so the 3-B-frame pyramid
    // keeps DTS <= PTS without collapsing reorder deltas.
    CMTime off = CMTimeMultiply(dur, 2);
    CMTime pts = CMTimeMake(frame->pts, enc->fps_num);

    OSStatus st = VTCompressionSessionEncodeFrame(enc->session, pixbuf, pts, dur, nullptr, pixbuf, nullptr);
    if (st != noErr) {
        CVPixelBufferRelease(pixbuf);
        blog(LOG_ERROR, "[obs-vt-pro] VTCompressionSessionEncodeFrame failed: %d", static_cast<int>(st));
        return false;
    }

    const void *queued = CMSimpleQueueDequeue(enc->queue);
    if (!queued) {
        return true;
    }

    CMSampleBufferRef sbuf = static_cast<CMSampleBufferRef>(const_cast<void *>(queued));
    const bool keyframe = is_sample_keyframe(sbuf);

    if (!convert_to_annexb(enc, sbuf, keyframe)) {
        CFRelease(sbuf);
        return false;
    }

    CMTime out_pts = CMSampleBufferGetPresentationTimeStamp(sbuf);
    CMTime out_dts = CMSampleBufferGetDecodeTimeStamp(sbuf);
    if (CMTIME_IS_INVALID(out_dts)) {
        out_dts = out_pts;
    } else if (enc->bframes) {
        out_dts = CMTimeSubtract(out_dts, off);
    }

    int64_t pts_val = llround(CMTimeGetSeconds(CMTimeMultiply(out_pts, static_cast<int32_t>(enc->fps_num))));
    int64_t dts_val = llround(CMTimeGetSeconds(CMTimeMultiply(out_dts, static_cast<int32_t>(enc->fps_num))));

    if (enc->has_prev_dts && dts_val <= enc->prev_dts) {
        dts_val = enc->prev_dts + static_cast<int64_t>(enc->fps_den);
    }
    if (dts_val > pts_val) {
        dts_val = pts_val;
    }
    enc->prev_dts = dts_val;
    enc->has_prev_dts = true;

    packet->type = OBS_ENCODER_VIDEO;
    packet->pts = pts_val;
    packet->dts = dts_val;
    packet->data = enc->packet_data.data();
    packet->size = enc->packet_data.size();
    packet->keyframe = keyframe;
    *received_packet = true;

    CFRelease(sbuf);
    return true;
}

static bool vt_pro_update(void *data, obs_data_t *settings) {
    auto *enc = static_cast<VtProEncoder *>(data);
    if (!enc || !enc->session) {
        return false;
    }

    int new_bitrate = static_cast<int>(obs_data_get_int(settings, "bitrate"));
    int new_max_bitrate = static_cast<int>(obs_data_get_int(settings, "max_bitrate"));
    if (new_bitrate != enc->bitrate || new_max_bitrate != enc->max_bitrate) {
        enc->bitrate = new_bitrate;
        enc->max_bitrate = new_max_bitrate;
        apply_rate_control(enc, enc->session);
    }
    return true;
}

static bool vt_pro_extra_data(void *data, uint8_t **extra_data, size_t *size) {
    auto *enc = static_cast<VtProEncoder *>(data);
    if (!enc || enc->extra_data.empty()) {
        return false;
    }
    *extra_data = enc->extra_data.data();
    *size = enc->extra_data.size();
    return true;
}

static void vt_pro_get_video_info(void *, struct video_scale_info *info) {
    if (info->format != VIDEO_FORMAT_NV12 && info->format != VIDEO_FORMAT_I420 && info->format != VIDEO_FORMAT_P010) {
        info->format = VIDEO_FORMAT_NV12;
    }
}

static void vt_pro_defaults_common(obs_data_t *settings, bool is_hevc) {
    obs_data_set_default_string(settings, "rate_control", "VBR");
    obs_data_set_default_int(settings, "bitrate", 7700);
    obs_data_set_default_int(settings, "max_bitrate", 7950);
    obs_data_set_default_double(settings, "vbv_duration", 3.0);
    obs_data_set_default_int(settings, "lookahead", 20);
    obs_data_set_default_int(settings, "qsm_preset", 6);
    obs_data_set_default_bool(settings, "spatial_aq", true);
    obs_data_set_default_bool(settings, "bframes", true);
    obs_data_set_default_int(settings, "keyint_sec", 2);
    obs_data_set_default_string(settings, "profile", is_hevc ? "main" : "high");
}

static void vt_pro_h264_defaults(obs_data_t *settings) {
    vt_pro_defaults_common(settings, false);
}

static void vt_pro_hevc_defaults(obs_data_t *settings) {
    vt_pro_defaults_common(settings, true);
}

static bool rc_modified(obs_properties_t *props, obs_property_t *, obs_data_t *settings) {
    const char *rc = obs_data_get_string(settings, "rate_control");
    bool is_vbr = (!rc || strcmp(rc, "VBR") == 0);
    const char *const vbr_only[] = {"max_bitrate", "vbv_duration", "lookahead"};
    for (const char *name : vbr_only) {
        obs_property_t *p = obs_properties_get(props, name);
        if (p) {
            obs_property_set_visible(p, is_vbr);
        }
    }
    return true;
}

static obs_properties_t *vt_pro_properties_common(bool is_hevc) {
    obs_properties_t *props = obs_properties_create();

    obs_property_t *rc = obs_properties_add_list(props, "rate_control", obs_module_text("RateControl"),
                                                 OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(rc, obs_module_text("RateControl.VBR"), "VBR");
    obs_property_list_add_string(rc, obs_module_text("RateControl.CBR"), "CBR");
    obs_property_set_modified_callback(rc, rc_modified);

    obs_properties_add_int(props, "bitrate", obs_module_text("Bitrate"), 500, 100000, 100);
    obs_properties_add_int(props, "max_bitrate", obs_module_text("MaxBitrate"), 500, 150000, 50);
    obs_properties_add_float(props, "vbv_duration", obs_module_text("VBVDuration"), 0.5, 6.0, 0.5);
    obs_properties_add_int(props, "lookahead", obs_module_text("LookAhead"), 0, 30, 1);

    if (!is_hevc) {
        obs_property_t *qsm =
            obs_properties_add_list(props, "qsm_preset", obs_module_text("QSM"), OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
        obs_property_list_add_int(qsm, obs_module_text("QSM.6"), 6);
        obs_property_list_add_int(qsm, obs_module_text("QSM.7"), 7);
        obs_property_list_add_int(qsm, obs_module_text("QSM.3"), 3);
        obs_property_list_add_int(qsm, obs_module_text("QSM.1"), 1);
        obs_property_list_add_int(qsm, obs_module_text("QSM.2"), 2);
    }

    obs_properties_add_bool(props, "spatial_aq", obs_module_text("SpatialAQ"));
    obs_properties_add_bool(props, "bframes", obs_module_text("BFrames"));
    obs_properties_add_int(props, "keyint_sec", obs_module_text("KeyintSec"), 0, 10, 1);

    obs_property_t *prof = obs_properties_add_list(props, "profile", obs_module_text("Profile"), OBS_COMBO_TYPE_LIST,
                                                   OBS_COMBO_FORMAT_STRING);
    if (is_hevc) {
        obs_property_list_add_string(prof, "main", "main");
        obs_property_list_add_string(prof, "main10", "main10");
    } else {
        obs_property_list_add_string(prof, "high", "high");
        obs_property_list_add_string(prof, "main", "main");
    }

    return props;
}

static obs_properties_t *vt_pro_h264_properties(void *) {
    return vt_pro_properties_common(false);
}

static obs_properties_t *vt_pro_hevc_properties(void *) {
    return vt_pro_properties_common(true);
}

static const char *vt_pro_h264_name(void *) {
    return obs_module_text("Encoder.H264");
}

static const char *vt_pro_hevc_name(void *) {
    return obs_module_text("Encoder.HEVC");
}

static struct obs_encoder_info g_h264_info = {};
static struct obs_encoder_info g_hevc_info = {};

bool obs_module_load(void) {
    g_h264_info.id = "vt_pro_h264_hw";
    g_h264_info.type = OBS_ENCODER_VIDEO;
    g_h264_info.codec = "h264";
    g_h264_info.get_name = vt_pro_h264_name;
    g_h264_info.create = vt_pro_h264_create;
    g_h264_info.destroy = vt_pro_destroy;
    g_h264_info.encode = vt_pro_encode;
    g_h264_info.update = vt_pro_update;
    g_h264_info.get_defaults = vt_pro_h264_defaults;
    g_h264_info.get_properties = vt_pro_h264_properties;
    g_h264_info.get_extra_data = vt_pro_extra_data;
    g_h264_info.get_video_info = vt_pro_get_video_info;
    g_h264_info.caps = OBS_ENCODER_CAP_DYN_BITRATE;

    g_hevc_info.id = "vt_pro_hevc_hw";
    g_hevc_info.type = OBS_ENCODER_VIDEO;
    g_hevc_info.codec = "hevc";
    g_hevc_info.get_name = vt_pro_hevc_name;
    g_hevc_info.create = vt_pro_hevc_create;
    g_hevc_info.destroy = vt_pro_destroy;
    g_hevc_info.encode = vt_pro_encode;
    g_hevc_info.update = vt_pro_update;
    g_hevc_info.get_defaults = vt_pro_hevc_defaults;
    g_hevc_info.get_properties = vt_pro_hevc_properties;
    g_hevc_info.get_extra_data = vt_pro_extra_data;
    g_hevc_info.get_video_info = vt_pro_get_video_info;
    g_hevc_info.caps = OBS_ENCODER_CAP_DYN_BITRATE;

    obs_register_encoder(&g_h264_info);
    obs_register_encoder(&g_hevc_info);
    blog(LOG_INFO, "[obs-vt-pro] loaded");
    return true;
}

void obs_module_unload(void) {
    blog(LOG_INFO, "[obs-vt-pro] unloaded");
}
