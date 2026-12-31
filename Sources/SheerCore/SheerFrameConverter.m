#import "SheerInternal.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreImage/CoreImage.h>

static CFDataRef SheerCreateMasteringData(const AVMasteringDisplayMetadata *m) CF_RETURNS_RETAINED {
    if (!m || !m->has_primaries || !m->has_luminance) return NULL;
    uint8_t b[24];
    // SEI order is G, B, R; FFmpeg stores R, G, B.
    static const int order[3] = {1, 2, 0};
    int o = 0;
    for (int i = 0; i < 3; i++) {
        for (int c = 0; c < 2; c++) {
            uint16_t v = (uint16_t)lrint(av_q2d(m->display_primaries[order[i]][c]) * 50000.0);
            b[o++] = v >> 8; b[o++] = v & 0xFF;
        }
    }
    for (int c = 0; c < 2; c++) {
        uint16_t v = (uint16_t)lrint(av_q2d(m->white_point[c]) * 50000.0);
        b[o++] = v >> 8; b[o++] = v & 0xFF;
    }
    uint32_t maxL = (uint32_t)llrint(av_q2d(m->max_luminance) * 10000.0);
    uint32_t minL = (uint32_t)llrint(av_q2d(m->min_luminance) * 10000.0);
    b[o++] = maxL >> 24; b[o++] = (maxL >> 16) & 0xFF; b[o++] = (maxL >> 8) & 0xFF; b[o++] = maxL & 0xFF;
    b[o++] = minL >> 24; b[o++] = (minL >> 16) & 0xFF; b[o++] = (minL >> 8) & 0xFF; b[o++] = minL & 0xFF;
    return CFDataCreate(NULL, b, 24);
}

static CFDataRef SheerCreateLightLevelData(const AVContentLightMetadata *c) CF_RETURNS_RETAINED {
    if (!c || (c->MaxCLL == 0 && c->MaxFALL == 0)) return NULL;
    uint8_t b[4] = {(uint8_t)(c->MaxCLL >> 8), (uint8_t)(c->MaxCLL & 0xFF),
                    (uint8_t)(c->MaxFALL >> 8), (uint8_t)(c->MaxFALL & 0xFF)};
    return CFDataCreate(NULL, b, 4);
}

static BOOL SheerHasAttachment(CVBufferRef buf, CFStringRef key) {
    CFTypeRef v = CVBufferCopyAttachment(buf, key, NULL);
    if (v) { CFRelease(v); return YES; }
    return NO;
}

@implementation SheerFrameConverter {
    CVPixelBufferPoolRef _pool;
    int _poolW, _poolH;
    OSType _poolFmt;
    struct SwsContext *_sws;
    enum AVColorPrimaries _sPri;
    enum AVColorTransferCharacteristic _sTrc;
    enum AVColorSpace _sSpc;
    AVRational _sar;
    CFDataRef _mastering, _cll;
}

- (instancetype)init {
    if ((self = [super init])) {
        _sPri = AVCOL_PRI_UNSPECIFIED;
        _sTrc = AVCOL_TRC_UNSPECIFIED;
        _sSpc = AVCOL_SPC_UNSPECIFIED;
        _sar = (AVRational){0, 1};
    }
    return self;
}

- (void)dealloc {
    if (_pool) CVPixelBufferPoolRelease(_pool);
    if (_sws) sws_freeContext(_sws);
    if (_mastering) CFRelease(_mastering);
    if (_cll) CFRelease(_cll);
}

- (void)setStreamParameters:(const AVCodecParameters *)par {
    _sPri = par->color_primaries;
    _sTrc = par->color_trc;
    _sSpc = par->color_space;
    _sar = par->sample_aspect_ratio;
    const AVPacketSideData *sd = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data,
                                                         AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    if (sd && sd->size >= sizeof(AVMasteringDisplayMetadata)) {
        if (_mastering) CFRelease(_mastering);
        _mastering = SheerCreateMasteringData((const AVMasteringDisplayMetadata *)sd->data);
    }
    sd = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    if (sd && sd->size >= sizeof(AVContentLightMetadata)) {
        if (_cll) CFRelease(_cll);
        _cll = SheerCreateLightLevelData((const AVContentLightMetadata *)sd->data);
    }
}

- (CVPixelBufferRef)newBufferWithFormat:(OSType)fmt width:(int)w height:(int)h CF_RETURNS_RETAINED {
    if (!_pool || _poolW != w || _poolH != h || _poolFmt != fmt) {
        if (_pool) { CVPixelBufferPoolRelease(_pool); _pool = NULL; }
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (id)kCVPixelBufferWidthKey: @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &_pool) != kCVReturnSuccess) {
            _pool = NULL;
            return NULL;
        }
        _poolW = w; _poolH = h; _poolFmt = fmt;
    }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &pb) != kCVReturnSuccess) return NULL;
    return pb;
}

static void SheerCopyPlane(uint8_t *dst, size_t dstStride, const uint8_t *src, int srcStride, size_t bytesPerRow, int rows) {
    if ((size_t)srcStride == dstStride) {
        memcpy(dst, src, dstStride * (size_t)(rows - 1) + bytesPerRow);
        return;
    }
    for (int y = 0; y < rows; y++) memcpy(dst + dstStride * y, src + (ptrdiff_t)srcStride * y, bytesPerRow);
}

- (CVPixelBufferRef)softwareBufferForFrame:(AVFrame *)f CF_RETURNS_RETAINED {
    enum AVPixelFormat src = (enum AVPixelFormat)f->format;
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(src);
    if (!desc || f->width <= 0 || f->height <= 0) return NULL;
    int w = f->width, h = f->height;
    int depth = desc->comp[0].depth;
    BOOL rgb = (desc->flags & (AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL)) != 0;
    BOOL full = f->color_range == AVCOL_RANGE_JPEG ||
                src == AV_PIX_FMT_YUVJ420P || src == AV_PIX_FMT_YUVJ422P || src == AV_PIX_FMT_YUVJ444P;
    int cw = desc->log2_chroma_w, ch = desc->log2_chroma_h;
    if (desc->nb_components < 3) { cw = 1; ch = 1; }   // gray: carry it as 4:2:0 with neutral chroma

    OSType cv;
    enum AVPixelFormat dst;
    if (rgb) {
        cv = kCVPixelFormatType_32BGRA; dst = AV_PIX_FMT_BGRA;
    } else if (depth <= 8) {
        if (cw == 1 && ch == 1) {
            cv = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            dst = AV_PIX_FMT_NV12;
        } else if (cw == 1 && ch == 0) {
            cv = full ? kCVPixelFormatType_422YpCbCr8BiPlanarFullRange : kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange;
            dst = AV_PIX_FMT_NV16;
        } else {
            cv = full ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange;
            dst = AV_PIX_FMT_NV24;
        }
    } else {
        if (cw == 1 && ch == 1) {
            cv = full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
            dst = AV_PIX_FMT_P010LE;
        } else if (cw == 1 && ch == 0) {
            cv = full ? kCVPixelFormatType_422YpCbCr10BiPlanarFullRange : kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange;
            dst = AV_PIX_FMT_P210LE;
        } else {
            cv = full ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange : kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange;
            dst = AV_PIX_FMT_P410LE;
        }
    }

    CVPixelBufferRef pb = [self newBufferWithFormat:cv width:w height:h];
    if (!pb) return NULL;
    CVPixelBufferLockBaseAddress(pb, 0);
    BOOL ok = YES;

    if (dst == AV_PIX_FMT_NV12 && (src == AV_PIX_FMT_YUV420P || src == AV_PIX_FMT_YUVJ420P)) {
        uint8_t *dy = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t sy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        SheerCopyPlane(dy, sy, f->data[0], f->linesize[0], (size_t)w, h);
        uint8_t *duv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t suv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        int cwid = (w + 1) / 2, chei = (h + 1) / 2;
        for (int y = 0; y < chei; y++) {
            const uint8_t *restrict u = f->data[1] + (ptrdiff_t)f->linesize[1] * y;
            const uint8_t *restrict v = f->data[2] + (ptrdiff_t)f->linesize[2] * y;
            uint8_t *restrict d = duv + suv * y;
            for (int x = 0; x < cwid; x++) { d[2 * x] = u[x]; d[2 * x + 1] = v[x]; }
        }
    } else if (dst == AV_PIX_FMT_P010LE && src == AV_PIX_FMT_YUV420P10LE) {
        uint8_t *dy = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t sy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        for (int y = 0; y < h; y++) {
            const uint16_t *restrict s = (const uint16_t *)(f->data[0] + (ptrdiff_t)f->linesize[0] * y);
            uint16_t *restrict d = (uint16_t *)(dy + sy * y);
            for (int x = 0; x < w; x++) d[x] = (uint16_t)(s[x] << 6);
        }
        uint8_t *duv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t suv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        int cwid = (w + 1) / 2, chei = (h + 1) / 2;
        for (int y = 0; y < chei; y++) {
            const uint16_t *restrict u = (const uint16_t *)(f->data[1] + (ptrdiff_t)f->linesize[1] * y);
            const uint16_t *restrict v = (const uint16_t *)(f->data[2] + (ptrdiff_t)f->linesize[2] * y);
            uint16_t *restrict d = (uint16_t *)(duv + suv * y);
            for (int x = 0; x < cwid; x++) { d[2 * x] = (uint16_t)(u[x] << 6); d[2 * x + 1] = (uint16_t)(v[x] << 6); }
        }
    } else {
        _sws = sws_getCachedContext(_sws, w, h, src, w, h, dst, SWS_BILINEAR, NULL, NULL, NULL);
        if (!_sws) {
            ok = NO;
        } else {
            if (!rgb) {
                // Same matrix and range on both sides: the conversion only repacks samples.
                int spc = f->colorspace == AVCOL_SPC_UNSPECIFIED ? (h > 576 ? SWS_CS_ITU709 : SWS_CS_ITU601) : f->colorspace;
                const int *coef = sws_getCoefficients(spc);
                sws_setColorspaceDetails(_sws, coef, full, coef, full, 0, 1 << 16, 1 << 16);
            }
            uint8_t *dd[4] = {0};
            int ds[4] = {0};
            if (CVPixelBufferIsPlanar(pb)) {
                size_t n = CVPixelBufferGetPlaneCount(pb);
                for (size_t i = 0; i < n && i < 4; i++) {
                    dd[i] = CVPixelBufferGetBaseAddressOfPlane(pb, i);
                    ds[i] = (int)CVPixelBufferGetBytesPerRowOfPlane(pb, i);
                }
            } else {
                dd[0] = CVPixelBufferGetBaseAddress(pb);
                ds[0] = (int)CVPixelBufferGetBytesPerRow(pb);
            }
            int r = sws_scale(_sws, (const uint8_t *const *)f->data, f->linesize, 0, h, dd, ds);
            ok = r > 0;
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    if (!ok) { CVPixelBufferRelease(pb); return NULL; }
    return pb;
}

- (void)attachColorOfFrame:(AVFrame *)f toBuffer:(CVPixelBufferRef)pb hardware:(BOOL)hw {
    OSType cv = CVPixelBufferGetPixelFormatType(pb);
    BOOL rgb = (cv == kCVPixelFormatType_32BGRA);

    enum AVColorPrimaries pri = f->color_primaries != AVCOL_PRI_UNSPECIFIED ? f->color_primaries : _sPri;
    enum AVColorTransferCharacteristic trc = f->color_trc != AVCOL_TRC_UNSPECIFIED ? f->color_trc : _sTrc;
    enum AVColorSpace spc = f->colorspace != AVCOL_SPC_UNSPECIFIED ? f->colorspace : _sSpc;

    // Untagged video: guess from the picture size, the way every player does.
    BOOL hd = f->height > 576 || f->width > 1024;
    if (pri == AVCOL_PRI_UNSPECIFIED && !(hw && SheerHasAttachment(pb, kCVImageBufferColorPrimariesKey)))
        pri = hd ? AVCOL_PRI_BT709 : (f->height == 576 || f->height == 288 ? AVCOL_PRI_BT470BG : AVCOL_PRI_SMPTE170M);
    if (trc == AVCOL_TRC_UNSPECIFIED && !(hw && SheerHasAttachment(pb, kCVImageBufferTransferFunctionKey)))
        trc = rgb ? AVCOL_TRC_IEC61966_2_1 : AVCOL_TRC_BT709;
    if (spc == AVCOL_SPC_UNSPECIFIED && !(hw && SheerHasAttachment(pb, kCVImageBufferYCbCrMatrixKey)))
        spc = hd ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M;

    if (pri != AVCOL_PRI_UNSPECIFIED) {
        CFStringRef s = av_map_videotoolbox_color_primaries_from_av(pri);
        if (!s) s = kCVImageBufferColorPrimaries_ITU_R_709_2;
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, s, kCVAttachmentMode_ShouldPropagate);
    }
    if (trc != AVCOL_TRC_UNSPECIFIED) {
        CFStringRef s = av_map_videotoolbox_color_trc_from_av(trc);
        if (!s) s = kCVImageBufferTransferFunction_ITU_R_709_2;
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, s, kCVAttachmentMode_ShouldPropagate);
    }
    if (!rgb && spc != AVCOL_SPC_UNSPECIFIED && spc != AVCOL_SPC_RGB) {
        CFStringRef s = av_map_videotoolbox_color_matrix_from_av(spc);
        if (!s) s = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, s, kCVAttachmentMode_ShouldPropagate);
    }
    if (!rgb && f->chroma_location != AVCHROMA_LOC_UNSPECIFIED) {
        CFStringRef s = av_map_videotoolbox_chroma_loc_from_av(f->chroma_location);
        if (s) CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, s, kCVAttachmentMode_ShouldPropagate);
    }

    if (!SheerHasAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey)) {
        CFDataRef d = NULL;
        AVFrameSideData *sd = av_frame_get_side_data(f, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA);
        if (sd) d = SheerCreateMasteringData((const AVMasteringDisplayMetadata *)sd->data);
        else if (_mastering) d = CFRetain(_mastering);
        if (d) {
            CVBufferSetAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey, d, kCVAttachmentMode_ShouldPropagate);
            CFRelease(d);
        }
    }
    if (!SheerHasAttachment(pb, kCVImageBufferContentLightLevelInfoKey)) {
        CFDataRef d = NULL;
        AVFrameSideData *sd = av_frame_get_side_data(f, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL);
        if (sd) d = SheerCreateLightLevelData((const AVContentLightMetadata *)sd->data);
        else if (_cll) d = CFRetain(_cll);
        if (d) {
            CVBufferSetAttachment(pb, kCVImageBufferContentLightLevelInfoKey, d, kCVAttachmentMode_ShouldPropagate);
            CFRelease(d);
        }
    }

    AVRational sar = f->sample_aspect_ratio.num > 0 ? f->sample_aspect_ratio : _sar;
    if (sar.num > 0 && sar.den > 0 && sar.num != sar.den) {
        NSDictionary *par = @{
            (id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey: @(sar.num),
            (id)kCVImageBufferPixelAspectRatioVerticalSpacingKey: @(sar.den),
        };
        CVBufferSetAttachment(pb, kCVImageBufferPixelAspectRatioKey, (__bridge CFDictionaryRef)par,
                              kCVAttachmentMode_ShouldPropagate);
    }
}

- (CVPixelBufferRef)copyPixelBufferForFrame:(AVFrame *)frame {
    CVPixelBufferRef pb = NULL;
    BOOL hw = frame->format == AV_PIX_FMT_VIDEOTOOLBOX;
    if (hw) {
        pb = (CVPixelBufferRef)frame->data[3];
        if (!pb) return NULL;
        CVPixelBufferRetain(pb);
    } else {
        pb = [self softwareBufferForFrame:frame];
        if (!pb) return NULL;
    }
    [self attachColorOfFrame:frame toBuffer:pb hardware:hw];
    return pb;
}

@end

CGImageRef SheerCreateImageFromPixelBuffer(CVPixelBufferRef pb, NSInteger maxWidth) {
    if (!pb) return NULL;
    static CIContext *ctx;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ctx = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}]; });

    CIImage *img = [CIImage imageWithCVPixelBuffer:pb];
    if (!img) return NULL;
    // Square the pixels, so anamorphic video comes out in its display shape.
    CGFloat sx = 1;
    NSDictionary *par = CFBridgingRelease(CVBufferCopyAttachment(pb, kCVImageBufferPixelAspectRatioKey, NULL));
    if ([par isKindOfClass:NSDictionary.class]) {
        double hs = [par[(id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey] doubleValue];
        double vs = [par[(id)kCVImageBufferPixelAspectRatioVerticalSpacingKey] doubleValue];
        if (hs > 0 && vs > 0) sx = hs / vs;
    }
    CGFloat scale = 1;
    CGFloat w = img.extent.size.width * sx;
    if (maxWidth > 0 && w > maxWidth) scale = (CGFloat)maxWidth / w;
    if (sx != 1 || scale != 1)
        img = [img imageByApplyingTransform:CGAffineTransformMakeScale(sx * scale, scale)
                     highQualityDownsample:YES];

    CFStringRef trc = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, NULL);
    BOOL hdr = trc && (CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) ||
                       CFEqual(trc, kCVImageBufferTransferFunction_ITU_R_2100_HLG));
    if (trc) CFRelease(trc);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(hdr ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB);
    if (hdr) {
        // Bring HDR into the SDR range for a still, instead of clipping the highlights.
        CIFilter *tm = [CIFilter filterWithName:@"CIToneMapHeadroom"];
        if (tm) {
            [tm setValue:img forKey:kCIInputImageKey];
            [tm setValue:@1.0 forKey:@"inputTargetHeadroom"];
            if (tm.outputImage) img = tm.outputImage;
        }
    }
    CGRect r = CGRectIntegral(img.extent);
    CGImageRef out = [ctx createCGImage:img fromRect:r format:kCIFormatRGBA8 colorSpace:cs];
    CGColorSpaceRelease(cs);
    return out;
}
