#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SheerTrackKind) {
    SheerTrackKindVideo = 0,
    SheerTrackKindAudio = 1,
    SheerTrackKindSubtitle = 2,
};

typedef NS_ENUM(NSInteger, SheerPlayerState) {
    SheerPlayerStateIdle = 0,
    SheerPlayerStateOpening,
    SheerPlayerStatePaused,
    SheerPlayerStatePlaying,
    SheerPlayerStateEnded,
    SheerPlayerStateFailed,
};

typedef NS_ENUM(NSInteger, SheerHDRKind) {
    SheerHDRKindSDR = 0,
    SheerHDRKindHDR10,
    SheerHDRKindHLG,
    SheerHDRKindDolbyVision,
};

/// One selectable stream. `trackID` is stable for the lifetime of an opened file.
@interface SheerTrack : NSObject
@property (nonatomic, readonly) NSInteger trackID;
@property (nonatomic, readonly) SheerTrackKind kind;
@property (nonatomic, readonly, copy) NSString *codec;
@property (nonatomic, readonly, copy, nullable) NSString *language;
@property (nonatomic, readonly, copy, nullable) NSString *title;
@property (nonatomic, readonly) BOOL isDefault;
@property (nonatomic, readonly) BOOL isForced;
/// Loaded from a file next to the video, not from the container.
@property (nonatomic, readonly) BOOL isExternal;
@property (nonatomic, readonly) NSInteger channels;
@property (nonatomic, readonly) NSInteger sampleRate;
/// Dolby Atmos (in Dolby Digital Plus or TrueHD).
@property (nonatomic, readonly) BOOL isAtmos;
@property (nonatomic, readonly) NSInteger width;
@property (nonatomic, readonly) NSInteger height;
@end

/// Facts about the opened file, for the info panel.
@interface SheerMediaInfo : NSObject
@property (nonatomic, readonly, copy) NSString *container;
@property (nonatomic, readonly) double duration;
@property (nonatomic, readonly) int64_t bitRate;
@property (nonatomic, readonly, copy) NSString *videoCodec;
@property (nonatomic, readonly) NSInteger width;
@property (nonatomic, readonly) NSInteger height;
/// Size after pixel aspect ratio and rotation, the shape the picture is shown in.
@property (nonatomic, readonly) CGSize displaySize;
@property (nonatomic, readonly) double frameRate;
@property (nonatomic, readonly) NSInteger bitDepth;
@property (nonatomic, readonly, copy) NSString *pixelFormat;
@property (nonatomic, readonly, copy) NSString *colorDescription;
@property (nonatomic, readonly) SheerHDRKind hdr;
@property (nonatomic, readonly) NSInteger dolbyVisionProfile;
/// YES when the picture is being shown with Dolby Vision processing, not just its HDR10 or HLG base layer.
@property (nonatomic, readonly) BOOL dolbyVisionRendered;
@property (nonatomic, readonly) BOOL hardwareDecoding;
@property (nonatomic, readonly) BOOL interlaced;
/// Degrees clockwise the picture must be turned for display: 0, 90, 180 or 270.
@property (nonatomic, readonly) NSInteger rotation;
@end

/// A run of subtitle text with one style.
@interface SheerSubtitleRun : NSObject
@property (nonatomic, readonly, copy) NSString *text;
@property (nonatomic, readonly, copy, nullable) NSString *fontName;
/// In script pixels (see `SheerSubtitleCue.scriptSize`); 0 means the player default.
@property (nonatomic, readonly) double fontSize;
@property (nonatomic, readonly) BOOL bold, italic, underline, strikeout;
/// 0xAARRGGBB with AA = opacity (255 opaque). `hasColor` is NO when the player default applies.
@property (nonatomic, readonly) uint32_t primaryColor, outlineColor, shadowColor;
@property (nonatomic, readonly) BOOL hasColor;
/// In script pixels; negative means the player default.
@property (nonatomic, readonly) double outline, shadow;
@end

/// One subtitle on screen: styled text, or a bitmap (PGS, DVD, DVB).
@interface SheerSubtitleCue : NSObject
@property (nonatomic, readonly) double start, end;
@property (nonatomic, readonly) NSInteger layer;
/// Numpad alignment 1–9 (2 = bottom centre).
@property (nonatomic, readonly) NSInteger alignment;
@property (nonatomic, readonly) BOOL hasPosition;
@property (nonatomic, readonly) CGPoint position;
@property (nonatomic, readonly) double marginL, marginR, marginV;
@property (nonatomic, readonly) double fadeIn, fadeOut;
@property (nonatomic, readonly) CGSize scriptSize;
/// YES when the cue comes from a styled ASS script; NO for plain formats (SRT, WebVTT, mov_text).
@property (nonatomic, readonly) BOOL styled;
@property (nonatomic, readonly, copy) NSArray<SheerSubtitleRun *> *runs;
@property (nonatomic, readonly, nullable) CGImageRef image;
/// Where `image` goes, in `scriptSize` coordinates (top-left origin).
@property (nonatomic, readonly) CGRect imageRect;
@property (nonatomic, readonly) uint64_t serial;
@end

@class SheerPlayer;

/// All callbacks arrive on the main queue.
@protocol SheerPlayerDelegate <NSObject>
@optional
- (void)playerDidOpen:(SheerPlayer *)player;
- (void)player:(SheerPlayer *)player didFailWithError:(NSError *)error;
- (void)playerStateDidChange:(SheerPlayer *)player;
- (void)playerDidFinishSeek:(SheerPlayer *)player;
- (void)playerDidReachEnd:(SheerPlayer *)player;
- (void)playerTracksDidChange:(SheerPlayer *)player;
@end

@interface SheerPlaybackStats : NSObject
@property (nonatomic, readonly) NSInteger decodedFrames;
@property (nonatomic, readonly) NSInteger lateFramesSkipped;
@property (nonatomic, readonly) NSInteger rendererTotalFrames;
@property (nonatomic, readonly) NSInteger rendererDroppedFrames;
@property (nonatomic, readonly) NSInteger rendererOptimizedFrames;
@property (nonatomic, readonly) double rendererFrameDelay;
@property (nonatomic, readonly) double openSeconds;
@property (nonatomic, readonly) double firstFrameSeconds;
@property (nonatomic, readonly) double lastSeekSeconds;
@property (nonatomic, readonly) NSInteger videoPacketsQueued, audioPacketsQueued;
@property (nonatomic, readonly) double demuxCacheSeconds;
@end

@interface SheerPlayer : NSObject

@property (nonatomic, weak, nullable) id<SheerPlayerDelegate> delegate;

/// Add this layer to a view. The player enqueues decoded frames into it.
@property (nonatomic, readonly) AVSampleBufferDisplayLayer *videoLayer;

@property (nonatomic, readonly) SheerPlayerState state;
@property (nonatomic, readonly, nullable) NSURL *url;
@property (nonatomic, readonly, nullable) SheerMediaInfo *info;
@property (nonatomic, readonly) double duration;
/// Seconds from the start of the file. While a seek is in flight this is the seek target.
@property (nonatomic, readonly) double currentTime;
@property (nonatomic, readonly) BOOL isPlaying;
@property (nonatomic, readonly) BOOL isSeeking;
@property (nonatomic, readonly) BOOL isSeekable;
@property (nonatomic, readonly) BOOL hasVideo;
@property (nonatomic, readonly) BOOL hasAudio;
/// Seconds between a sample leaving the player and being heard (large on Bluetooth). Video is delayed to match.
@property (nonatomic, readonly) double audioOutputLatency;

@property (nonatomic) float rate;
@property (nonatomic) float volume;
@property (nonatomic) BOOL muted;
@property (nonatomic) BOOL loops;
/// Sends surround and Dolby Atmos tracks to the system's renderer: Dolby Digital (Plus) is decoded by Apple's
/// Dolby decoder, and the channels are placed for the speakers or headphones in use (spatial audio).
/// Sound then starts about half a second after a seek. Off: everything is mixed to stereo on the player's
/// own instant output. Default YES.
@property (atomic) BOOL surroundEnabled;
/// Lets the system decode and process Dolby Vision (profiles 5 and 8). Default YES.
@property (atomic) BOOL dolbyVisionEnabled;
/// YES while the current track plays through the system's renderer.
@property (nonatomic, readonly) BOOL usesSystemAudio;
/// How the current audio track is being played, for an info panel (English, short).
@property (nonatomic, readonly, copy) NSString *audioRoute;
/// Turns interlaced video into full frames at field rate (50 or 60 per second). Default YES.
@property (atomic) BOOL deinterlaces;
/// Seconds added to audio timestamps (positive = audio later).
@property (nonatomic) double audioDelay;
/// Seconds added to subtitle timestamps (positive = subtitles later).
@property (nonatomic) double subtitleDelay;

@property (nonatomic, readonly, copy) NSArray<SheerTrack *> *tracks;
@property (nonatomic, readonly) NSInteger selectedAudioTrackID;
/// -1 when subtitles are off.
@property (nonatomic, readonly) NSInteger selectedSubtitleTrackID;

- (void)openURL:(NSURL *)url;
- (void)openURL:(NSURL *)url startTime:(double)startTime paused:(BOOL)paused;
- (void)close;

- (void)play;
- (void)pause;
- (void)togglePlay;
/// Call when the viewer shows signs of coming back (pointer moved over a paused video): wakes the
/// audio device, which is put to sleep after a minute without playback, so play starts without a wait.
- (void)warmUp;

/// `exact` lands on the frame at `seconds`; otherwise on the keyframe before it, which is faster.
- (void)seekTo:(double)seconds exact:(BOOL)exact;
- (void)seekBy:(double)delta;
/// Pauses and moves one frame forward (+1) or back (-1).
- (void)stepFrame:(NSInteger)direction;

- (void)selectAudioTrack:(NSInteger)trackID;
- (void)selectSubtitleTrack:(NSInteger)trackID;
/// Adds a subtitle file as a track and returns its trackID, or -1.
- (NSInteger)addExternalSubtitle:(NSURL *)url;

/// Cues visible at `time` (subtitle delay already applied).
- (NSArray<SheerSubtitleCue *> *)subtitleCuesAtTime:(double)time;
/// Changes whenever the cue store changes; lets a view skip redundant redraws.
@property (nonatomic, readonly) uint64_t subtitleGeneration;

/// The frame on screen, as an image in its own colour space.
- (nullable CGImageRef)copyCurrentFrameImage CF_RETURNS_RETAINED;

- (void)loadStats:(void (^)(SheerPlaybackStats *stats))completion;

@end

/// Decodes small preview frames for the timeline. Independent of the player's own decoder.
@interface SheerThumbnailer : NSObject
- (instancetype)initWithURL:(NSURL *)url;
/// Latest request wins; `completion` runs on the main queue with the keyframe nearest `seconds`.
- (void)requestImageAtTime:(double)seconds maxWidth:(NSInteger)maxWidth
                completion:(void (^)(CGImageRef _Nullable image, double actualTime))completion;
- (void)invalidate;
@end

NS_ASSUME_NONNULL_END
