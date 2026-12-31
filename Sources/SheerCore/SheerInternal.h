#import "SheerPlayer.h"
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <pthread.h>
#import <stdatomic.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>
#include <libavutil/display.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/pixdesc.h>
#include <libavutil/imgutils.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_videotoolbox.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/channel_layout.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersrc.h>
#include <libavfilter/buffersink.h>

NS_ASSUME_NONNULL_BEGIN

// ---------------------------------------------------------------- packet queue

typedef struct SheerPacketNode {
    AVPacket *_Nullable pkt;   // NULL marks end of stream
    int serial;
    struct SheerPacketNode *_Nullable next;
} SheerPacketNode;

typedef struct SheerPacketQueue {
    SheerPacketNode *_Nullable first, *_Nullable last;
    int count;
    int64_t bytes;
    int64_t duration;          // sum of packet durations, stream time base
    bool aborted;
    pthread_mutex_t mu;
    pthread_cond_t cv;
} SheerPacketQueue;

void SheerQueueInit(SheerPacketQueue *q);
void SheerQueueDestroy(SheerPacketQueue *q);
void SheerQueueFlush(SheerPacketQueue *q);
void SheerQueueAbort(SheerPacketQueue *q);
void SheerQueueRestart(SheerPacketQueue *q);
/// Takes ownership of `pkt` (NULL = end-of-stream marker).
void SheerQueuePut(SheerPacketQueue *q, AVPacket *_Nullable pkt, int serial);
/// Blocks. Returns 1 with a packet, 2 for an end-of-stream marker, -1 when aborted.
int SheerQueueGet(SheerPacketQueue *q, AVPacket *_Nullable *_Nonnull outPkt, int *outSerial);

// ---------------------------------------------------------------- model objects

@interface SheerTrack ()
@property (nonatomic, readwrite) NSInteger trackID;
@property (nonatomic, readwrite) SheerTrackKind kind;
@property (nonatomic, readwrite, copy) NSString *codec;
@property (nonatomic, readwrite, copy, nullable) NSString *language;
@property (nonatomic, readwrite, copy, nullable) NSString *title;
@property (nonatomic, readwrite) BOOL isDefault;
@property (nonatomic, readwrite) BOOL isForced;
@property (nonatomic, readwrite) BOOL isExternal;
@property (nonatomic, readwrite) NSInteger channels;
@property (nonatomic, readwrite) NSInteger sampleRate;
@property (nonatomic, readwrite) BOOL isAtmos;
@property (nonatomic, readwrite) NSInteger width;
@property (nonatomic, readwrite) NSInteger height;
@end

@interface SheerMediaInfo ()
@property (nonatomic, readwrite, copy) NSString *container;
@property (nonatomic, readwrite) double duration;
@property (nonatomic, readwrite) int64_t bitRate;
@property (nonatomic, readwrite, copy) NSString *videoCodec;
@property (nonatomic, readwrite) NSInteger width;
@property (nonatomic, readwrite) NSInteger height;
@property (nonatomic, readwrite) CGSize displaySize;
@property (nonatomic, readwrite) double frameRate;
@property (nonatomic, readwrite) NSInteger bitDepth;
@property (nonatomic, readwrite, copy) NSString *pixelFormat;
@property (nonatomic, readwrite, copy) NSString *colorDescription;
@property (nonatomic, readwrite) SheerHDRKind hdr;
@property (nonatomic, readwrite) NSInteger dolbyVisionProfile;
@property (nonatomic, readwrite) BOOL dolbyVisionRendered;
@property (nonatomic, readwrite) BOOL hardwareDecoding;
@property (nonatomic, readwrite) BOOL interlaced;
@property (nonatomic, readwrite) NSInteger rotation;
@end

@interface SheerSubtitleRun ()
@property (nonatomic, readwrite, copy) NSString *text;
@property (nonatomic, readwrite, copy, nullable) NSString *fontName;
@property (nonatomic, readwrite) double fontSize;
@property (nonatomic, readwrite) BOOL bold, italic, underline, strikeout;
@property (nonatomic, readwrite) uint32_t primaryColor, outlineColor, shadowColor;
@property (nonatomic, readwrite) BOOL hasColor;
@property (nonatomic, readwrite) double outline, shadow;
@end

@interface SheerSubtitleCue ()
@property (nonatomic, readwrite) double start, end;
@property (nonatomic, readwrite) NSInteger layer;
@property (nonatomic, readwrite) NSInteger alignment;
@property (nonatomic, readwrite) BOOL hasPosition;
@property (nonatomic, readwrite) CGPoint position;
@property (nonatomic, readwrite) double marginL, marginR, marginV;
@property (nonatomic, readwrite) double fadeIn, fadeOut;
@property (nonatomic, readwrite) CGSize scriptSize;
@property (nonatomic, readwrite) BOOL styled;
@property (nonatomic, readwrite, copy) NSArray<SheerSubtitleRun *> *runs;
@property (nonatomic, readwrite, nullable) CGImageRef image;
@property (nonatomic, readwrite) CGRect imageRect;
@property (nonatomic, readwrite) uint64_t serial;
@property (nonatomic) uint64_t dedupeKey;
@end

@interface SheerPlaybackStats ()
@property (nonatomic, readwrite) NSInteger decodedFrames;
@property (nonatomic, readwrite) NSInteger lateFramesSkipped;
@property (nonatomic, readwrite) NSInteger rendererTotalFrames;
@property (nonatomic, readwrite) NSInteger rendererDroppedFrames;
@property (nonatomic, readwrite) NSInteger rendererOptimizedFrames;
@property (nonatomic, readwrite) double rendererFrameDelay;
@property (nonatomic, readwrite) double openSeconds;
@property (nonatomic, readwrite) double firstFrameSeconds;
@property (nonatomic, readwrite) double lastSeekSeconds;
@property (nonatomic, readwrite) NSInteger videoPacketsQueued, audioPacketsQueued;
@property (nonatomic, readwrite) double demuxCacheSeconds;
@end

// ---------------------------------------------------------------- subtitles

/// Holds the decoded cues of one subtitle track. Thread-safe.
@interface SheerSubtitleStore : NSObject
@property (atomic, readonly) uint64_t generation;
/// Reads script size and styles from the decoder's ASS header.
- (void)configureWithCodecContext:(AVCodecContext *)ctx videoSize:(CGSize)videoSize;
/// `pts` is in seconds on the player's timeline; `packetDuration` is used when the subtitle has no end time.
- (void)addSubtitle:(AVSubtitle *)sub pts:(double)pts packetDuration:(double)packetDuration;
- (NSArray<SheerSubtitleCue *> *)cuesAtTime:(double)time;
- (void)clear;
/// Decodes a whole subtitle file into a new store. Returns nil if it cannot be read.
+ (nullable SheerSubtitleStore *)storeWithFileURL:(NSURL *)url videoSize:(CGSize)videoSize
                                         codec:(NSString *_Nullable *_Nullable)outCodec;
@end

// ---------------------------------------------------------------- video frames

/// Turns decoded frames into display-ready pixel buffers. Not thread-safe; one per decoder thread.
@interface SheerFrameConverter : NSObject
/// Fallback colour description when a frame carries none (from the container).
- (void)setStreamParameters:(const AVCodecParameters *)par;
- (nullable CVPixelBufferRef)copyPixelBufferForFrame:(AVFrame *)frame CF_RETURNS_RETAINED;
@end

// ---------------------------------------------------------------- audio output

/// Where the audio clock stands: media time `media` is heard at host time `host`.
typedef struct {
    double media;
    double mediaRate;   // media seconds per second of output
    uint64_t host;      // mach_absolute_time units
    uint64_t gen;       // increases with every render cycle
    bool valid;         // NO when the cycle played no samples
} SheerAudioAnchor;

double SheerHostToSeconds(uint64_t host);

/// A low-latency PCM output that keeps running, so starting and seeking cost one render cycle.
/// One writer thread; `anchor`, `flush`, `setPlaying:` and the volume may be used from any thread.
@interface SheerAudioOutput : NSObject
/// 0…2; above 1 the signal is boosted and clipped.
@property (nonatomic) float volume;
@property (nonatomic) BOOL muted;
@property (nonatomic, readonly) int channels;
@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) double outputLatency;
@property (nonatomic, readonly) int queuedFrames;
@property (nonatomic, readonly) int writableFrames;
@property (nonatomic, readonly) BOOL isPlaying;
+ (int)outputDeviceChannelCount;
/// The format the output takes, fixed when it first starts: interleaved float at the device's own rate.
@property (nonatomic, readonly) uint64_t channelMask;
/// Set before the first `start`: send 5.1/7.1 to devices with that many channels instead of stereo.
@property (nonatomic) BOOL allowMultichannel;
/// NO until the first successful `start`, or when there is no output device.
@property (nonatomic, readonly) BOOL isAvailable;
@property (nonatomic, readonly) BOOL isRunning;
/// Starts the output unit; returns when the device accepted it. Safe to call again and from any thread.
- (BOOL)start;
/// Lets the device sleep. What is queued stays.
- (void)stop;
/// Stops and starts the unit: the way out when the device stopped calling back (after sleep, say).
- (void)restart;
/// While not playing the output renders silence and consumes nothing.
- (void)setPlaying:(BOOL)playing;
/// Drops everything queued.
- (void)flush;
/// `media` is the media time of the first frame; `mpf` the media seconds one frame covers.
- (void)writeFrames:(const float *)frames count:(int)count media:(double)media mediaPerFrame:(double)mpf;
- (SheerAudioAnchor)anchor;
- (void)shutdown;
@end

CGImageRef _Nullable SheerCreateImageFromPixelBuffer(CVPixelBufferRef pixelBuffer, NSInteger maxWidth) CF_RETURNS_RETAINED;

static inline double SheerNow(void) { return CACurrentMediaTime(); }
NSError *SheerError(int averror, NSString *what);

NS_ASSUME_NONNULL_END
