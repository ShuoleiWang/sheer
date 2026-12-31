// Writes a short Dolby Vision profile 8.4 clip (HLG base, per-frame Dolby Vision metadata) with Apple's own
// encoder, for testing the player's Dolby Vision path without downloading anything.
//   clang -fobjc-arc -framework AVFoundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
//         -framework Foundation scripts/make_dolby_vision_test.m -o /tmp/make_dv && /tmp/make_dv out.mov 8
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: make_dv out.mov [seconds]\n"); return 2; }
        NSURL *url = [NSURL fileURLWithPath:@(argv[1])];
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
        int W = 1920, H = 1080, fps = 30, seconds = argc > 2 ? atoi(argv[2]) : 8;

        NSError *err = nil;
        AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&err];
        NSDictionary *settings = @{
            AVVideoCodecKey: AVVideoCodecTypeHEVC,
            AVVideoWidthKey: @(W), AVVideoHeightKey: @(H),
            AVVideoColorPropertiesKey: @{
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            },
            AVVideoCompressionPropertiesKey: @{
                AVVideoProfileLevelKey: (__bridge NSString *)kVTProfileLevel_HEVC_Main10_AutoLevel,
                AVVideoAverageBitRateKey: @(8000000),
                AVVideoMaxKeyFrameIntervalKey: @(30),
                (__bridge NSString *)kVTCompressionPropertyKey_HDRMetadataInsertionMode: (__bridge NSString *)kVTHDRMetadataInsertionMode_Auto,
            },
        };
        AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
        NSDictionary *pbAttrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
            (id)kCVPixelBufferWidthKey: @(W), (id)kCVPixelBufferHeightKey: @(H),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor =
            [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:pbAttrs];
        [writer addInput:input];
        if (![writer startWriting]) { fprintf(stderr, "startWriting: %s\n", writer.error.description.UTF8String); return 1; }
        [writer startSessionAtSourceTime:kCMTimeZero];

        VTHDRPerFrameMetadataGenerationSessionRef dv = NULL;
        NSDictionary *opts = @{(__bridge NSString *)kVTHDRPerFrameMetadataGenerationOptionsKey_HDRFormats:
                                   @[(__bridge NSString *)kVTHDRPerFrameMetadataGenerationHDRFormatType_DolbyVision]};
        OSStatus st = VTHDRPerFrameMetadataGenerationSessionCreate(NULL, fps, (__bridge CFDictionaryRef)opts, &dv);
        fprintf(stderr, "metadata session: %d\n", (int)st);

        for (int i = 0; i < fps * seconds; i++) {
            while (!input.isReadyForMoreMediaData) usleep(2000);
            CVPixelBufferRef pb = NULL;
            CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &pb);
            if (!pb) { fprintf(stderr, "no pixel buffer\n"); return 1; }
            CVPixelBufferLockBaseAddress(pb, 0);
            uint16_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
            size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2;
            uint16_t *c = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
            size_t cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2;
            int bar = (i * 12) % W;
            for (int r = 0; r < H; r++) {
                for (int x = 0; x < W; x++) {
                    // Top half: grey ramp in HLG code values; bottom half: eight flat levels; a bright bar sweeps across.
                    int v = r < H / 2 ? 64 + (876 * x) / W : 64 + 876 * (x * 8 / W) / 7;
                    if (abs(x - bar) < 20 && r > H / 4 && r < 3 * H / 4) v = 940;
                    y[r * ys + x] = (uint16_t)(v << 6);
                }
            }
            for (int r = 0; r < H / 2; r++) {
                for (int x = 0; x < W / 2; x++) {
                    // Colour only in the bottom-right quarter, so hue errors are easy to see.
                    int cb = 512, cr = 512;
                    if (r > H / 4 && x > W / 4) { int k = (x - W / 4) * 6 / (W / 4); cb = 512 + (k % 2 ? 180 : -180); cr = 512 + (k % 3 ? 160 : -160); }
                    c[r * cs + 2 * x] = (uint16_t)(cb << 6);
                    c[r * cs + 2 * x + 1] = (uint16_t)(cr << 6);
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, 0);
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
            if (dv) {
                st = VTHDRPerFrameMetadataGenerationSessionAttachMetadata(dv, pb, i == 0);
                if (st != noErr && i == 0) fprintf(stderr, "attach metadata: %d\n", (int)st);
            }
            if (![adaptor appendPixelBuffer:pb withPresentationTime:CMTimeMake(i, fps)]) {
                fprintf(stderr, "append failed: %s\n", writer.error.description.UTF8String);
                return 1;
            }
            CVPixelBufferRelease(pb);
        }
        [input markAsFinished];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (dv) CFRelease(dv);
        fprintf(stderr, "writer status %ld %s\n", (long)writer.status, writer.error ? writer.error.description.UTF8String : "ok");
    }
    return 0;
}
