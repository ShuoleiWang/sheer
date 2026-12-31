#import "SheerInternal.h"
#import <VideoToolbox/VideoToolbox.h>

static enum AVPixelFormat SheerThumbGetFormat(AVCodecContext *ctx, const enum AVPixelFormat *fmts) {
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++)
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) return *p;
    return avcodec_default_get_format(ctx, fmts);
}

@implementation SheerThumbnailer {
    NSURL *_url;
    dispatch_queue_t _queue;
    atomic_ullong _latest;
    atomic_bool _dead;
    // queue-confined
    AVFormatContext *_ic;
    AVCodecContext *_ctx;
    AVBufferRef *_hw;
    SheerFrameConverter *_conv;
    int _vIdx;
    double _startTime;
    BOOL _opened, _failed;
    NSMutableDictionary<NSNumber *, id> *_cache;      // keyframe pts (ms) -> CGImage
    NSMutableArray<NSNumber *> *_cacheOrder;
}

static int SheerThumbInterrupt(void *opaque) {
    SheerThumbnailer *t = (__bridge SheerThumbnailer *)opaque;
    return atomic_load(&t->_dead) ? 1 : 0;
}

- (instancetype)initWithURL:(NSURL *)url {
    if ((self = [super init])) {
        _url = url;
        _queue = dispatch_queue_create("sheer.thumbs", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        _cache = [NSMutableDictionary dictionary];
        _cacheOrder = [NSMutableArray array];
        _vIdx = -1;
    }
    return self;
}

- (void)invalidate {
    atomic_store(&_dead, true);
    dispatch_async(_queue, ^{ [self teardown]; });
}

- (void)teardown {
    if (_ctx) avcodec_free_context(&_ctx);
    if (_hw) av_buffer_unref(&_hw);
    if (_ic) avformat_close_input(&_ic);
    [_cache removeAllObjects];
    [_cacheOrder removeAllObjects];
    _opened = NO;
    _failed = YES;
}

- (BOOL)openIfNeeded {
    if (_opened) return YES;
    if (_failed) return NO;
    _failed = YES;
    AVFormatContext *ic = avformat_alloc_context();
    ic->interrupt_callback.callback = SheerThumbInterrupt;
    ic->interrupt_callback.opaque = (__bridge void *)self;
    const char *path = _url.isFileURL ? _url.path.fileSystemRepresentation : _url.absoluteString.UTF8String;
    if (avformat_open_input(&ic, path, NULL, NULL) < 0) return NO;
    _ic = ic;
    if (avformat_find_stream_info(ic, NULL) < 0) return NO;
    _vIdx = av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (_vIdx < 0 || (ic->streams[_vIdx]->disposition & AV_DISPOSITION_ATTACHED_PIC)) return NO;
    for (unsigned i = 0; i < ic->nb_streams; i++)
        ic->streams[i]->discard = (int)i == _vIdx ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    AVStream *st = ic->streams[_vIdx];
    const AVCodec *codec = NULL;
    if (st->codecpar->codec_id == AV_CODEC_ID_AV1) {
        if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) codec = avcodec_find_decoder_by_name("av1");
        if (!codec) codec = avcodec_find_decoder_by_name("libdav1d");
    }
    if (!codec) codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) return NO;
    _ctx = avcodec_alloc_context3(codec);
    avcodec_parameters_to_context(_ctx, st->codecpar);
    _ctx->pkt_timebase = st->time_base;
    _ctx->thread_count = 2;
    if (av_hwdevice_ctx_create(&_hw, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) >= 0) {
        _ctx->hw_device_ctx = av_buffer_ref(_hw);
        _ctx->get_format = SheerThumbGetFormat;
    }
    if (avcodec_open2(_ctx, codec, NULL) < 0) return NO;
    _conv = [SheerFrameConverter new];
    [_conv setStreamParameters:st->codecpar];
    _startTime = ic->start_time != AV_NOPTS_VALUE ? (double)ic->start_time / AV_TIME_BASE : 0;
    _opened = YES;
    _failed = NO;
    return YES;
}

- (CGImageRef)decodeNear:(double)seconds maxWidth:(NSInteger)maxWidth actual:(double *)actual CF_RETURNS_RETAINED {
    AVStream *st = _ic->streams[_vIdx];
    double tb = av_q2d(st->time_base);
    int64_t ts = (int64_t)llround((seconds + _startTime) * AV_TIME_BASE);
    if (avformat_seek_file(_ic, -1, INT64_MIN, ts, ts, 0) < 0 &&
        av_seek_frame(_ic, -1, ts, AVSEEK_FLAG_BACKWARD) < 0) return NULL;
    avcodec_flush_buffers(_ctx);

    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    CGImageRef image = NULL;
    BOOL keyChecked = NO;
    int sent = 0;
    while (!image && !atomic_load(&_dead) && sent < 120) {
        int r = av_read_frame(_ic, pkt);
        if (r < 0) {
            avcodec_send_packet(_ctx, NULL);
        } else if (pkt->stream_index != _vIdx) {
            av_packet_unref(pkt);
            continue;
        } else {
            if (!keyChecked) {
                keyChecked = YES;
                double kpts = (pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts) * tb - _startTime;
                NSNumber *key = @((long long)llround(kpts * 1000));
                id cached = _cache[key];
                if (cached) {
                    image = CGImageRetain((__bridge CGImageRef)cached);
                    *actual = kpts;
                    av_packet_unref(pkt);
                    break;
                }
            }
            avcodec_send_packet(_ctx, pkt);
            av_packet_unref(pkt);
            sent++;
        }
        int rr = avcodec_receive_frame(_ctx, frame);
        if (rr == 0) {
            CVPixelBufferRef pb = [_conv copyPixelBufferForFrame:frame];
            int64_t fts = frame->best_effort_timestamp != AV_NOPTS_VALUE ? frame->best_effort_timestamp : frame->pts;
            double fpts = fts != AV_NOPTS_VALUE ? fts * tb - _startTime : seconds;
            av_frame_unref(frame);
            if (pb) {
                image = SheerCreateImageFromPixelBuffer(pb, maxWidth);
                CVPixelBufferRelease(pb);
                if (image) {
                    *actual = fpts;
                    NSNumber *key = @((long long)llround(fpts * 1000));
                    _cache[key] = (__bridge id)image;
                    [_cacheOrder addObject:key];
                    if (_cacheOrder.count > 240) {
                        [_cache removeObjectForKey:_cacheOrder.firstObject];
                        [_cacheOrder removeObjectAtIndex:0];
                    }
                }
            }
            break;
        }
        if (r < 0) break;
    }
    av_frame_free(&frame);
    av_packet_free(&pkt);
    return image;
}

- (void)requestImageAtTime:(double)seconds maxWidth:(NSInteger)maxWidth
                completion:(void (^)(CGImageRef _Nullable, double))completion {
    unsigned long long ticket = atomic_fetch_add(&_latest, 1) + 1;
    dispatch_async(_queue, ^{
        // Only the newest request is worth decoding; the pointer has moved on from the others.
        if (ticket != atomic_load(&self->_latest) || atomic_load(&self->_dead)) return;
        if (![self openIfNeeded]) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NULL, seconds); });
            return;
        }
        double actual = seconds;
        CGImageRef img = [self decodeNear:seconds maxWidth:maxWidth actual:&actual];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ticket == atomic_load(&self->_latest) && !atomic_load(&self->_dead)) completion(img, actual);
            if (img) CGImageRelease(img);
        });
    });
}

@end
