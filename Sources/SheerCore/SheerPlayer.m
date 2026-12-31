#import "SheerInternal.h"
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#import <mach/mach_time.h>
#import <AudioToolbox/AudioToolbox.h>
#import <pthread/qos.h>

#define SHEER_RING 256
static const int64_t kMaxQueueBytes = 64 * 1024 * 1024;
static const int kMinVideoPackets = 40;
static const int kMinAudioPackets = 80;
static const NSInteger kExternalTrackBase = 1000;

typedef struct {
    double t;            // where playback should land
    BOOL exact;
    BOOL valid;
    double requestedAt;
    BOOL snap;
    double back;         // how far before `t` to aim the demuxer (containers without an index overshoot)
    int attempt;
} SheerSeekReq;

static double gT0;
static BOOL SheerDebug(void) {
    static int on = -1;
    if (on < 0) on = getenv("SHEER_DEBUG") != NULL;
    return on;
}
#define SheerLOG(fmt, ...) do { if (SheerDebug()) fprintf(stderr, "[sheer %.3f] " fmt "\n", CACurrentMediaTime() - gT0, ##__VA_ARGS__); } while (0)

static void SheerWaitMs(pthread_cond_t *cv, pthread_mutex_t *mu, long ms) {
    struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
    pthread_cond_timedwait_relative_np(cv, mu, &ts);
}

static CMTime SheerTime(double seconds) { return CMTimeMakeWithSeconds(seconds, 1000000); }

static enum AVPixelFormat SheerGetFormat(AVCodecContext *ctx, const enum AVPixelFormat *fmts) {
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++)
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) return *p;
    return avcodec_default_get_format(ctx, fmts);
}

@interface SheerPlayer ()
@property (atomic, strong, nullable) SheerSubtitleStore *activeStore;
- (void)demuxThread;
- (void)videoThread;
- (void)audioThread;
- (void)clockThread;
- (BOOL)shouldInterrupt;
@end

static int SheerInterrupt(void *opaque) {
    return [(__bridge SheerPlayer *)opaque shouldInterrupt] ? 1 : 0;
}
static void *SheerDemuxMain(void *arg) {
    @autoreleasepool { SheerPlayer *p = (__bridge_transfer SheerPlayer *)arg; pthread_setname_np("sheer.demux"); pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0); [p demuxThread]; }
    return NULL;
}
static void *SheerVideoMain(void *arg) {
    @autoreleasepool { SheerPlayer *p = (__bridge_transfer SheerPlayer *)arg; pthread_setname_np("sheer.video"); pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); [p videoThread]; }
    return NULL;
}
static void *SheerAudioMain(void *arg) {
    @autoreleasepool { SheerPlayer *p = (__bridge_transfer SheerPlayer *)arg; pthread_setname_np("sheer.audio"); pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); [p audioThread]; }
    return NULL;
}
static void *SheerClockMain(void *arg) {
    @autoreleasepool { SheerPlayer *p = (__bridge_transfer SheerPlayer *)arg; pthread_setname_np("sheer.clock"); pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); [p clockThread]; }
    return NULL;
}

@implementation SheerPlayer {
    pthread_mutex_t _mu;        // demux control
    pthread_cond_t _cv;
    pthread_mutex_t _outMu;     // renderer, clock, audio output, serial-dependent state
    pthread_cond_t _outCv;
    pthread_cond_t _clockCv;

    // ---- session, owned by the demux thread once it runs
    AVFormatContext *_ic;
    AVCodecContext *_vctx, *_actx, *_sctx;
    AVBufferRef *_hwDevice;
    int _vIdx, _aIdx, _sIdx;
    double _startTime;
    double _frameDur;
    SheerPacketQueue _vq, _aq;
    pthread_t _demuxT, _videoT, _audioT, _clockT;
    BOOL _demuxRunning, _videoRunning, _audioRunning, _clockThreadRunning;
    atomic_bool _abort, _audioStop;
    atomic_int _serial;
    uint64_t _session;
    double _openStart;
    double _openT0;
    BOOL _softwareOnly;
    BOOL _surroundEnabled;
    BOOL _sysAudioFailed, _dvFailed;            // the system refused this file's sound / Dolby Vision: use our own paths
    atomic_bool _dvDecodeFailed;
    NSString *_audioRouteText;

    // ---- demux control, under _mu
    SheerSeekReq _seekReq, _pendingSeek;
    BOOL _seekInFlight;
    double _seekShownTarget;
    double _seekStartedAt;
    NSInteger _reqAudioTrack, _reqSubTrack;
    BOOL _hasReqAudio, _hasReqSub, _reqAudioRestart;
    BOOL _demuxEOF;

    // ---- output, under _outMu
    AVSampleBufferVideoRenderer *_videoR;
    CMTimebaseRef _tb;              // the clock video frames are shown against
    SheerAudioOutput *_audio;
    AVSampleBufferRenderSynchronizer *_sync;    // keeps time when the system's renderer plays the sound
    AVSampleBufferAudioRenderer *_sysAudio;
    BOOL _systemAudio;                          // the synchronizer is the clock master
    BOOL _videoCoded;                           // video goes to the layer still coded (Dolby Vision)
    double _parkTime;                           // where the clock stands while it is stopped
    BOOL _wantPlay, _gateOpen;
    BOOL _clockRunning, _needAnchor, _audioWaking;
    double _needAnchorSince;
    uint64_t _anchorGenAtStart;
    BOOL _clockMovedWhilePaused;
    BOOL _vStarted, _aStarted, _vFinished, _aFinished;
    double _vStartedAt;
    double _seekTarget;
    BOOL _seekExact, _seekSnap;
    double _seekBack;
    int _seekAttempt;
    double _lastVEnd, _lastAEnd;
    double _ringPts[SHEER_RING];
    int _ringHead, _ringCount;
    BOOL _stepPending;
    double _stepFrom;

    // ---- audio conversion, audio thread only
    SwrContext *_swr;
    int _aInRate, _aInFmt, _aOutRate, _aOutCh;
    AVChannelLayout _aInLayout, _aOutLayout;
    AVFilterGraph *_tempoGraph;
    AVFilterContext *_tempoSrc, *_tempoSink;
    double _tempoRate, _tempoM0;
    int64_t _tempoOut;

    // ---- subtitles
    SheerSubtitleStore *_liveStore;
    NSMutableDictionary<NSNumber *, SheerSubtitleStore *> *_extStores;
    NSInteger _nextExternalID;

    // ---- main thread
    dispatch_source_t _tick;
    double _idleSince;
    double _stallClock, _stallSince;
    SheerPlayerState _state;
    NSArray<SheerTrack *> *_tracks;
    SheerMediaInfo *_info;
    double _duration;
    BOOL _seekable;
    NSInteger _selAudio, _selSub;

    // ---- stats
    atomic_long _decodedFrames, _lateFrames;
    double _openSeconds, _firstFrameSeconds, _lastSeekSeconds;
}

@synthesize rate = _rate, volume = _volume, muted = _muted, loops = _loops;
@synthesize audioDelay = _audioDelay, subtitleDelay = _subtitleDelay, deinterlaces = _deinterlaces;
@synthesize dolbyVisionEnabled = _dolbyVisionEnabled;

- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&_mu, NULL);
        pthread_cond_init(&_cv, NULL);
        pthread_mutex_init(&_outMu, NULL);
        pthread_cond_init(&_outCv, NULL);
        pthread_cond_init(&_clockCv, NULL);
        SheerQueueInit(&_vq);
        SheerQueueInit(&_aq);
        _vIdx = _aIdx = _sIdx = -1;
        _selAudio = _selSub = -1;
        _rate = 1; _volume = 1;
        _deinterlaces = YES;
        _surroundEnabled = YES;
        _dolbyVisionEnabled = YES;
        _audioRouteText = @"";
        _tracks = @[];
        _extStores = [NSMutableDictionary dictionary];
        _nextExternalID = kExternalTrackBase;

        CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &_tb);
        CMTimebaseSetRate(_tb, 0);
        CMTimebaseSetTime(_tb, kCMTimeZero);
        _videoLayer = [AVSampleBufferDisplayLayer new];
        _videoLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _videoLayer.preventsDisplaySleepDuringVideoPlayback = YES;
        _videoLayer.controlTimebase = _tb;
        _videoR = _videoLayer.sampleBufferRenderer;
        _sysAudio = [AVSampleBufferAudioRenderer new];
        _sysAudio.allowedAudioSpatializationFormats = AVAudioSpatializationFormatMonoStereoAndMultichannel;
        _sync = [AVSampleBufferRenderSynchronizer new];
        [_sync addRenderer:_sysAudio];
        __weak typeof(self) weakSelf = self;
        [NSNotificationCenter.defaultCenter addObserverForName:AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification
                                                        object:_sysAudio queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            // The output route changed (headphones, AirPlay) and the renderer dropped what it held: feed it again.
            typeof(self) me = weakSelf;
            if (me && me->_systemAudio) [me refreshAtCurrentTime];
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:AVSampleBufferVideoRendererDidFailToDecodeNotification
                                                        object:_videoR queue:nil usingBlock:^(NSNotification *n) {
            typeof(self) me = weakSelf;
            if (me) atomic_store(&me->_dvDecodeFailed, true);
        }];
        _audio = [SheerAudioOutput new];
        // Waking the audio device takes a few hundred ms; do it now, not when the first file opens.
        SheerAudioOutput *audio = _audio;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [audio start]; });
        av_log_set_level(getenv("SHEER_DEBUG") ? AV_LOG_ERROR : AV_LOG_FATAL);
    }
    return self;
}

- (void)dealloc {
    [_audio shutdown];
    if (_tb) CFRelease(_tb);
    SheerQueueDestroy(&_vq);
    SheerQueueDestroy(&_aq);
    pthread_mutex_destroy(&_mu);
    pthread_cond_destroy(&_cv);
    pthread_mutex_destroy(&_outMu);
    pthread_cond_destroy(&_outCv);
    pthread_cond_destroy(&_clockCv);
}

- (BOOL)shouldInterrupt { return atomic_load(&_abort); }

// ================================================================ public state

- (SheerPlayerState)state { return _state; }
- (SheerMediaInfo *)info { return _info; }
- (double)duration { return _duration; }
- (NSArray<SheerTrack *> *)tracks { return _tracks; }
- (NSInteger)selectedAudioTrackID { return _selAudio; }
- (NSInteger)selectedSubtitleTrackID { return _selSub; }
- (BOOL)isSeekable { return _seekable; }
- (BOOL)hasVideo { return _vIdx >= 0; }
- (BOOL)hasAudio { return _aIdx >= 0; }
- (BOOL)isPlaying { return _state == SheerPlayerStatePlaying; }
- (double)audioOutputLatency { return _audio.outputLatency; }
- (BOOL)usesSystemAudio { return _systemAudio; }
- (NSString *)audioRoute { @synchronized (self) { return _audioRouteText; } }
- (void)setAudioRouteText:(NSString *)text { @synchronized (self) { _audioRouteText = [text copy]; } }

- (BOOL)surroundEnabled { return _surroundEnabled; }
- (void)setSurroundEnabled:(BOOL)on {
    if (on == _surroundEnabled) return;
    _surroundEnabled = on;
    if (_state != SheerPlayerStatePlaying && _state != SheerPlayerStatePaused) return;
    // Rebuild the sound path for the current track, then pick up where we were.
    pthread_mutex_lock(&_mu);
    _reqAudioRestart = YES;
    pthread_cond_signal(&_cv);
    pthread_mutex_unlock(&_mu);
    [self refreshAtCurrentTime];
}

- (BOOL)isSeeking {
    pthread_mutex_lock(&_mu);
    BOOL s = _seekInFlight;
    pthread_mutex_unlock(&_mu);
    return s;
}

/// While stopped the answer is what we parked it at: the synchronizer applies changes a moment later.
- (double)clockNowLocked { return _clockRunning ? CMTimeGetSeconds(CMTimebaseGetTime(_tb)) : _parkTime; }

- (double)currentTime {
    if (_state == SheerPlayerStateIdle || _state == SheerPlayerStateOpening || _state == SheerPlayerStateFailed) return 0;
    pthread_mutex_lock(&_mu);
    BOOL seeking = _seekInFlight;
    double shown = _seekShownTarget;
    pthread_mutex_unlock(&_mu);
    double t = shown;
    if (!seeking) {
        pthread_mutex_lock(&_outMu);
        t = [self clockNowLocked];
        pthread_mutex_unlock(&_outMu);
    }
    if (!isfinite(t) || t < 0) t = 0;
    if (_duration > 0 && t > _duration) t = _duration;
    return t;
}

- (void)setRate:(float)rate {
    rate = MAX(0.25f, MIN(8.0f, rate));
    if (rate == _rate) return;
    BOOL live = _state == SheerPlayerStatePlaying || _state == SheerPlayerStatePaused;
    pthread_mutex_lock(&_outMu);
    _rate = rate;
    // The system renderer changes speed (and keeps pitch) by itself; our own output needs rebuilding.
    BOOL direct = _aIdx < 0 || _systemAudio;
    _sysAudio.audioTimePitchAlgorithm = (rate >= 0.5f && rate <= 2.0f) ? AVAudioTimePitchAlgorithmTimeDomain
                                                                       : AVAudioTimePitchAlgorithmSpectral;
    if (direct && _clockRunning) {
        if (_systemAudio) _sync.rate = rate; else CMTimebaseSetRate(_tb, rate);
    }
    pthread_cond_broadcast(&_outCv);
    pthread_mutex_unlock(&_outMu);
    // With sound, the audio already queued was stretched for the old speed: rebuild from here.
    if (live && !direct) [self refreshAtCurrentTime];
}
- (float)rate { return _rate; }

- (void)setVolume:(float)volume {
    _volume = MAX(0, MIN(2, volume));
    _audio.volume = _volume;
    _sysAudio.volume = MIN(1, _volume);
}
- (float)volume { return _volume; }

- (void)setMuted:(BOOL)muted {
    _muted = muted;
    _audio.muted = muted;
    _sysAudio.muted = muted;
}
- (BOOL)muted { return _muted; }

- (void)setAudioDelay:(double)audioDelay {
    if (audioDelay == _audioDelay) return;
    _audioDelay = audioDelay;
    [self refreshAtCurrentTime];
}
- (double)audioDelay { return _audioDelay; }

- (void)setSubtitleDelay:(double)d { _subtitleDelay = d; }
- (double)subtitleDelay { return _subtitleDelay; }

- (uint64_t)subtitleGeneration {
    SheerSubtitleStore *s = self.activeStore;
    return s.generation ^ ((uint64_t)(uintptr_t)s << 20);
}

- (NSArray<SheerSubtitleCue *> *)subtitleCuesAtTime:(double)time {
    SheerSubtitleStore *s = self.activeStore;
    return s ? [s cuesAtTime:time - _subtitleDelay] : @[];
}

- (void)notifyState {
    id<SheerPlayerDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(playerStateDidChange:)]) [d playerStateDidChange:self];
}

/// Runs `block` on the main queue unless the file was closed or replaced in the meantime.
- (void)postMain:(dispatch_block_t)block {
    uint64_t session = _session;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session == self->_session) block();
    });
}

// ================================================================ clock (all under _outMu)

/// Stops the clock at `time`. Nothing plays until the gate opens again.
- (void)clockParkLocked:(double)time {
    [_audio setPlaying:NO];
    if (_systemAudio) {
        [_sync setRate:0 time:SheerTime(time)];
    } else {
        CMTimebaseSetRate(_tb, 0);
        CMTimebaseSetTime(_tb, SheerTime(time));
    }
    _parkTime = time;
    _clockRunning = NO;
    _needAnchor = NO;
}

/// Moves the stopped clock (frame stepping).
- (void)clockSetTimeLocked:(double)time {
    if (_systemAudio) [_sync setRate:0 time:SheerTime(time)];
    else CMTimebaseSetTime(_tb, SheerTime(time));
    _parkTime = time;
}

- (void)clockStopLocked {
    if (_clockRunning) _parkTime = CMTimeGetSeconds(CMTimebaseGetTime(_tb));
    [_audio setPlaying:NO];
    if (_systemAudio) _sync.rate = 0; else CMTimebaseSetRate(_tb, 0);
    _clockRunning = NO;
    _needAnchor = NO;
}

/// Starts playback. With sound, the audio output starts first and the clock thread locks the video clock to it.
- (void)clockStartLocked {
    if (_clockRunning || _needAnchor) return;
    if (_systemAudio) {
        // The synchronizer starts clock and sound together once the renderer holds enough to play.
        // With nothing to play at this position it must not wait for sound that will not come.
        _sync.delaysRateChangeUntilHasSufficientMediaData = _aStarted && !_aFinished;
        _sync.rate = _rate;
        _clockRunning = YES;
        _stallSince = 0;
        return;
    }
    if (_aIdx >= 0 && _audio.queuedFrames > 0) {
        if (!_audio.isRunning) {
            // The device was put to sleep during a long pause; picture and sound wait for it together.
            _audioWaking = YES;
            SheerAudioOutput *audio = _audio;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [audio start]; });
        }
        _anchorGenAtStart = [_audio anchor].gen;
        [_audio setPlaying:YES];
        _needAnchor = YES;
        _needAnchorSince = SheerNow();
        pthread_cond_broadcast(&_clockCv);
    } else {
        CMTimebaseSetRate(_tb, _rate);
        _clockRunning = YES;
    }
}

/// Under _outMu. Chooses who keeps time: our own output (stereo, instant), or the system's renderer
/// (Dolby decoding, surround and spatial audio; about half a second before sound after a seek).
- (void)useSystemAudioLocked:(BOOL)on {
    if (on == _systemAudio) return;
    [self clockStopLocked];
    double t = _parkTime;
    _systemAudio = on;
    if (on) {
        [_audio flush];
        [_sync setRate:0 time:SheerTime(t)];
        // From here on the video clock simply is the synchronizer's clock.
        CMTimebaseSetSourceTimebase(_tb, _sync.timebase);
        CMTimebaseSetRate(_tb, 1);
        CMTimebaseSetAnchorTime(_tb, SheerTime(t), SheerTime(t));
    } else {
        [_sysAudio flush];
        [_sync setRate:0 time:SheerTime(t)];
        CMTimebaseSetSourceClock(_tb, CMClockGetHostTimeClock());
        CMTimebaseSetRate(_tb, 0);
        CMTimebaseSetTime(_tb, SheerTime(t));
    }
    SheerLOG("audio path: %s", on ? "system renderer (Dolby, surround, spatial)" : "own low-latency output");
}

- (void)anchorClockLocked:(SheerAudioAnchor)a {
    CMTimebaseSetRateAndAnchorTime(_tb, _rate, SheerTime(a.media), CMClockMakeHostTimeFromSystemUnits(a.host));
}

- (void)clockThread {
    double lastCheck = 0;
    pthread_mutex_lock(&_outMu);
    while (!atomic_load(&_abort)) {
        if (_systemAudio) {
            // The synchronizer keeps the clock; nothing to lock here.
            SheerWaitMs(&_clockCv, &_outMu, 40);
            continue;
        }
        if (_needAnchor) {
            SheerAudioAnchor a = [_audio anchor];
            if (a.valid && a.gen > _anchorGenAtStart) {
                [self anchorClockLocked:a];
                _needAnchor = NO;
                _audioWaking = NO;
                _clockRunning = YES;
                lastCheck = SheerNow();
                SheerLOG("clock locked to audio: media=%.3f in %.1f ms (latency %.1f ms)", a.media,
                      (SheerHostToSeconds(a.host) - SheerNow()) * 1000, _audio.outputLatency * 1000);
            } else if (SheerNow() - _needAnchorSince > (_audioWaking ? 1.5 : 0.3)) {
                // The audio device is not delivering: run on the host clock rather than hang,
                // and kick the output; the regular check below locks onto it once it answers.
                CMTimebaseSetRate(_tb, _rate);
                _needAnchor = NO;
                _audioWaking = NO;
                _clockRunning = YES;
                SheerAudioOutput *audio = _audio;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [audio restart]; });
                SheerLOG("clock started without audio anchor; restarting the output");
            }
        } else if (_clockRunning && SheerNow() - lastCheck > 0.25) {
            lastCheck = SheerNow();
            if (_audio.isPlaying) {
                SheerAudioAnchor a = [_audio anchor];
                double now = SheerNow(), ah = SheerHostToSeconds(a.host);
                if (a.valid && fabs(ah - now) < 0.5) {
                    double expected = a.media + (now - ah) * _rate;
                    double diff = expected - [self clockNowLocked];
                    if (fabs(diff) > 0.004) {
                        [self anchorClockLocked:a];
                        SheerLOG("clock corrected by %.1f ms", diff * 1000);
                    }
                }
            } else if (_aIdx >= 0 && _wantPlay && _audio.queuedFrames > 0) {
                [_audio setPlaying:YES];   // sound arrived after the clock had to start without it
            }
        }
        SheerWaitMs(&_clockCv, &_outMu, _needAnchor ? 1 : 40);
    }
    pthread_mutex_unlock(&_outMu);
}

/// Opens the gate once both outputs hold data for the current position.
- (void)tryOpenGateLocked {
    if (_gateOpen) return;
    BOOL vReady = _vIdx < 0 || _vStarted || _vFinished;
    // Sound normally arrives within milliseconds of the picture; a device that is still waking gets longer.
    double patience = _systemAudio ? 0.6 : (_audio.isRunning ? 0.25 : 0.9);
    BOOL aReady = _aIdx < 0 || _aStarted || _aFinished || (_vStarted && SheerNow() - _vStartedAt > patience);
    if (!(vReady && aReady)) return;
    _gateOpen = YES;
    SheerLOG("gate open v=%d a=%d play=%d clock=%.3f", _vStarted, _aStarted, _wantPlay, [self clockNowLocked]);
    if (_wantPlay) [self clockStartLocked];
}

/// Empties both outputs and parks the clock at `time`.
- (void)resetOutputLockedAtTime:(double)time {
    [_videoR flush];
    [_audio flush];
    if (_systemAudio) [_sysAudio flush];
    [self clockParkLocked:time];
    _gateOpen = NO;
    _vStarted = _aStarted = _vFinished = _aFinished = NO;
    _lastVEnd = _lastAEnd = 0;
    _ringCount = _ringHead = 0;
    _stepPending = NO;
    _clockMovedWhilePaused = NO;
}

// ================================================================ open / close

- (void)openURL:(NSURL *)url { [self openURL:url startTime:0 paused:NO]; }

- (void)openURL:(NSURL *)url startTime:(double)startTime paused:(BOOL)paused {
    [self close];
    _url = url;
    _state = SheerPlayerStateOpening;
    _session++;
    _openStart = MAX(0, startTime);
    _openT0 = SheerNow();
    gT0 = _openT0;
    SheerLOG("open %s", url.lastPathComponent.UTF8String);
    _wantPlay = !paused;
    _softwareOnly = NO;
    _sysAudioFailed = _dvFailed = NO;
    atomic_store(&_dvDecodeFailed, false);
    atomic_store(&_abort, false);
    atomic_store(&_audioStop, false);
    atomic_store(&_serial, 1);
    atomic_store(&_decodedFrames, 0);
    atomic_store(&_lateFrames, 0);
    _openSeconds = _firstFrameSeconds = _lastSeekSeconds = 0;
    SheerQueueRestart(&_vq);
    SheerQueueRestart(&_aq);
    _demuxRunning = YES;
    pthread_create(&_demuxT, NULL, SheerDemuxMain, (__bridge_retained void *)self);
    _clockThreadRunning = YES;
    pthread_create(&_clockT, NULL, SheerClockMain, (__bridge_retained void *)self);

    if (!_tick) {
        _tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(_tick, DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
        __weak typeof(self) weak = self;
        dispatch_source_set_event_handler(_tick, ^{ [weak tick]; });
        dispatch_resume(_tick);
    }
    [self notifyState];
}

- (void)close {
    if (_demuxRunning || _clockThreadRunning) {
        atomic_store(&_abort, true);
        SheerQueueAbort(&_vq);
        SheerQueueAbort(&_aq);
        pthread_mutex_lock(&_mu); pthread_cond_broadcast(&_cv); pthread_mutex_unlock(&_mu);
        pthread_mutex_lock(&_outMu);
        pthread_cond_broadcast(&_outCv);
        pthread_cond_broadcast(&_clockCv);
        pthread_mutex_unlock(&_outMu);
        if (_demuxRunning) { pthread_join(_demuxT, NULL); _demuxRunning = NO; }
        if (_clockThreadRunning) { pthread_join(_clockT, NULL); _clockThreadRunning = NO; }
    }
    _session++;
    pthread_mutex_lock(&_outMu);
    [_videoR flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
    [_audio flush];
    [_sysAudio flush];
    [self useSystemAudioLocked:NO];
    [self clockParkLocked:0];
    _videoCoded = NO;
    _wantPlay = _gateOpen = NO;
    _vStarted = _aStarted = _vFinished = _aFinished = NO;
    _lastVEnd = _lastAEnd = 0;
    _ringCount = _ringHead = 0;
    _stepPending = NO;
    pthread_mutex_unlock(&_outMu);
    pthread_mutex_lock(&_mu);
    _seekReq.valid = _pendingSeek.valid = NO;
    _seekInFlight = NO;
    _hasReqAudio = _hasReqSub = _reqAudioRestart = NO;
    _demuxEOF = NO;
    pthread_mutex_unlock(&_mu);
    [self setAudioRouteText:@""];
    SheerQueueFlush(&_vq);
    SheerQueueFlush(&_aq);
    self.activeStore = nil;
    _liveStore = nil;
    @synchronized (_extStores) { [_extStores removeAllObjects]; }
    _nextExternalID = kExternalTrackBase;
    _tracks = @[];
    _info = nil;
    _duration = 0;
    _seekable = NO;
    _selAudio = _selSub = -1;
    _url = nil;
    if (_state != SheerPlayerStateIdle) {
        _state = SheerPlayerStateIdle;
        [self notifyState];
    }
}

- (void)failWithError:(NSError *)error {
    [self postMain:^{
        self->_state = SheerPlayerStateFailed;
        id<SheerPlayerDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(player:didFailWithError:)]) [d player:self didFailWithError:error];
        [self notifyState];
    }];
}

// ================================================================ decoders

- (AVCodecContext *)openDecoderForStream:(AVStream *)st hardware:(BOOL)hw {
    const AVCodec *codec = NULL;
    if (st->codecpar->codec_id == AV_CODEC_ID_AV1) {
        // The native AV1 decoder only works through VideoToolbox; dav1d is the software one.
        if (hw && VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) codec = avcodec_find_decoder_by_name("av1");
        if (!codec) codec = avcodec_find_decoder_by_name("libdav1d");
    }
    if (!codec) codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) return NULL;
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) return NULL;
    if (avcodec_parameters_to_context(ctx, st->codecpar) < 0) { avcodec_free_context(&ctx); return NULL; }
    ctx->pkt_timebase = st->time_base;
    if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
        ctx->thread_count = 0;
        ctx->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
        if (hw) {
            if (!_hwDevice) av_hwdevice_ctx_create(&_hwDevice, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0);
            if (_hwDevice) {
                ctx->hw_device_ctx = av_buffer_ref(_hwDevice);
                ctx->get_format = SheerGetFormat;
            }
        }
    }
    if (avcodec_open2(ctx, codec, NULL) < 0) { avcodec_free_context(&ctx); return NULL; }
    return ctx;
}

static NSString *SheerMeta(AVDictionary *d, const char *key) {
    AVDictionaryEntry *e = av_dict_get(d, key, NULL, 0);
    if (!e || !e->value || !e->value[0]) return nil;
    return [NSString stringWithUTF8String:e->value];
}

- (void)buildTracksAndInfo {
    AVFormatContext *ic = _ic;
    NSMutableArray<SheerTrack *> *tracks = [NSMutableArray array];
    for (unsigned i = 0; i < ic->nb_streams; i++) {
        AVStream *st = ic->streams[i];
        AVCodecParameters *par = st->codecpar;
        SheerTrackKind kind;
        if (par->codec_type == AVMEDIA_TYPE_AUDIO) kind = SheerTrackKindAudio;
        else if (par->codec_type == AVMEDIA_TYPE_SUBTITLE) kind = SheerTrackKindSubtitle;
        else if (par->codec_type == AVMEDIA_TYPE_VIDEO && !(st->disposition & AV_DISPOSITION_ATTACHED_PIC)) kind = SheerTrackKindVideo;
        else continue;
        if (kind != SheerTrackKindVideo && !avcodec_find_decoder(par->codec_id)) continue;
        SheerTrack *t = [SheerTrack new];
        t.trackID = i;
        t.kind = kind;
        t.codec = @(avcodec_get_name(par->codec_id));
        t.language = SheerMeta(st->metadata, "language");
        t.title = SheerMeta(st->metadata, "title");
        t.isDefault = (st->disposition & AV_DISPOSITION_DEFAULT) != 0;
        t.isForced = (st->disposition & AV_DISPOSITION_FORCED) != 0;
        t.channels = par->ch_layout.nb_channels;
        t.sampleRate = par->sample_rate;
        t.isAtmos = (par->codec_id == AV_CODEC_ID_EAC3 && par->profile == AV_PROFILE_EAC3_DDP_ATMOS) ||
                    (par->codec_id == AV_CODEC_ID_TRUEHD && par->profile == AV_PROFILE_TRUEHD_ATMOS);
        t.width = par->width;
        t.height = par->height;
        [tracks addObject:t];
    }

    SheerMediaInfo *info = [SheerMediaInfo new];
    info.container = @(ic->iformat->name ?: "");
    info.duration = ic->duration > 0 ? (double)ic->duration / AV_TIME_BASE : 0;
    info.bitRate = ic->bit_rate;
    info.videoCodec = @"";
    info.pixelFormat = @"";
    info.colorDescription = @"";
    if (_vIdx >= 0) {
        AVStream *st = ic->streams[_vIdx];
        AVCodecParameters *par = st->codecpar;
        info.videoCodec = @(avcodec_get_name(par->codec_id));
        info.width = par->width;
        info.height = par->height;
        AVRational fr = av_guess_frame_rate(ic, st, NULL);
        info.frameRate = (fr.num > 0 && fr.den > 0) ? av_q2d(fr) : 0;
        const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get((enum AVPixelFormat)par->format);
        info.bitDepth = desc ? desc->comp[0].depth : 8;
        info.pixelFormat = desc ? @(desc->name) : @"";
        info.interlaced = par->field_order != AV_FIELD_PROGRESSIVE && par->field_order != AV_FIELD_UNKNOWN;

        const char *pri = av_color_primaries_name(par->color_primaries);
        const char *trc = av_color_transfer_name(par->color_trc);
        NSMutableArray *parts = [NSMutableArray array];
        if (par->color_primaries != AVCOL_PRI_UNSPECIFIED && pri) [parts addObject:@(pri)];
        if (par->color_trc != AVCOL_TRC_UNSPECIFIED && trc) [parts addObject:@(trc)];
        info.colorDescription = [parts componentsJoinedByString:@" / "];
        if (par->color_trc == AVCOL_TRC_SMPTE2084) info.hdr = SheerHDRKindHDR10;
        else if (par->color_trc == AVCOL_TRC_ARIB_STD_B67) info.hdr = SheerHDRKindHLG;
        const AVPacketSideData *dv = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
        if (dv && dv->size >= sizeof(AVDOVIDecoderConfigurationRecord)) {
            const AVDOVIDecoderConfigurationRecord *rec = (const AVDOVIDecoderConfigurationRecord *)dv->data;
            info.hdr = SheerHDRKindDolbyVision;
            info.dolbyVisionProfile = rec->dv_profile;
        }

        double rot = 0;
        const AVPacketSideData *dm = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
        if (dm && dm->size >= 9 * sizeof(int32_t)) rot = -round(av_display_rotation_get((const int32_t *)dm->data));
        NSInteger r = ((NSInteger)llround(rot / 90.0) * 90) % 360;
        if (r < 0) r += 360;
        info.rotation = r;

        AVRational sar = av_guess_sample_aspect_ratio(ic, st, NULL);
        double w = par->width, h = par->height;
        if (sar.num > 0 && sar.den > 0) w = w * av_q2d(sar);
        info.displaySize = (r == 90 || r == 270) ? CGSizeMake(h, w) : CGSizeMake(w, h);
        _frameDur = info.frameRate > 0 ? 1.0 / info.frameRate : 1.0 / 30.0;
    }
    double duration = info.duration;
    BOOL seekable = duration > 0 && !(ic->ctx_flags & AVFMTCTX_UNSEEKABLE);
    NSInteger selA = _aIdx, selS = _sIdx;
    double openSeconds = SheerNow() - _openT0;
    [self postMain:^{
        self->_tracks = tracks;
        self->_info = info;
        self->_duration = duration;
        self->_seekable = seekable;
        self->_selAudio = selA;
        self->_selSub = selS;
        self->_openSeconds = openSeconds;
        self->_state = self->_wantPlay ? SheerPlayerStatePlaying : SheerPlayerStatePaused;
        id<SheerPlayerDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(playerDidOpen:)]) [d playerDidOpen:self];
        [self notifyState];
    }];
}

// ================================================================ demux thread

- (BOOL)queuesFull {
    BOOL vFull = _vIdx < 0 || _vq.count >= kMinVideoPackets;
    BOOL aFull = _aIdx < 0 || _aq.count >= kMinAudioPackets;
    return (vFull && aFull) || (_vq.bytes + _aq.bytes) > kMaxQueueBytes;
}

- (void)startVideoThread {
    if (_vIdx < 0 || !_vctx || _videoRunning) return;
    _videoRunning = YES;
    pthread_create(&_videoT, NULL, SheerVideoMain, (__bridge_retained void *)self);
}

- (void)startAudioThread {
    if (_aIdx < 0 || !_actx || _audioRunning) return;
    atomic_store(&_audioStop, false);
    SheerQueueRestart(&_aq);
    _audioRunning = YES;
    pthread_create(&_audioT, NULL, SheerAudioMain, (__bridge_retained void *)self);
}

- (void)stopAudioThread {
    if (!_audioRunning) return;
    atomic_store(&_audioStop, true);
    SheerQueueAbort(&_aq);
    pthread_mutex_lock(&_outMu); pthread_cond_broadcast(&_outCv); pthread_mutex_unlock(&_outMu);
    pthread_join(_audioT, NULL);
    _audioRunning = NO;
    SheerQueueFlush(&_aq);
}

- (void)demuxThread {
    AVFormatContext *ic = avformat_alloc_context();
    ic->interrupt_callback.callback = SheerInterrupt;
    ic->interrupt_callback.opaque = (__bridge void *)self;
    NSURL *url = _url;
    const char *path = url.isFileURL ? url.path.fileSystemRepresentation : url.absoluteString.UTF8String;
    AVDictionary *opts = NULL;
    if (!url.isFileURL) {
        av_dict_set(&opts, "reconnect", "1", 0);
        av_dict_set(&opts, "reconnect_streamed", "1", 0);
        av_dict_set(&opts, "reconnect_delay_max", "5", 0);
    }
    int ret = avformat_open_input(&ic, path, NULL, &opts);
    av_dict_free(&opts);
    if (ret < 0) {
        if (!atomic_load(&_abort)) [self failWithError:SheerError(ret, @"Cannot open file")];
        return;
    }
    _ic = ic;
    ret = avformat_find_stream_info(ic, NULL);
    if (ret < 0 || atomic_load(&_abort)) {
        if (!atomic_load(&_abort)) [self failWithError:SheerError(ret, @"Cannot read streams")];
        avformat_close_input(&_ic);
        return;
    }
    _startTime = ic->start_time != AV_NOPTS_VALUE ? (double)ic->start_time / AV_TIME_BASE : 0;
    SheerLOG("stream info read, start=%.3f", _startTime);

    for (unsigned i = 0; i < ic->nb_streams; i++) ic->streams[i]->discard = AVDISCARD_ALL;
    _vIdx = _aIdx = _sIdx = -1;
    int v = av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    // Cover art is a "video" stream too; it is not something to play.
    if (v >= 0 && !(ic->streams[v]->disposition & AV_DISPOSITION_ATTACHED_PIC)) _vIdx = v;
    _aIdx = av_find_best_stream(ic, AVMEDIA_TYPE_AUDIO, -1, _vIdx, NULL, 0);
    if (_aIdx < 0) _aIdx = -1;

    if (_vIdx >= 0) {
        _vctx = [self openDecoderForStream:ic->streams[_vIdx] hardware:YES];
        if (!_vctx) _vctx = [self openDecoderForStream:ic->streams[_vIdx] hardware:NO];
        if (_vctx) ic->streams[_vIdx]->discard = AVDISCARD_DEFAULT; else _vIdx = -1;
    }
    if (_aIdx >= 0) {
        _actx = [self openDecoderForStream:ic->streams[_aIdx] hardware:NO];
        if (_actx) ic->streams[_aIdx]->discard = AVDISCARD_DEFAULT; else _aIdx = -1;
    }
    if (_vIdx < 0 && _aIdx < 0) {
        [self failWithError:SheerError(AVERROR_DECODER_NOT_FOUND, @"No playable video or audio")];
        if (_vctx) avcodec_free_context(&_vctx);
        if (_actx) avcodec_free_context(&_actx);
        avformat_close_input(&_ic);
        return;
    }

    pthread_mutex_lock(&_outMu);
    _seekTarget = 0; _seekExact = NO;
    [self clockParkLocked:0];
    pthread_mutex_unlock(&_outMu);
    SheerLOG("decoders open");

    [self buildTracksAndInfo];
    if (_openStart > 0.5 && ic->duration > 0) {
        pthread_mutex_lock(&_mu);
        _seekReq = (SheerSeekReq){MIN(_openStart, MAX(0, (double)ic->duration / AV_TIME_BASE - 1.0)), YES, YES, SheerNow(), NO, 0, 0};
        _seekInFlight = YES;
        _seekShownTarget = _seekReq.t;
        pthread_mutex_unlock(&_mu);
    }
    [self startVideoThread];
    [self startAudioThread];

    AVPacket *pkt = av_packet_alloc();
    while (!atomic_load(&_abort)) {
        pthread_mutex_lock(&_mu);
        BOOL ha = _hasReqAudio, hs = _hasReqSub;
        NSInteger ra = _reqAudioTrack, rs = _reqSubTrack;
        _hasReqAudio = _hasReqSub = NO;
        BOOL restartAudio = _reqAudioRestart;
        _reqAudioRestart = NO;
        SheerSeekReq req = _seekReq;
        _seekReq.valid = NO;
        pthread_mutex_unlock(&_mu);
        if (restartAudio && _aIdx >= 0) {
            [self stopAudioThread];
            [self startAudioThread];
        }
        if (ha) [self switchAudioStream:(int)ra];
        if (hs) [self switchSubtitleTrack:rs];
        if (req.valid) [self performSeek:req];

        if (_demuxEOF || [self queuesFull]) {
            pthread_mutex_lock(&_mu);
            if (!_seekReq.valid && !_hasReqAudio && !_hasReqSub && !_reqAudioRestart && !atomic_load(&_abort)) SheerWaitMs(&_cv, &_mu, 10);
            pthread_mutex_unlock(&_mu);
            continue;
        }

        ret = av_read_frame(ic, pkt);
        if (ret < 0) {
            if (ret == AVERROR(EAGAIN)) { usleep(5000); continue; }
            if (atomic_load(&_abort)) break;
            int serial = atomic_load(&_serial);
            if (_vIdx >= 0) SheerQueuePut(&_vq, NULL, serial);
            if (_aIdx >= 0) SheerQueuePut(&_aq, NULL, serial);
            _demuxEOF = YES;
            continue;
        }
        int serial = atomic_load(&_serial);
        if (pkt->stream_index == _vIdx) {
            AVPacket *p = av_packet_alloc();
            av_packet_move_ref(p, pkt);
            SheerQueuePut(&_vq, p, serial);
        } else if (pkt->stream_index == _aIdx) {
            AVPacket *p = av_packet_alloc();
            av_packet_move_ref(p, pkt);
            SheerQueuePut(&_aq, p, serial);
        } else if (pkt->stream_index == _sIdx && _sctx) {
            AVSubtitle sub;
            int got = 0;
            if (avcodec_decode_subtitle2(_sctx, &sub, &got, pkt) >= 0 && got) {
                double tb = av_q2d(ic->streams[_sIdx]->time_base);
                double pts = (pkt->pts != AV_NOPTS_VALUE ? pkt->pts * tb : 0) - _startTime;
                [_liveStore addSubtitle:&sub pts:pts packetDuration:pkt->duration > 0 ? pkt->duration * tb : 0];
                avsubtitle_free(&sub);
            }
            av_packet_unref(pkt);
        } else {
            av_packet_unref(pkt);
        }
    }
    av_packet_free(&pkt);

    // Teardown: the decoder threads go first, then what they use.
    SheerQueueAbort(&_vq);
    SheerQueueAbort(&_aq);
    atomic_store(&_audioStop, true);
    pthread_mutex_lock(&_outMu); pthread_cond_broadcast(&_outCv); pthread_mutex_unlock(&_outMu);
    if (_videoRunning) { pthread_join(_videoT, NULL); _videoRunning = NO; }
    if (_audioRunning) { pthread_join(_audioT, NULL); _audioRunning = NO; }
    if (_vctx) avcodec_free_context(&_vctx);
    if (_actx) avcodec_free_context(&_actx);
    if (_sctx) avcodec_free_context(&_sctx);
    if (_hwDevice) av_buffer_unref(&_hwDevice);
    if (_swr) swr_free(&_swr);
    [self destroyTempo];
    av_channel_layout_uninit(&_aInLayout);
    av_channel_layout_uninit(&_aOutLayout);
    avformat_close_input(&_ic);
    _vIdx = _aIdx = _sIdx = -1;
}

- (void)performSeek:(SheerSeekReq)req {
    double t = MAX(0, req.t);
    int64_t ts = (int64_t)llround((MAX(0, t - req.back) + _startTime) * AV_TIME_BASE);
    int ret = avformat_seek_file(_ic, -1, INT64_MIN, ts, ts, 0);
    if (ret < 0) ret = av_seek_frame(_ic, -1, ts, AVSEEK_FLAG_BACKWARD);
    SheerLOG("seek to %.3f exact=%d ret=%d", t, req.exact, ret);
    if (ret < 0) {
        [self seekDidCompleteForSerial:atomic_load(&_serial)];
        return;
    }
    SheerQueueFlush(&_vq);
    SheerQueueFlush(&_aq);
    pthread_mutex_lock(&_outMu);
    atomic_fetch_add(&_serial, 1);
    _seekTarget = t;
    _seekExact = req.exact;
    _seekSnap = req.snap;
    _seekBack = req.back;
    _seekAttempt = req.attempt;
    [self resetOutputLockedAtTime:t];
    pthread_cond_broadcast(&_outCv);
    pthread_mutex_unlock(&_outMu);
    _demuxEOF = NO;
    pthread_mutex_lock(&_mu);
    _seekStartedAt = req.requestedAt;
    pthread_mutex_unlock(&_mu);
}

- (void)seekDidCompleteForSerial:(int)serial {
    if (serial != atomic_load(&_serial)) return;
    pthread_mutex_lock(&_mu);
    if (!_seekInFlight) { pthread_mutex_unlock(&_mu); return; }
    double took = SheerNow() - _seekStartedAt;
    if (_pendingSeek.valid) {
        _seekReq = _pendingSeek;
        _pendingSeek.valid = NO;
        _seekShownTarget = _seekReq.t;
        pthread_cond_signal(&_cv);
        pthread_mutex_unlock(&_mu);
        return;
    }
    _seekInFlight = NO;
    pthread_mutex_unlock(&_mu);
    [self postMain:^{
        self->_lastSeekSeconds = took;
        id<SheerPlayerDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(playerDidFinishSeek:)]) [d playerDidFinishSeek:self];
    }];
}

- (void)switchAudioStream:(int)idx {
    if (idx == _aIdx || idx < 0 || idx >= (int)_ic->nb_streams) return;
    AVStream *st = _ic->streams[idx];
    if (st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) return;
    AVCodecContext *ctx = [self openDecoderForStream:st hardware:NO];
    if (!ctx) return;
    [self stopAudioThread];
    if (_actx) avcodec_free_context(&_actx);
    if (_aIdx >= 0) _ic->streams[_aIdx]->discard = AVDISCARD_ALL;
    _actx = ctx;
    _aIdx = idx;
    st->discard = AVDISCARD_DEFAULT;
    [self startAudioThread];
    [self postMain:^{
        self->_selAudio = idx;
        id<SheerPlayerDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(playerTracksDidChange:)]) [d playerTracksDidChange:self];
    }];
}

- (void)switchSubtitleTrack:(NSInteger)trackID {
    if (_sctx) avcodec_free_context(&_sctx);
    if (_sIdx >= 0) _ic->streams[_sIdx]->discard = AVDISCARD_ALL;
    _sIdx = -1;
    _liveStore = nil;
    NSInteger selected = -1;
    if (trackID >= kExternalTrackBase) {
        SheerSubtitleStore *s;
        @synchronized (_extStores) { s = _extStores[@(trackID)]; }
        self.activeStore = s;
        if (s) selected = trackID;
    } else if (trackID >= 0 && trackID < (NSInteger)_ic->nb_streams &&
               _ic->streams[trackID]->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) {
        AVStream *st = _ic->streams[trackID];
        AVCodecContext *ctx = [self openDecoderForStream:st hardware:NO];
        if (ctx) {
            _sctx = ctx;
            _sIdx = (int)trackID;
            st->discard = AVDISCARD_DEFAULT;
            SheerSubtitleStore *s = [SheerSubtitleStore new];
            CGSize vs = _vIdx >= 0 ? CGSizeMake(_ic->streams[_vIdx]->codecpar->width, _ic->streams[_vIdx]->codecpar->height)
                                   : CGSizeMake(1920, 1080);
            [s configureWithCodecContext:ctx videoSize:vs];
            _liveStore = s;
            self.activeStore = s;
            selected = trackID;
        } else {
            self.activeStore = nil;
        }
    } else {
        self.activeStore = nil;
    }
    [self postMain:^{
        self->_selSub = selected;
        id<SheerPlayerDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(playerTracksDidChange:)]) [d playerTracksDidChange:self];
    }];
}

// ================================================================ video thread

- (CMSampleBufferRef)newVideoSampleWithBuffer:(CVPixelBufferRef)pb pts:(double)pts duration:(double)dur
                                       format:(CMVideoFormatDescriptionRef *)fmt CF_RETURNS_RETAINED {
    if (!*fmt || !CMVideoFormatDescriptionMatchesImageBuffer(*fmt, pb)) {
        if (*fmt) { CFRelease(*fmt); *fmt = NULL; }
        if (CMVideoFormatDescriptionCreateForImageBuffer(NULL, pb, fmt) != noErr) return NULL;
    }
    CMSampleTimingInfo timing = {
        .duration = SheerTime(dur),
        .presentationTimeStamp = SheerTime(pts),
        .decodeTimeStamp = kCMTimeInvalid,
    };
    CMSampleBufferRef sb = NULL;
    if (CMSampleBufferCreateReadyWithImageBuffer(NULL, pb, *fmt, &timing, &sb) != noErr) return NULL;
    return sb;
}

/// Returns NO when the frame was not enqueued because the position changed or the player is closing.
- (BOOL)outputVideoFrame:(AVFrame *)frame pts:(double)pts duration:(double)dur serial:(int)serial
                   first:(BOOL *)first converter:(SheerFrameConverter *)conv
                  format:(CMVideoFormatDescriptionRef *)fmt lateRun:(int *)lateRun {
    CVPixelBufferRef pb = [conv copyPixelBufferForFrame:frame];
    if (!pb) return YES;
    CMSampleBufferRef sb = [self newVideoSampleWithBuffer:pb pts:pts duration:dur format:fmt];
    CVPixelBufferRelease(pb);
    if (!sb) return YES;

    BOOL isFirst = *first;
    BOOL enqueued = NO, stale = NO;
    pthread_mutex_lock(&_outMu);
    for (;;) {
        if (atomic_load(&_abort) || serial != atomic_load(&_serial)) { stale = YES; break; }
        double now = [self clockNowLocked];
        double ahead = MAX(0.15, 4 * dur) * MAX(1.0, (double)_rate);
        if (_videoR.isReadyForMoreMediaData && (isFirst || _stepPending || pts - now <= ahead)) break;
        SheerWaitMs(&_outCv, &_outMu, 6);
    }
    if (!stale) {
        double now = [self clockNowLocked];
        if (!isFirst && _clockRunning && pts + dur < now) {
            // Decoding fell behind the clock: showing this frame late would only add judder.
            atomic_fetch_add(&_lateFrames, 1);
            (*lateRun)++;
        } else {
            *lateRun = 0;
            if (isFirst || _stepPending) {
                CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, true);
                if (atts && CFArrayGetCount(atts) > 0) {
                    CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
                    CFDictionarySetValue(d, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
                }
            }
            if (isFirst) {
                if (!_seekExact || _seekSnap || pts > _seekTarget) [self clockParkLocked:pts];
                _vStarted = YES;
                _vStartedAt = SheerNow();
                SheerLOG("first video frame pts=%.3f serial=%d", pts, serial);
            }
            // A renderer that failed (GPU reset, display change) takes nothing more until it is flushed.
            if (_videoR.status == AVQueuedSampleBufferRenderingStatusFailed) [_videoR flush];
            [_videoR enqueueSampleBuffer:sb];
            enqueued = YES;
            int slot = (_ringHead + _ringCount) % SHEER_RING;
            _ringPts[slot] = pts;
            if (_ringCount < SHEER_RING) _ringCount++; else _ringHead = (_ringHead + 1) % SHEER_RING;
            if (pts + dur > _lastVEnd) _lastVEnd = pts + dur;
            if (_stepPending && !isFirst && pts > _stepFrom + 1e-4) {
                [self clockSetTimeLocked:pts];
                _stepPending = NO;
            }
            [self tryOpenGateLocked];
            if (isFirst) pthread_cond_broadcast(&_outCv);    // the audio thread waits for the final position
        }
    }
    pthread_mutex_unlock(&_outMu);
    CFRelease(sb);
    if (stale) return NO;
    if (enqueued && isFirst) {
        *first = NO;
        if (_firstFrameSeconds == 0) {
            double took = SheerNow() - _openT0;
            BOOL hw = frame->format == AV_PIX_FMT_VIDEOTOOLBOX;
            BOOL interlaced = (frame->flags & AV_FRAME_FLAG_INTERLACED) != 0;
            [self postMain:^{
                self->_firstFrameSeconds = took;
                self->_info.hardwareDecoding = hw;
                if (interlaced) self->_info.interlaced = YES;
                [self notifyState];
            }];
        }
        [self seekDidCompleteForSerial:serial];
    }
    return YES;
}

/// Builds the field-rate deinterlacer (bwdif) for frames shaped like `f`.
- (AVFilterGraph *)newDeinterlacerForFrame:(AVFrame *)f timeBase:(AVRational)tb
                                     source:(AVFilterContext **)outSrc sink:(AVFilterContext **)outSink {
    AVFilterGraph *g = avfilter_graph_alloc();
    if (!g) return NULL;
    AVFilterContext *src = avfilter_graph_alloc_filter(g, avfilter_get_by_name("buffer"), "in");
    AVBufferSrcParameters *par = av_buffersrc_parameters_alloc();
    if (!src || !par) { av_free(par); avfilter_graph_free(&g); return NULL; }
    par->format = f->format;
    par->width = f->width;
    par->height = f->height;
    par->time_base = tb;
    par->sample_aspect_ratio = f->sample_aspect_ratio.num > 0 ? f->sample_aspect_ratio : (AVRational){1, 1};
    par->color_space = f->colorspace;
    par->color_range = f->color_range;
    int ret = av_buffersrc_parameters_set(src, par);
    av_free(par);
    AVFilterContext *deint = NULL, *sink = NULL;
    if (ret < 0 || avfilter_init_str(src, NULL) < 0 ||
        avfilter_graph_create_filter(&deint, avfilter_get_by_name("bwdif"), "deint",
                                     "mode=send_field:parity=auto:deint=interlaced", NULL, g) < 0 ||
        avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", NULL, NULL, g) < 0 ||
        avfilter_link(src, 0, deint, 0) < 0 || avfilter_link(deint, 0, sink, 0) < 0 ||
        avfilter_graph_config(g, NULL) < 0) {
        avfilter_graph_free(&g);
        return NULL;
    }
    *outSrc = src;
    *outSink = sink;
    return g;
}

// ---------------------------------------------------------------- Dolby Vision

/// The Dolby Vision profile of a stream this player hands to the system still coded, or 0.
/// Profile 5 has no other correct way to be shown; profile 8 gains its dynamic metadata.
- (int)dolbyVisionProfileToPassForStream:(AVStream *)st {
    AVCodecParameters *par = st->codecpar;
    if (!self.dolbyVisionEnabled || _dvFailed || par->codec_id != AV_CODEC_ID_HEVC) return 0;
    if (par->extradata_size < 23 || par->extradata[0] != 1) return 0;      // needs hvcC-style extradata (MP4, MKV)
    const AVPacketSideData *sd = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (!sd || sd->size < sizeof(AVDOVIDecoderConfigurationRecord)) return 0;
    const AVDOVIDecoderConfigurationRecord *rec = (const AVDOVIDecoderConfigurationRecord *)sd->data;
    if (rec->dv_profile != 5 && rec->dv_profile != 8) return 0;            // 7 is dual-layer: its base layer plays as HDR10
    if (rec->el_present_flag) return 0;
    return rec->dv_profile;
}

- (CMVideoFormatDescriptionRef)newDolbyVisionFormatForStream:(AVStream *)st CF_RETURNS_RETAINED {
    AVCodecParameters *par = st->codecpar;
    const AVPacketSideData *sd = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (!sd) return NULL;
    const AVDOVIDecoderConfigurationRecord *rec = (const AVDOVIDecoderConfigurationRecord *)sd->data;
    // The configuration box as it sits in an MP4 sample entry (24 bytes).
    uint8_t box[24] = {0};
    box[0] = rec->dv_version_major;
    box[1] = rec->dv_version_minor;
    uint16_t bits = (uint16_t)((rec->dv_profile << 9) | (rec->dv_level << 3) | (rec->rpu_present_flag << 2) |
                               (rec->el_present_flag << 1) | rec->bl_present_flag);
    box[2] = bits >> 8;
    box[3] = bits & 0xFF;
    box[4] = (uint8_t)((rec->dv_bl_signal_compatibility_id << 4) | ((rec->dv_md_compression & 3) << 2));
    NSDictionary *atoms = @{
        @"hvcC": [NSData dataWithBytes:par->extradata length:(NSUInteger)par->extradata_size],
        (rec->dv_profile >= 8 ? @"dvvC" : @"dvcC"): [NSData dataWithBytes:box length:sizeof(box)],
    };
    NSMutableDictionary *ext = [NSMutableDictionary dictionary];
    ext[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms;
    CFStringRef pri = par->color_primaries != AVCOL_PRI_UNSPECIFIED ? av_map_videotoolbox_color_primaries_from_av(par->color_primaries) : NULL;
    CFStringRef trc = par->color_trc != AVCOL_TRC_UNSPECIFIED ? av_map_videotoolbox_color_trc_from_av(par->color_trc) : NULL;
    CFStringRef mat = par->color_space != AVCOL_SPC_UNSPECIFIED ? av_map_videotoolbox_color_matrix_from_av(par->color_space) : NULL;
    if (pri) ext[(id)kCMFormatDescriptionExtension_ColorPrimaries] = (__bridge id)pri;
    if (trc) ext[(id)kCMFormatDescriptionExtension_TransferFunction] = (__bridge id)trc;
    if (mat) ext[(id)kCMFormatDescriptionExtension_YCbCrMatrix] = (__bridge id)mat;
    if (par->color_range == AVCOL_RANGE_JPEG) ext[(id)kCMFormatDescriptionExtension_FullRangeVideo] = @YES;
    AVRational sar = par->sample_aspect_ratio;
    if (sar.num > 0 && sar.den > 0 && sar.num != sar.den)
        ext[(id)kCMFormatDescriptionExtension_PixelAspectRatio] = @{
            (id)kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: @(sar.num),
            (id)kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: @(sar.den),
        };
    // Profile 5 is its own codec type; profile 8 is ordinary HEVC that also carries Dolby Vision.
    CMVideoCodecType type = rec->dv_profile == 5 ? kCMVideoCodecType_DolbyVisionHEVC : kCMVideoCodecType_HEVC;
    CMVideoFormatDescriptionRef fmt = NULL;
    if (CMVideoFormatDescriptionCreate(NULL, type, par->width, par->height, (__bridge CFDictionaryRef)ext, &fmt) != noErr) return NULL;
    return fmt;
}

/// Feeds Dolby Vision video to the display layer still coded: the system decodes it and applies the Dolby
/// Vision processing itself. Returns NO if the system could not decode it (the caller then decodes the base
/// layer the ordinary way).
- (BOOL)runDolbyVisionForStream:(AVStream *)st profile:(int)profile {
    CMVideoFormatDescriptionRef fmt = [self newDolbyVisionFormatForStream:st];
    if (!fmt) return NO;
    double tb = av_q2d(st->time_base);
    int decSerial = -1, seekAttempt = 0;
    BOOL exact = NO, snap = NO, shown = NO, gotKey = NO, parked = NO, gaveUp = NO;
    double target = 0, seekBack = 0;
    atomic_store(&_dvDecodeFailed, false);
    pthread_mutex_lock(&_outMu);
    _videoCoded = YES;
    pthread_mutex_unlock(&_outMu);
    SheerLOG("Dolby Vision profile %d: decoded by the system", profile);

    for (;;) {
        AVPacket *pkt = NULL;
        int pserial = 0;
        int r = SheerQueueGet(&_vq, &pkt, &pserial);
        if (r < 0) break;
        if (pserial != atomic_load(&_serial)) { if (pkt) av_packet_free(&pkt); continue; }
        if (pserial != decSerial) {
            decSerial = pserial;
            shown = gotKey = parked = NO;
            pthread_mutex_lock(&_outMu);
            target = _seekTarget; exact = _seekExact; snap = _seekSnap;
            seekBack = _seekBack; seekAttempt = _seekAttempt;
            pthread_mutex_unlock(&_outMu);
        }
        if (atomic_load(&_dvDecodeFailed) || _videoR.status == AVQueuedSampleBufferRenderingStatusFailed) {
            SheerLOG("Dolby Vision decode failed: %s", _videoR.error.localizedDescription.UTF8String ?: "?");
            if (pkt) av_packet_free(&pkt);
            gaveUp = YES;
            break;
        }
        if (!pkt) {
            pthread_mutex_lock(&_outMu);
            if (decSerial == atomic_load(&_serial)) {
                _vFinished = YES;
                [self tryOpenGateLocked];
                pthread_cond_broadcast(&_outCv);
            }
            pthread_mutex_unlock(&_outMu);
            if (!shown) [self seekDidCompleteForSerial:decSerial];
            continue;
        }
        BOOL key = (pkt->flags & AV_PKT_FLAG_KEY) != 0;
        int64_t ptsTs = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
        int64_t dtsTs = pkt->dts != AV_NOPTS_VALUE ? pkt->dts : ptsTs;
        double pts = ptsTs * tb - _startTime, dts = dtsTs * tb - _startTime;
        double dur = pkt->duration > 0 ? pkt->duration * tb : _frameDur;
        if (!gotKey) {
            if (!key) { av_packet_free(&pkt); continue; }       // decoding can only start on a keyframe
            if (pts > target + (exact ? 0.0005 : dur * 0.5 + 0.002) && target - seekBack > 0.01 && seekAttempt < 5) {
                double back = seekAttempt == 0 ? 1.0 : seekBack * 2;
                pthread_mutex_lock(&_mu);
                _seekReq = (SheerSeekReq){target, exact, YES, _seekStartedAt, snap, back, seekAttempt + 1};
                pthread_cond_signal(&_cv);
                pthread_mutex_unlock(&_mu);
                av_packet_free(&pkt);
                continue;
            }
            gotKey = YES;
        }
        // Frames that end before an exact seek's target are decoded (later ones depend on them) but not shown.
        BOOL hide = exact && pts + dur <= target + 1e-6;

        size_t size = (size_t)pkt->size;
        void *mem = malloc(size);
        memcpy(mem, pkt->data, size);
        av_packet_free(&pkt);
        CMBlockBufferRef bb = NULL;
        if (CMBlockBufferCreateWithMemoryBlock(NULL, mem, size, kCFAllocatorMalloc, NULL, 0, size, 0, &bb) != noErr) { free(mem); continue; }
        CMSampleTimingInfo timing = {SheerTime(dur), SheerTime(pts), SheerTime(dts)};
        CMSampleBufferRef sb = NULL;
        OSStatus os = CMSampleBufferCreateReady(NULL, bb, fmt, 1, 1, &timing, 1, &size, &sb);
        CFRelease(bb);
        if (os != noErr || !sb) continue;
        CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, true);
        if (atts && CFArrayGetCount(atts) > 0) {
            CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
            if (!key) {
                CFDictionarySetValue(d, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
                CFDictionarySetValue(d, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanTrue);
            }
            if (hide) CFDictionarySetValue(d, kCMSampleAttachmentKey_DoNotDisplay, kCFBooleanTrue);
            if (!hide && !shown && !exact) CFDictionarySetValue(d, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        }

        BOOL stale = NO, firstNow = NO;
        pthread_mutex_lock(&_outMu);
        for (;;) {
            if (atomic_load(&_abort) || decSerial != atomic_load(&_serial)) { stale = YES; break; }
            if (_videoR.status == AVQueuedSampleBufferRenderingStatusFailed) break;
            double now = [self clockNowLocked];
            if (_videoR.isReadyForMoreMediaData && (hide || !shown || dts - now <= 0.6 * MAX(1.0, (double)_rate))) break;
            SheerWaitMs(&_outCv, &_outMu, 6);
        }
        if (!stale) {
            [_videoR enqueueSampleBuffer:sb];
            atomic_fetch_add(&_decodedFrames, 1);
            if (!hide) {
                int slot = (_ringHead + _ringCount) % SHEER_RING;
                _ringPts[slot] = pts;
                if (_ringCount < SHEER_RING) _ringCount++; else _ringHead = (_ringHead + 1) % SHEER_RING;
                if (pts + dur > _lastVEnd) _lastVEnd = pts + dur;
                if (!parked) {
                    // A keyframe seek shows the keyframe; an exact one keeps the clock on the target, inside
                    // the frame it falls in (or on that frame's own time when stepping).
                    if (!exact) { [self clockParkLocked:pts]; parked = YES; }
                    else if (pts <= target + 1e-6) { if (snap) [self clockParkLocked:pts]; parked = YES; }
                }
                if (!shown) {
                    shown = firstNow = YES;
                    _vStarted = YES;
                    _vStartedAt = SheerNow();
                    SheerLOG("first Dolby Vision frame queued pts=%.3f serial=%d", pts, decSerial);
                    pthread_cond_broadcast(&_outCv);
                }
                [self tryOpenGateLocked];
            }
        }
        pthread_mutex_unlock(&_outMu);
        CFRelease(sb);
        if (stale || !firstNow) continue;
        if (_firstFrameSeconds == 0) {
            double took = SheerNow() - _openT0;
            [self postMain:^{
                self->_firstFrameSeconds = took;
                self->_info.hardwareDecoding = YES;
                self->_info.dolbyVisionRendered = YES;
                [self notifyState];
            }];
        }
        [self seekDidCompleteForSerial:decSerial];
    }
    pthread_mutex_lock(&_outMu);
    _videoCoded = NO;
    if (gaveUp) [_videoR flush];
    pthread_mutex_unlock(&_outMu);
    CFRelease(fmt);
    return !gaveUp;
}

- (void)videoThread {
    int dvProfile = [self dolbyVisionProfileToPassForStream:_ic->streams[_vIdx]];
    if (dvProfile) {
        if ([self runDolbyVisionForStream:_ic->streams[_vIdx] profile:dvProfile]) return;
        // The system could not decode it as Dolby Vision: show the base layer through our own decoder.
        _dvFailed = YES;
        if (atomic_load(&_abort)) return;
        [self postMain:^{ self->_info.dolbyVisionRendered = NO; [self notifyState]; }];
        pthread_mutex_lock(&_outMu);
        double at = [self clockNowLocked];
        pthread_mutex_unlock(&_outMu);
        pthread_mutex_lock(&_mu);
        _seekReq = (SheerSeekReq){MAX(0, at), YES, YES, SheerNow(), NO, 0, 0};
        pthread_cond_signal(&_cv);
        pthread_mutex_unlock(&_mu);
    }
    AVFrame *frame = av_frame_alloc();
    AVFrame *filtered = av_frame_alloc();
    AVFrame *held = av_frame_alloc();      // last frame skipped while seeking exactly
    __block BOOL haveHeld = NO;
    __block double heldPts = 0, heldDur = 0;
    SheerFrameConverter *conv = [SheerFrameConverter new];
    AVStream *st = _ic->streams[_vIdx];
    [conv setStreamParameters:st->codecpar];
    AVRational streamTB = st->time_base;
    __block CMVideoFormatDescriptionRef fmt = NULL;
    __block int decSerial = -1;
    __block BOOL first = YES, exact = NO;
    __block double target = 0, lastPts = NAN, seekBack = 0;
    __block int lateRun = 0, seekAttempt = 0;
    __block BOOL snap = NO;
    int errorRun = 0;
    long produced = 0;
    double nominalDur = _frameDur;

    AVFilterGraph *deint = NULL;
    AVFilterContext *deintSrc = NULL, *deintSink = NULL;
    int deintW = 0, deintH = 0, deintFmt = -1;

    // Takes one displayable frame: skips it while an exact seek is still short of its target, else shows it.
    BOOL (^present)(AVFrame *, AVRational, double) = ^BOOL(AVFrame *f, AVRational tbq, double fallbackDur) {
        double tb = av_q2d(tbq);
        int64_t ts = f->best_effort_timestamp != AV_NOPTS_VALUE ? f->best_effort_timestamp : f->pts;
        double dur = f->duration > 0 ? f->duration * tb : fallbackDur;
        double pts = ts != AV_NOPTS_VALUE ? ts * tb - self->_startTime : (isnan(lastPts) ? target : lastPts + dur);
        lastPts = pts;
        // An exact seek must show the frame the target falls in, so even slightly late is too late.
        double slack = exact ? 0.0005 : dur * 0.5 + 0.002;
        if (first && !haveHeld && pts > target + slack && target - seekBack > 0.01 && seekAttempt < 5) {
            // The first picture after the seek is already past the target: the container (MPEG-TS, raw
            // streams) put us after the keyframe we needed. Aim further back and try again.
            double back = seekAttempt == 0 ? 1.0 : seekBack * 2;
            SheerLOG("seek landed at %.3f, wanted %.3f: retrying %.1f s earlier", pts, target, back);
            pthread_mutex_lock(&self->_mu);
            self->_seekReq = (SheerSeekReq){target, exact, YES, self->_seekStartedAt, snap, back, seekAttempt + 1};
            pthread_cond_signal(&self->_cv);
            pthread_mutex_unlock(&self->_mu);
            av_frame_unref(f);
            return NO;
        }
        if (first && exact && pts + dur <= target + 1e-6) {
            av_frame_unref(held);
            av_frame_move_ref(held, f);
            haveHeld = YES; heldPts = pts; heldDur = dur;
            return YES;
        }
        BOOL alive = [self outputVideoFrame:f pts:pts duration:dur serial:decSerial
                                      first:&first converter:conv format:&fmt lateRun:&lateRun];
        av_frame_unref(f);
        return alive;
    };

    for (;;) {
        AVPacket *pkt = NULL;
        int pserial = 0;
        int r = SheerQueueGet(&_vq, &pkt, &pserial);
        if (r < 0) break;
        if (pserial != atomic_load(&_serial)) { if (pkt) av_packet_free(&pkt); continue; }
        if (pserial != decSerial) {
            avcodec_flush_buffers(_vctx);
            decSerial = pserial;
            first = YES; lateRun = 0; lastPts = NAN;
            haveHeld = NO; av_frame_unref(held);
            if (deint) { avfilter_graph_free(&deint); deintSrc = deintSink = NULL; }
            pthread_mutex_lock(&_outMu);
            target = _seekTarget; exact = _seekExact; snap = _seekSnap;
            seekBack = _seekBack; seekAttempt = _seekAttempt;
            pthread_mutex_unlock(&_outMu);
            _vctx->skip_frame = AVDISCARD_DEFAULT;
        }
        // Catching up to an exact seek target through a long run of frames: the ones nothing else depends
        // on need not be decoded at all. The last few before the target are decoded in full.
        BOOL catchingUp = NO;
        if (pkt && first && exact) {
            int64_t pts = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
            catchingUp = pts != AV_NOPTS_VALUE && pts * av_q2d(streamTB) - _startTime < target - nominalDur * 8 - 0.05;
        }
        _vctx->skip_frame = (catchingUp || lateRun >= 3) ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
        int sret = avcodec_send_packet(_vctx, pkt);
        if (pkt) av_packet_free(&pkt);
        if (sret < 0 && sret != AVERROR(EAGAIN) && sret != AVERROR_EOF) errorRun++;

        BOOL alive = YES, wantSoftware = NO;
        while (alive) {
            int rr = avcodec_receive_frame(_vctx, frame);
            if (rr == AVERROR(EAGAIN)) break;
            if (rr == AVERROR_EOF) {
                if (deint) {
                    // The deinterlacer holds a frame back; let it out.
                    if (av_buffersrc_add_frame_flags(deintSrc, NULL, 0) >= 0) {
                        AVRational otb = av_buffersink_get_time_base(deintSink);
                        while (alive && av_buffersink_get_frame(deintSink, filtered) >= 0) {
                            // The filter re-times frames in its own time base; the copied decoder stamp is stale.
                            filtered->best_effort_timestamp = filtered->pts;
                            alive = present(filtered, otb, nominalDur / 2);
                        }
                    }
                    avfilter_graph_free(&deint);
                    deintSrc = deintSink = NULL;
                }
                if (alive && first && haveHeld) {
                    // The seek target lies past the last frame: show that last frame.
                    pthread_mutex_lock(&_outMu);
                    if (decSerial == atomic_load(&_serial)) _seekExact = NO;
                    pthread_mutex_unlock(&_outMu);
                    alive = [self outputVideoFrame:held pts:heldPts duration:heldDur serial:decSerial
                                             first:&first converter:conv format:&fmt lateRun:&lateRun];
                }
                avcodec_flush_buffers(_vctx);
                pthread_mutex_lock(&_outMu);
                if (decSerial == atomic_load(&_serial)) {
                    _vFinished = YES;
                    [self tryOpenGateLocked];
                    pthread_cond_broadcast(&_outCv);
                }
                pthread_mutex_unlock(&_outMu);
                if (first) [self seekDidCompleteForSerial:decSerial];
                break;
            }
            if (rr < 0) { errorRun++; break; }
            errorRun = 0;
            produced++;
            atomic_fetch_add(&_decodedFrames, 1);

            BOOL interlaced = (frame->flags & AV_FRAME_FLAG_INTERLACED) != 0;
            BOOL hardware = frame->format == AV_PIX_FMT_VIDEOTOOLBOX;
            if (interlaced && hardware && self.deinterlaces && !_softwareOnly) {
                // Fields need the deinterlacer, which works on frames in memory: decode this stream in software.
                av_frame_unref(frame);
                wantSoftware = YES;
                break;
            }
            if (self.deinterlaces && !hardware && (deint || interlaced)) {
                if (deint && (deintW != frame->width || deintH != frame->height || deintFmt != frame->format)) {
                    avfilter_graph_free(&deint);
                    deintSrc = deintSink = NULL;
                }
                if (!deint) {
                    deint = [self newDeinterlacerForFrame:frame timeBase:streamTB source:&deintSrc sink:&deintSink];
                    deintW = frame->width; deintH = frame->height; deintFmt = frame->format;
                    if (deint) {
                        _frameDur = nominalDur / 2;
                        SheerLOG("deinterlacing %dx%d at field rate", frame->width, frame->height);
                    }
                }
                if (deint) {
                    if (frame->pts == AV_NOPTS_VALUE) frame->pts = frame->best_effort_timestamp;
                    if (av_buffersrc_add_frame_flags(deintSrc, frame, 0) >= 0) {
                        AVRational otb = av_buffersink_get_time_base(deintSink);
                        while (alive && av_buffersink_get_frame(deintSink, filtered) >= 0) {
                            // The filter re-times frames in its own time base; the copied decoder stamp is stale.
                            filtered->best_effort_timestamp = filtered->pts;
                            alive = present(filtered, otb, nominalDur / 2);
                        }
                    }
                    av_frame_unref(frame);
                    continue;
                }
            }
            alive = present(frame, streamTB, nominalDur);
        }

        BOOL hwStuck = errorRun >= 8 && produced == 0 && _vctx->hw_device_ctx && !_softwareOnly;
        if (hwStuck || wantSoftware) {
            // VideoToolbox cannot serve this stream (or it is interlaced): start over in software.
            _softwareOnly = YES;
            AVCodecContext *sw = [self openDecoderForStream:st hardware:NO];
            if (sw) {
                avcodec_free_context(&_vctx);
                _vctx = sw;
                errorRun = 0;
                decSerial = -1;
                pthread_mutex_lock(&_outMu);
                double at = _vStarted ? [self clockNowLocked] : target;
                pthread_mutex_unlock(&_outMu);
                pthread_mutex_lock(&_mu);
                _seekReq = (SheerSeekReq){MAX(0, at), YES, YES, SheerNow(), NO, 0, 0};
                pthread_cond_signal(&_cv);
                pthread_mutex_unlock(&_mu);
            }
        }
    }
    if (deint) avfilter_graph_free(&deint);
    if (fmt) CFRelease(fmt);
    av_frame_free(&frame);
    av_frame_free(&filtered);
    av_frame_free(&held);
}

// ================================================================ audio thread

- (void)destroyTempo {
    if (_tempoGraph) avfilter_graph_free(&_tempoGraph);
    _tempoSrc = _tempoSink = NULL;
    _tempoRate = 0;
}

/// Builds the pitch-preserving speed filter for the current output format.
- (BOOL)createTempoWithRate:(double)rate media:(double)media {
    [self destroyTempo];
    AVFilterGraph *g = avfilter_graph_alloc();
    if (!g) return NO;
    char layout[128] = {0};
    av_channel_layout_describe(&_aOutLayout, layout, sizeof(layout));
    char args[256];
    snprintf(args, sizeof(args), "time_base=1/%d:sample_rate=%d:sample_fmt=flt:channel_layout=%s",
             _aOutRate, _aOutRate, layout);
    AVFilterContext *src = NULL, *sink = NULL, *last = NULL;
    if (avfilter_graph_create_filter(&src, avfilter_get_by_name("abuffer"), "in", args, NULL, g) < 0 ||
        avfilter_graph_create_filter(&sink, avfilter_get_by_name("abuffersink"), "out", NULL, NULL, g) < 0) {
        avfilter_graph_free(&g);
        return NO;
    }
    last = src;
    double remaining = rate;
    int stage = 0;
    BOOL ok = YES;
    // One atempo stage covers 0.5–100; chain stages below that.
    while (ok) {
        double r = remaining < 0.5 ? 0.5 : remaining;
        remaining /= r;
        char name[16], val[32];
        snprintf(name, sizeof(name), "tempo%d", stage++);
        snprintf(val, sizeof(val), "%.6f", r);
        AVFilterContext *t = NULL;
        if (avfilter_graph_create_filter(&t, avfilter_get_by_name("atempo"), name, val, NULL, g) < 0 ||
            avfilter_link(last, 0, t, 0) < 0) { ok = NO; break; }
        last = t;
        if (fabs(remaining - 1.0) < 1e-6) break;
    }
    if (!ok || avfilter_link(last, 0, sink, 0) < 0 || avfilter_graph_config(g, NULL) < 0) {
        avfilter_graph_free(&g);
        return NO;
    }
    _tempoGraph = g;
    _tempoSrc = src;
    _tempoSink = sink;
    _tempoRate = rate;
    _tempoM0 = media;
    _tempoOut = 0;
    return YES;
}

- (BOOL)configureAudioWithFormat:(int)fmt rate:(int)rate layout:(const AVChannelLayout *)srcLayout {
    // The output keeps one format for its whole life (the device's own rate); everything is converted to it.
    double t0 = SheerNow();
    BOOL started = [_audio start];
    if (!_audio.isAvailable) {
        SheerLOG("no audio output");
        return NO;
    }
    AVChannelLayout in = {0};
    if (srcLayout->order == AV_CHANNEL_ORDER_UNSPEC || srcLayout->nb_channels <= 0)
        av_channel_layout_default(&in, MAX(1, srcLayout->nb_channels));
    else
        av_channel_layout_copy(&in, srcLayout);
    AVChannelLayout out = {0};
    av_channel_layout_from_mask(&out, _audio.channelMask);
    int outRate = (int)lround(_audio.sampleRate);

    if (_swr) swr_free(&_swr);
    int ret = swr_alloc_set_opts2(&_swr, &out, AV_SAMPLE_FMT_FLT, outRate, &in, (enum AVSampleFormat)fmt, rate, 0, NULL);
    if (ret < 0 || swr_init(_swr) < 0) {
        if (_swr) swr_free(&_swr);
        av_channel_layout_uninit(&in);
        av_channel_layout_uninit(&out);
        return NO;
    }
    av_channel_layout_uninit(&_aInLayout);
    av_channel_layout_copy(&_aInLayout, srcLayout);
    av_channel_layout_uninit(&_aOutLayout);
    av_channel_layout_copy(&_aOutLayout, &out);
    _aInRate = rate;
    _aInFmt = fmt;
    _aOutRate = outRate;
    _aOutCh = out.nb_channels;
    av_channel_layout_uninit(&in);
    av_channel_layout_uninit(&out);
    [self destroyTempo];
    _audio.volume = _volume;
    _audio.muted = _muted;
    SheerLOG("audio: %d Hz %d ch -> output %d Hz %d ch, started=%d in %.0f ms, latency %.1f ms", rate,
          srcLayout->nb_channels, outRate, _aOutCh, started, (SheerNow() - t0) * 1000, _audio.outputLatency * 1000);
    return YES;
}

/// Hands frames to the output, waiting for room. Returns NO when the position changed meanwhile.
- (BOOL)writeAudio:(const float *)buf frames:(int)n media:(double)media mediaPerFrame:(double)mpf serial:(int)serial {
    int done = 0;
    if (!_audio.isAvailable) return NO;
    while (done < n) {
        pthread_mutex_lock(&_outMu);
        int room;
        for (;;) {
            if (atomic_load(&_abort) || atomic_load(&_audioStop) || serial != atomic_load(&_serial)) {
                pthread_mutex_unlock(&_outMu);
                return NO;
            }
            room = _audio.writableFrames;
            if (room >= MIN(n - done, 1024)) break;
            SheerWaitMs(&_outCv, &_outMu, _audio.isPlaying ? 4 : 15);
        }
        int k = MIN(room, n - done);
        [_audio writeFrames:buf + (size_t)done * _aOutCh count:k media:media + done * mpf mediaPerFrame:mpf];
        done += k;
        double end = media + done * mpf;
        if (end > _lastAEnd) _lastAEnd = end;
        if (!_aStarted) {
            _aStarted = YES;
            SheerLOG("first audio in output, media=%.3f", media);
        }
        [self tryOpenGateLocked];
        pthread_mutex_unlock(&_outMu);
    }
    return YES;
}

- (BOOL)drainTempoForSerial:(int)serial {
    AVFrame *o = av_frame_alloc();
    BOOL alive = YES;
    while (alive && av_buffersink_get_frame(_tempoSink, o) >= 0) {
        if (o->format == AV_SAMPLE_FMT_FLT && o->nb_samples > 0) {
            double mpf = _tempoRate / _aOutRate;
            alive = [self writeAudio:(const float *)o->data[0] frames:o->nb_samples
                               media:_tempoM0 + _tempoOut * mpf mediaPerFrame:mpf serial:serial];
            _tempoOut += o->nb_samples;
        }
        av_frame_unref(o);
    }
    av_frame_free(&o);
    return alive;
}

/// Sends PCM starting at media time `media` through the speed filter (when not 1×) and on to the output.
- (BOOL)pushAudio:(const float *)pcm frames:(int)n media:(double)media rate:(double)rate serial:(int)serial {
    if (fabs(rate - 1.0) < 1e-4) {
        return [self writeAudio:pcm frames:n media:media mediaPerFrame:1.0 / _aOutRate serial:serial];
    }
    if (!_tempoGraph || _tempoRate != rate) {
        if (![self createTempoWithRate:rate media:media]) {
            // No filter: play unstretched rather than go silent.
            return [self writeAudio:pcm frames:n media:media mediaPerFrame:1.0 / _aOutRate serial:serial];
        }
    }
    AVFrame *f = av_frame_alloc();
    f->format = AV_SAMPLE_FMT_FLT;
    f->sample_rate = _aOutRate;
    f->nb_samples = n;
    av_channel_layout_copy(&f->ch_layout, &_aOutLayout);
    BOOL alive = YES;
    if (av_frame_get_buffer(f, 0) >= 0) {
        memcpy(f->data[0], pcm, (size_t)n * _aOutCh * sizeof(float));
        f->pts = AV_NOPTS_VALUE;
        if (av_buffersrc_add_frame_flags(_tempoSrc, f, 0) >= 0) alive = [self drainTempoForSerial:serial];
    }
    av_frame_free(&f);
    return alive;
}

// ---------------------------------------------------------------- system renderer: Dolby and surround

typedef struct { const void *data; UInt32 size; UInt32 channels; AudioStreamPacketDescription desc; BOOL used; } SheerConvIn;

static OSStatus SheerConvInput(AudioConverterRef c, UInt32 *ioPackets, AudioBufferList *io,
                              AudioStreamPacketDescription **outDesc, void *user) {
    SheerConvIn *in = user;
    if (in->used) { *ioPackets = 0; return 'more'; }
    io->mNumberBuffers = 1;
    io->mBuffers[0].mData = (void *)in->data;
    io->mBuffers[0].mDataByteSize = in->size;
    io->mBuffers[0].mNumberChannels = in->channels;
    in->desc = (AudioStreamPacketDescription){0, 0, in->size};
    if (outDesc) *outDesc = &in->desc;
    *ioPackets = 1;
    in->used = YES;
    return noErr;
}

static void SheerWriteWAV(NSString *path, NSData *pcm, int rate, int channels) {
    NSMutableData *d = [NSMutableData data];
    uint32_t bytes = (uint32_t)pcm.length, riff = 36 + bytes, fmtLen = 16, sr = (uint32_t)rate;
    uint16_t tag = 3, chn = (uint16_t)channels, align = (uint16_t)(channels * 4), bits = 32;
    uint32_t byteRate = sr * align;
    [d appendBytes:"RIFF" length:4]; [d appendBytes:&riff length:4]; [d appendBytes:"WAVEfmt " length:8];
    [d appendBytes:&fmtLen length:4]; [d appendBytes:&tag length:2]; [d appendBytes:&chn length:2];
    [d appendBytes:&sr length:4]; [d appendBytes:&byteRate length:4]; [d appendBytes:&align length:2];
    [d appendBytes:&bits length:2]; [d appendBytes:"data" length:4]; [d appendBytes:&bytes length:4];
    [d appendData:pcm];
    [d writeToFile:path atomically:YES];
}

/// Hands one buffer to the system renderer, waiting for room. NO when the position changed or the player is
/// closing; `*failed` when the renderer refused it.
- (BOOL)enqueueSystemAudio:(CMSampleBufferRef)sb start:(double)start end:(double)end serial:(int)serial
                     first:(BOOL *)first failed:(BOOL *)failed {
    pthread_mutex_lock(&_outMu);
    // Where playback starts is final once the first picture is out (a keyframe seek lands before the target).
    for (;;) {
        if (atomic_load(&_abort) || atomic_load(&_audioStop) || serial != atomic_load(&_serial)) { pthread_mutex_unlock(&_outMu); return NO; }
        if (!*first || _vIdx < 0 || _vStarted || _vFinished) break;
        SheerWaitMs(&_outCv, &_outMu, 5);
    }
    if (*first && end <= [self clockNowLocked]) {
        pthread_mutex_unlock(&_outMu);
        return YES;                 // wholly before the starting point: not needed
    }
    for (;;) {
        if (atomic_load(&_abort) || atomic_load(&_audioStop) || serial != atomic_load(&_serial)) { pthread_mutex_unlock(&_outMu); return NO; }
        if (_sysAudio.status == AVQueuedSampleBufferRenderingStatusFailed) break;
        if (_sysAudio.isReadyForMoreMediaData && start - [self clockNowLocked] <= 4.0 * MAX(1.0, (double)_rate)) break;
        SheerWaitMs(&_outCv, &_outMu, 8);
    }
    if (_sysAudio.status != AVQueuedSampleBufferRenderingStatusFailed) [_sysAudio enqueueSampleBuffer:sb];
    if (_sysAudio.status == AVQueuedSampleBufferRenderingStatusFailed) {
        SheerLOG("system audio renderer failed: %s", _sysAudio.error.localizedDescription.UTF8String ?: "?");
        *failed = YES;
        pthread_mutex_unlock(&_outMu);
        return NO;
    }
    if (!_aStarted) {
        _aStarted = YES;
        SheerLOG("first audio in system renderer, media=%.3f", start);
    }
    if (end > _lastAEnd) _lastAEnd = end;
    [self tryOpenGateLocked];
    pthread_mutex_unlock(&_outMu);
    if (*first) {
        *first = NO;
        if (_vIdx < 0) [self seekDidCompleteForSerial:serial];
    }
    return YES;
}

/// Plays a surround track through the system's renderer. Dolby Digital and Dolby Digital Plus go in still
/// coded, so Apple's Dolby decoder renders them (Atmos included); other codecs are decoded here and handed
/// over as multichannel PCM. Either way the system places the channels for the speakers or headphones in use.
/// Returns NO if the renderer would not take the stream.
- (BOOL)runSystemAudioForStream:(AVStream *)st coded:(BOOL)coded {
    AVCodecParameters *par = st->codecpar;
    double tb = av_q2d(st->time_base);
    int rate = par->sample_rate > 0 ? par->sample_rate : 48000;
    int channels = par->ch_layout.nb_channels;
    int framesPerPacket = par->frame_size > 0 ? par->frame_size : 1536;
    CMAudioFormatDescriptionRef fmt = NULL;
    AudioConverterRef check = NULL;
    NSMutableData *checkPCM = nil;
    const char *checkPath = getenv("SHEER_DOLBY_CHECK");     // development aid: Apple's decode of what we feed, as a WAV

    if (coded) {
        AudioStreamBasicDescription asbd = {0};
        asbd.mFormatID = par->codec_id == AV_CODEC_ID_EAC3 ? kAudioFormatEnhancedAC3 : kAudioFormatAC3;
        asbd.mSampleRate = rate;
        asbd.mChannelsPerFrame = (UInt32)channels;
        UInt32 size = sizeof(asbd);
        AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, NULL, &size, &asbd);
        if (asbd.mFramesPerPacket == 0) asbd.mFramesPerPacket = (UInt32)framesPerPacket;
        framesPerPacket = (int)asbd.mFramesPerPacket;
        if (CMAudioFormatDescriptionCreate(NULL, &asbd, 0, NULL, 0, NULL, NULL, &fmt) != noErr) return NO;
        if (checkPath) {
            AudioStreamBasicDescription out = {0};
            out.mSampleRate = rate;
            out.mFormatID = kAudioFormatLinearPCM;
            out.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
            out.mChannelsPerFrame = (UInt32)channels;
            out.mBitsPerChannel = 32;
            out.mBytesPerFrame = 4 * (UInt32)channels;
            out.mBytesPerPacket = out.mBytesPerFrame;
            out.mFramesPerPacket = 1;
            if (AudioConverterNew(&asbd, &out, &check) == noErr) checkPCM = [NSMutableData data];
        }
    }

    AVFrame *frame = av_frame_alloc();
    SwrContext *swr = NULL;
    int swrRate = 0, swrFmt = -1;
    AVChannelLayout swrLayout = {0};
    int decSerial = -1;
    BOOL first = YES, failed = NO;
    double target = 0;
    int64_t next = INT64_MIN;
    (void)target;

    for (;;) {
        AVPacket *pkt = NULL;
        int pserial = 0;
        int r = SheerQueueGet(&_aq, &pkt, &pserial);
        if (r < 0) break;
        if (pserial != atomic_load(&_serial)) { if (pkt) av_packet_free(&pkt); continue; }
        if (pserial != decSerial) {
            if (!coded) avcodec_flush_buffers(_actx);
            decSerial = pserial;
            first = YES;
            next = INT64_MIN;
            pthread_mutex_lock(&_outMu);
            target = _seekTarget;
            pthread_mutex_unlock(&_outMu);
        }

        if (coded) {
            if (!pkt) {
                pthread_mutex_lock(&_outMu);
                if (decSerial == atomic_load(&_serial)) { _aFinished = YES; [self tryOpenGateLocked]; }
                pthread_mutex_unlock(&_outMu);
                if (first && _vIdx < 0) [self seekDidCompleteForSerial:decSerial];
                continue;
            }
            int64_t ts = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
            double start = (ts != AV_NOPTS_VALUE ? ts * tb - _startTime : (next == INT64_MIN ? target : (double)next / rate)) + _audioDelay;
            double dur = pkt->duration > 0 ? pkt->duration * tb : (double)framesPerPacket / rate;
            next = llround((start - _audioDelay + dur) * rate);

            if (check) {
                SheerConvIn in = {pkt->data, (UInt32)pkt->size, (UInt32)channels, {0}, NO};
                float buf[4096 * 8];
                for (;;) {
                    AudioBufferList out;
                    out.mNumberBuffers = 1;
                    out.mBuffers[0].mData = buf;
                    out.mBuffers[0].mDataByteSize = sizeof(buf);
                    out.mBuffers[0].mNumberChannels = (UInt32)channels;
                    UInt32 frames = (UInt32)(sizeof(buf) / (4 * (size_t)channels));
                    AudioConverterFillComplexBuffer(check, SheerConvInput, &in, &frames, &out, NULL);
                    if (frames == 0) break;
                    if (checkPCM.length < (NSUInteger)rate * channels * 4 * 12)
                        [checkPCM appendBytes:buf length:frames * 4 * (NSUInteger)channels];
                }
            }

            void *mem = malloc((size_t)pkt->size);
            memcpy(mem, pkt->data, (size_t)pkt->size);
            size_t size = (size_t)pkt->size;
            av_packet_free(&pkt);
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(NULL, mem, size, kCFAllocatorMalloc, NULL, 0, size, 0, &bb) != noErr) { free(mem); continue; }
            AudioStreamPacketDescription desc = {0, 0, (UInt32)size};
            CMSampleBufferRef sb = NULL;
            OSStatus os = CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, bb, fmt, 1,
                              CMTimeMake(llround(start * rate), rate), &desc, &sb);
            CFRelease(bb);
            if (os != noErr || !sb) continue;
            [self enqueueSystemAudio:sb start:start end:start + dur serial:decSerial first:&first failed:&failed];
            CFRelease(sb);
            if (failed) break;
            continue;
        }

        // Decoded here, handed over as multichannel PCM.
        avcodec_send_packet(_actx, pkt);
        if (pkt) av_packet_free(&pkt);
        BOOL alive = YES;
        while (alive && !failed) {
            int rr = avcodec_receive_frame(_actx, frame);
            if (rr == AVERROR(EAGAIN)) break;
            if (rr == AVERROR_EOF) {
                avcodec_flush_buffers(_actx);
                pthread_mutex_lock(&_outMu);
                if (decSerial == atomic_load(&_serial)) { _aFinished = YES; [self tryOpenGateLocked]; }
                pthread_mutex_unlock(&_outMu);
                if (first && _vIdx < 0) [self seekDidCompleteForSerial:decSerial];
                break;
            }
            if (rr < 0) break;
            if (frame->nb_samples <= 0) { av_frame_unref(frame); continue; }

            if (!swr || frame->sample_rate != swrRate || frame->format != swrFmt ||
                av_channel_layout_compare(&frame->ch_layout, &swrLayout) != 0) {
                // The renderer needs to know which channel is which: only standard layouts can go this way.
                const AVChannelLayout *l = &frame->ch_layout;
                if (l->order != AV_CHANNEL_ORDER_NATIVE || l->nb_channels > 8 || (l->u.mask >> 18) != 0 || l->u.mask == 0) {
                    av_frame_unref(frame);
                    failed = YES;
                    break;
                }
                if (swr) swr_free(&swr);
                if (swr_alloc_set_opts2(&swr, l, AV_SAMPLE_FMT_FLT, frame->sample_rate, l,
                                        (enum AVSampleFormat)frame->format, frame->sample_rate, 0, NULL) < 0 || swr_init(swr) < 0) {
                    if (swr) swr_free(&swr);
                    av_frame_unref(frame);
                    failed = YES;
                    break;
                }
                av_channel_layout_uninit(&swrLayout);
                av_channel_layout_copy(&swrLayout, l);
                swrRate = frame->sample_rate;
                swrFmt = frame->format;
                rate = swrRate;
                channels = l->nb_channels;
                AudioStreamBasicDescription asbd = {0};
                asbd.mSampleRate = rate;
                asbd.mFormatID = kAudioFormatLinearPCM;
                asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
                asbd.mChannelsPerFrame = (UInt32)channels;
                asbd.mBitsPerChannel = 32;
                asbd.mBytesPerFrame = 4 * (UInt32)channels;
                asbd.mBytesPerPacket = asbd.mBytesPerFrame;
                asbd.mFramesPerPacket = 1;
                AudioChannelLayout layout = {0};
                layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap;
                layout.mChannelBitmap = (AudioChannelBitmap)(l->u.mask & 0x3FFFF);
                if (fmt) { CFRelease(fmt); fmt = NULL; }
                if (CMAudioFormatDescriptionCreate(NULL, &asbd, sizeof(layout), &layout, 0, NULL, NULL, &fmt) != noErr) {
                    av_frame_unref(frame);
                    failed = YES;
                    break;
                }
                next = INT64_MIN;
            }
            int cap = swr_get_out_samples(swr, frame->nb_samples);
            if (cap <= 0) { av_frame_unref(frame); continue; }
            size_t bytesPerFrame = 4 * (size_t)channels;
            uint8_t *mem = malloc((size_t)cap * bytesPerFrame);
            uint8_t *outp[1] = {mem};
            int n = swr_convert(swr, outp, cap, (const uint8_t **)frame->extended_data, frame->nb_samples);
            int64_t ts = frame->best_effort_timestamp != AV_NOPTS_VALUE ? frame->best_effort_timestamp : frame->pts;
            av_frame_unref(frame);
            if (n <= 0) { free(mem); continue; }
            double ptsSec = ts != AV_NOPTS_VALUE ? ts * tb - _startTime + _audioDelay : NAN;
            int64_t ptsSamples = isnan(ptsSec) ? (next == INT64_MIN ? llround(target * rate) : next) : llround(ptsSec * rate);
            if (next != INT64_MIN && llabs(ptsSamples - next) < rate / 25) ptsSamples = next;
            next = ptsSamples + n;
            if (checkPath && !checkPCM) checkPCM = [NSMutableData data];
            if (checkPCM && checkPCM.length < (NSUInteger)rate * channels * 4 * 12)
                [checkPCM appendBytes:mem length:(NSUInteger)n * bytesPerFrame];

            CMBlockBufferRef bb = NULL;
            size_t size = (size_t)n * bytesPerFrame;
            if (CMBlockBufferCreateWithMemoryBlock(NULL, mem, (size_t)cap * bytesPerFrame, kCFAllocatorMalloc, NULL,
                                                   0, size, 0, &bb) != noErr) { free(mem); continue; }
            CMSampleBufferRef sb = NULL;
            OSStatus os = CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, bb, fmt, n,
                              CMTimeMake(ptsSamples, rate), NULL, &sb);
            CFRelease(bb);
            if (os != noErr || !sb) continue;
            alive = [self enqueueSystemAudio:sb start:(double)ptsSamples / rate end:(double)next / rate
                                      serial:decSerial first:&first failed:&failed];
            CFRelease(sb);
        }
        if (failed) break;
    }
    if (checkPCM.length && checkPath) SheerWriteWAV(@(checkPath), checkPCM, rate, channels);
    if (check) AudioConverterDispose(check);
    if (swr) swr_free(&swr);
    av_channel_layout_uninit(&swrLayout);
    if (fmt) CFRelease(fmt);
    av_frame_free(&frame);
    return !failed;
}

- (void)audioThread {
    AVStream *st = _ic->streams[_aIdx];
    AVCodecParameters *apar = st->codecpar;
    BOOL dolby = apar->codec_id == AV_CODEC_ID_AC3 || apar->codec_id == AV_CODEC_ID_EAC3;
    BOOL atmos = (apar->codec_id == AV_CODEC_ID_EAC3 && apar->profile == AV_PROFILE_EAC3_DDP_ATMOS) ||
                 (apar->codec_id == AV_CODEC_ID_TRUEHD && apar->profile == AV_PROFILE_TRUEHD_ATMOS);
    int sourceChannels = apar->ch_layout.nb_channels;
    // Surround and Atmos go to the system's renderer; plain stereo stays on our own instant output.
    BOOL system = self.surroundEnabled && !_sysAudioFailed && (sourceChannels > 2 || (dolby && atmos));
    pthread_mutex_lock(&_outMu);
    [self useSystemAudioLocked:system];
    _sysAudio.volume = MIN(1, _volume);
    _sysAudio.muted = _muted;
    pthread_mutex_unlock(&_outMu);
    NSString *name = [@(avcodec_get_name(apar->codec_id)) uppercaseString];
    NSString *shape = sourceChannels == 6 ? @"5.1" : sourceChannels == 8 ? @"7.1" : [NSString stringWithFormat:@"%dch", sourceChannels];
    if (system) {
        [self setAudioRouteText:[NSString stringWithFormat:@"%@ %@%@ > system %@", name, shape, atmos ? @" Atmos" : @"",
                                 dolby ? @"Dolby decoder" : @"surround renderer"]];
        if ([self runSystemAudioForStream:st coded:dolby]) return;
        // The system would not take it: play it through our own output instead, from where we are.
        _sysAudioFailed = YES;
        if (atomic_load(&_abort) || atomic_load(&_audioStop)) return;
        pthread_mutex_lock(&_outMu);
        [self useSystemAudioLocked:NO];
        double at = [self clockNowLocked];
        pthread_mutex_unlock(&_outMu);
        pthread_mutex_lock(&_mu);
        _seekReq = (SheerSeekReq){MAX(0, at), YES, YES, SheerNow(), NO, 0, 0};
        pthread_cond_signal(&_cv);
        pthread_mutex_unlock(&_mu);
    }
    [self setAudioRouteText:[NSString stringWithFormat:@"%@ %@ > stereo, low latency", name,
                             sourceChannels <= 2 ? (sourceChannels == 1 ? @"mono" : @"stereo") : shape]];

    AVFrame *frame = av_frame_alloc();
    double tb = av_q2d(st->time_base);
    int decSerial = -1;
    BOOL first = YES;
    double target = 0, rate = 1;
    int64_t next = INT64_MIN;     // media position the next sample belongs at, in output samples
    float *silence = NULL;
    _aInRate = 0;

    // Bring the output device up while the first frames decode.
    if (_actx->sample_rate > 0 && _actx->sample_fmt != AV_SAMPLE_FMT_NONE)
        [self configureAudioWithFormat:_actx->sample_fmt rate:_actx->sample_rate layout:&_actx->ch_layout];

    for (;;) {
        AVPacket *pkt = NULL;
        int pserial = 0;
        int r = SheerQueueGet(&_aq, &pkt, &pserial);
        if (r < 0) break;
        if (pserial != atomic_load(&_serial)) { if (pkt) av_packet_free(&pkt); continue; }
        if (pserial != decSerial) {
            avcodec_flush_buffers(_actx);
            decSerial = pserial;
            first = YES;
            next = INT64_MIN;
            [self destroyTempo];
            pthread_mutex_lock(&_outMu);
            target = _seekTarget;
            rate = _rate;
            pthread_mutex_unlock(&_outMu);
        }
        avcodec_send_packet(_actx, pkt);
        if (pkt) av_packet_free(&pkt);

        BOOL alive = YES;
        while (alive) {
            int rr = avcodec_receive_frame(_actx, frame);
            if (rr == AVERROR(EAGAIN)) break;
            if (rr == AVERROR_EOF) {
                avcodec_flush_buffers(_actx);
                if (_tempoGraph && _tempoSrc) {
                    av_buffersrc_add_frame_flags(_tempoSrc, NULL, 0);
                    [self drainTempoForSerial:decSerial];
                    [self destroyTempo];
                }
                pthread_mutex_lock(&_outMu);
                if (decSerial == atomic_load(&_serial)) { _aFinished = YES; [self tryOpenGateLocked]; }
                pthread_mutex_unlock(&_outMu);
                if (first && _vIdx < 0) [self seekDidCompleteForSerial:decSerial];
                break;
            }
            if (rr < 0) break;
            if (frame->nb_samples <= 0) { av_frame_unref(frame); continue; }

            if (!_swr || frame->sample_rate != _aInRate || frame->format != _aInFmt ||
                av_channel_layout_compare(&frame->ch_layout, &_aInLayout) != 0) {
                if (![self configureAudioWithFormat:frame->format rate:frame->sample_rate layout:&frame->ch_layout]) {
                    av_frame_unref(frame);
                    continue;
                }
                next = INT64_MIN;
                first = YES;
            }
            int cap = swr_get_out_samples(_swr, frame->nb_samples);
            if (cap <= 0) { av_frame_unref(frame); continue; }
            float *mem = malloc((size_t)cap * _aOutCh * sizeof(float));
            uint8_t *outp[1] = {(uint8_t *)mem};
            int n = swr_convert(_swr, outp, cap, (const uint8_t **)frame->extended_data, frame->nb_samples);
            int64_t ts = frame->best_effort_timestamp != AV_NOPTS_VALUE ? frame->best_effort_timestamp : frame->pts;
            av_frame_unref(frame);
            if (n <= 0) { free(mem); continue; }

            if (first) {
                // The position is final once the first video frame is out (a keyframe seek lands before the target).
                double clock = target;
                BOOL stale = NO;
                pthread_mutex_lock(&_outMu);
                for (;;) {
                    if (atomic_load(&_abort) || atomic_load(&_audioStop) || decSerial != atomic_load(&_serial)) { stale = YES; break; }
                    if (_vIdx < 0 || _vStarted || _vFinished) break;
                    SheerWaitMs(&_outCv, &_outMu, 5);
                }
                if (!stale) {
                    clock = [self clockNowLocked];
                    if (_clockRunning) clock += 0.06 * rate;   // joining a running clock: aim a little ahead
                }
                pthread_mutex_unlock(&_outMu);
                if (stale) { free(mem); alive = NO; break; }
                next = llround(clock * _aOutRate);
            }

            double ptsSec = ts != AV_NOPTS_VALUE ? ts * tb - _startTime + _audioDelay : NAN;
            int64_t ptsSamples = isnan(ptsSec) ? next : llround(ptsSec * _aOutRate);
            int64_t delta = ptsSamples - next;
            // Decoders round timestamps; only a real jump counts as a gap.
            if (!first && llabs(delta) < _aOutRate / 25) delta = 0;
            float *pcm = mem;
            if (delta > 0) {
                if (delta > (int64_t)_aOutRate * 30) {
                    next = ptsSamples;      // a timestamp discontinuity: follow it
                } else {
                    // The track has a hole here (or starts later): keep the timeline with silence.
                    if (!silence) silence = calloc(4096 * 8, sizeof(float));
                    while (alive && delta > 0) {
                        int k = (int)MIN(delta, 4096);
                        alive = [self pushAudio:silence frames:k media:(double)next / _aOutRate rate:rate serial:decSerial];
                        next += k;
                        delta -= k;
                    }
                }
            } else if (delta < 0) {
                int64_t skip = MIN((int64_t)n, -delta);
                pcm += skip * _aOutCh;
                n -= (int)skip;
            }
            if (alive && n > 0) {
                alive = [self pushAudio:pcm frames:n media:(double)next / _aOutRate rate:rate serial:decSerial];
                next += n;
                if (alive && first) {
                    first = NO;
                    if (_vIdx < 0) [self seekDidCompleteForSerial:decSerial];
                }
            }
            free(mem);
        }
    }
    free(silence);
    av_frame_free(&frame);
}

// ================================================================ transport

- (void)tick {
    // Nothing playing for a while: let the audio device sleep. It is woken again on play.
    if (_state == SheerPlayerStatePlaying) {
        _idleSince = 0;
    } else if (_audio.isRunning) {
        if (_idleSince == 0) _idleSince = SheerNow();
        else if (SheerNow() - _idleSince > (getenv("SHEER_IDLE") ? atof(getenv("SHEER_IDLE")) : 60)) {
            _idleSince = 0;
            SheerAudioOutput *audio = _audio;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [audio stop]; });
        }
    }
    if (_state != SheerPlayerStatePlaying && _state != SheerPlayerStatePaused) return;
    BOOL ended = NO, systemStalled = NO;
    pthread_mutex_lock(&_outMu);
    [self tryOpenGateLocked];
    if (_systemAudio && _clockRunning && _wantPlay) {
        // The system renderer decides when sound (and with it the clock) starts. If it never does, stop relying on it.
        double now = CMTimeGetSeconds(CMTimebaseGetTime(_tb));
        if (_stallSince == 0 || fabs(now - _stallClock) > 1e-4) { _stallClock = now; _stallSince = SheerNow(); }
        else if (SheerNow() - _stallSince > 3.0 && !(_vFinished && _aFinished)) { systemStalled = YES; _stallSince = 0; }
    }
    if (_gateOpen && _wantPlay) {
        BOOL vDone = _vIdx < 0 || _vFinished, aDone = _aIdx < 0 || _aFinished;
        if (vDone && aDone) {
            double end = MAX(_lastVEnd, _lastAEnd);
            if ([self clockNowLocked] >= end - 0.005) ended = YES;
        }
    }
    pthread_mutex_unlock(&_outMu);
    if (systemStalled && ![self isSeeking]) {
        SheerLOG("system audio renderer did not start: falling back to our own output");
        _sysAudioFailed = YES;
        pthread_mutex_lock(&_mu);
        _reqAudioRestart = YES;
        pthread_cond_signal(&_cv);
        pthread_mutex_unlock(&_mu);
        [self refreshAtCurrentTime];
    }
    if (ended && ![self isSeeking]) [self handleEnd];
}

- (void)handleEnd {
    if (_loops && _seekable) {
        [self seekTo:0 exact:NO];
        return;
    }
    pthread_mutex_lock(&_outMu);
    _wantPlay = NO;
    [self clockStopLocked];
    pthread_mutex_unlock(&_outMu);
    _state = SheerPlayerStateEnded;
    [self notifyState];
    id<SheerPlayerDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(playerDidReachEnd:)]) [d playerDidReachEnd:self];
}

- (void)play {
    if (_state == SheerPlayerStateEnded) {
        _state = SheerPlayerStatePlaying;
        pthread_mutex_lock(&_outMu); _wantPlay = YES; pthread_mutex_unlock(&_outMu);
        [self seekTo:0 exact:NO];
        [self notifyState];
        return;
    }
    if (_state != SheerPlayerStatePaused && _state != SheerPlayerStateOpening) return;
    pthread_mutex_lock(&_outMu);
    _wantPlay = YES;
    _stepPending = NO;
    // (The system renderer plays by timestamp, so it follows the moved clock by itself.)
    BOOL resync = _clockMovedWhilePaused && _aIdx >= 0 && !_systemAudio;
    _clockMovedWhilePaused = NO;
    if (!resync) {
        if (_gateOpen) [self clockStartLocked]; else [self tryOpenGateLocked];
    }
    pthread_cond_broadcast(&_outCv);
    pthread_mutex_unlock(&_outMu);
    if (_state == SheerPlayerStatePaused) { _state = SheerPlayerStatePlaying; [self notifyState]; }
    // Frame stepping moved the picture without the sound: line the sound up again before playing.
    if (resync) [self seekTo:self.currentTime exact:YES];
}

- (void)pause {
    if (_state != SheerPlayerStatePlaying && _state != SheerPlayerStateOpening) return;
    pthread_mutex_lock(&_outMu);
    _wantPlay = NO;
    [self clockStopLocked];
    pthread_mutex_unlock(&_outMu);
    if (_state == SheerPlayerStatePlaying) { _state = SheerPlayerStatePaused; [self notifyState]; }
}

- (void)warmUp {
    _idleSince = 0;
    if (!_audio.isRunning && _state != SheerPlayerStateIdle) {
        SheerAudioOutput *audio = _audio;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [audio start]; });
    }
}

- (void)togglePlay {
    if (_state == SheerPlayerStatePlaying) [self pause]; else [self play];
}

- (void)seekTo:(double)seconds exact:(BOOL)exact { [self seekTo:seconds exact:exact snap:NO]; }

/// `snap` leaves the clock on the shown frame's own timestamp instead of on `seconds`.
- (void)seekTo:(double)seconds exact:(BOOL)exact snap:(BOOL)snap {
    if (_state == SheerPlayerStateIdle || _state == SheerPlayerStateOpening || _state == SheerPlayerStateFailed) return;
    if (!_seekable) return;
    double t = MAX(0, seconds);
    if (_duration > 0) t = MIN(t, _duration);
    if (_state == SheerPlayerStateEnded) {
        // Leaving the end by seeking: stay paused on the new frame.
        _state = SheerPlayerStatePaused;
        [self notifyState];
    }
    SheerSeekReq req = {t, exact, YES, SheerNow(), snap, 0, 0};
    pthread_mutex_lock(&_mu);
    _seekShownTarget = t;
    if (_seekInFlight) {
        _pendingSeek = req;
    } else {
        _seekReq = req;
        _seekInFlight = YES;
        pthread_cond_signal(&_cv);
    }
    pthread_mutex_unlock(&_mu);
}

- (void)seekBy:(double)delta {
    [self seekTo:self.currentTime + delta exact:YES];
}

- (void)refreshAtCurrentTime {
    if (_state == SheerPlayerStatePlaying || _state == SheerPlayerStatePaused) [self seekTo:self.currentTime exact:YES];
}

- (void)stepFrame:(NSInteger)direction {
    if (_state != SheerPlayerStatePlaying && _state != SheerPlayerStatePaused && _state != SheerPlayerStateEnded) return;
    if (_vIdx < 0) return;
    if (_state == SheerPlayerStateEnded && direction > 0) return;
    if ([self isSeeking]) return;
    BOOL seekBack = NO, seekAhead = NO;
    double backTarget = 0, aheadTarget = 0;
    pthread_mutex_lock(&_outMu);
    _wantPlay = NO;
    [self clockStopLocked];
    double now = [self clockNowLocked];
    if (direction > 0) {
        double best = INFINITY;
        for (int i = 0; i < _ringCount; i++) {
            double p = _ringPts[(_ringHead + i) % SHEER_RING];
            if (p > now + 1e-4 && p < best) best = p;
        }
        if (_videoCoded) {
            // Coded video is queued in decoding order, so the next picture may not be in yet, and the
            // queue cannot be emptied mid-stream. Step when the neighbour is known, otherwise seek to it.
            if (isfinite(best) && best - now < _frameDur * 1.5) {
                [self clockSetTimeLocked:best];
            } else if (!_vFinished || isfinite(best)) {
                seekAhead = YES;
                aheadTarget = now + _frameDur * 1.5;
            }
        } else if (isfinite(best)) {
            [self clockSetTimeLocked:best];
            _clockMovedWhilePaused = YES;
        } else if (!_vFinished) {
            // Everything queued is already behind us, and a paused renderer keeps it: make room for the next frame.
            [_videoR flush];
            _stepPending = YES;
            _stepFrom = now;
            _clockMovedWhilePaused = YES;
        }
        pthread_cond_broadcast(&_outCv);
    } else {
        double cur = -INFINITY;
        for (int i = 0; i < _ringCount; i++) {
            double p = _ringPts[(_ringHead + i) % SHEER_RING];
            if (p <= now + 1e-4 && p > cur) cur = p;
        }
        if (!isfinite(cur)) cur = now;
        backTarget = cur - _frameDur * 0.5;
        seekBack = backTarget > -_frameDur;
    }
    pthread_mutex_unlock(&_outMu);
    if (_state != SheerPlayerStatePaused) { _state = SheerPlayerStatePaused; [self notifyState]; }
    if (seekBack) [self seekTo:MAX(0, backTarget) exact:YES snap:YES];
    if (seekAhead) [self seekTo:aheadTarget exact:YES snap:YES];
}

// ================================================================ tracks

- (void)selectAudioTrack:(NSInteger)trackID {
    if (_state == SheerPlayerStateIdle || _state == SheerPlayerStateOpening || trackID == _selAudio) return;
    pthread_mutex_lock(&_mu);
    _reqAudioTrack = trackID;
    _hasReqAudio = YES;
    pthread_cond_signal(&_cv);
    pthread_mutex_unlock(&_mu);
    [self refreshAtCurrentTime];
}

- (void)selectSubtitleTrack:(NSInteger)trackID {
    if (_state == SheerPlayerStateIdle || _state == SheerPlayerStateOpening) return;
    pthread_mutex_lock(&_mu);
    _reqSubTrack = trackID;
    _hasReqSub = YES;
    pthread_cond_signal(&_cv);
    pthread_mutex_unlock(&_mu);
    // An embedded track only has the packets read from now on; go back for the current ones.
    if (trackID >= 0 && trackID < kExternalTrackBase) [self refreshAtCurrentTime];
}

- (NSInteger)addExternalSubtitle:(NSURL *)url {
    if (_state == SheerPlayerStateIdle || _state == SheerPlayerStateOpening || _state == SheerPlayerStateFailed) return -1;
    CGSize vs = _info ? CGSizeMake(MAX(1, _info.width), MAX(1, _info.height)) : CGSizeMake(1920, 1080);
    NSString *codec = nil;
    SheerSubtitleStore *store = [SheerSubtitleStore storeWithFileURL:url videoSize:vs codec:&codec];
    if (!store) return -1;
    NSInteger tid = _nextExternalID++;
    @synchronized (_extStores) { _extStores[@(tid)] = store; }
    SheerTrack *t = [SheerTrack new];
    t.trackID = tid;
    t.kind = SheerTrackKindSubtitle;
    t.codec = codec ?: @"";
    t.title = url.lastPathComponent;
    t.isExternal = YES;
    // "Movie.zh.srt" or "Movie.chs.ass": the part between the name and the extension is the language.
    NSString *stem = url.URLByDeletingPathExtension.lastPathComponent;
    NSString *tag = stem.pathExtension.lowercaseString;
    if (tag.length >= 2 && tag.length <= 8) t.language = tag;
    _tracks = [_tracks arrayByAddingObject:t];
    id<SheerPlayerDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(playerTracksDidChange:)]) [d playerTracksDidChange:self];
    return tid;
}

// ================================================================ frames and stats

- (CGImageRef)copyCurrentFrameImage {
    CVPixelBufferRef pb = [_videoR copyDisplayedPixelBuffer];
    if (!pb) return NULL;
    CGImageRef img = SheerCreateImageFromPixelBuffer(pb, 0);
    CVPixelBufferRelease(pb);
    return img;
}

- (void)loadStats:(void (^)(SheerPlaybackStats *))completion {
    SheerPlaybackStats *s = [SheerPlaybackStats new];
    s.decodedFrames = atomic_load(&_decodedFrames);
    s.lateFramesSkipped = atomic_load(&_lateFrames);
    s.openSeconds = _openSeconds;
    s.firstFrameSeconds = _firstFrameSeconds;
    s.lastSeekSeconds = _lastSeekSeconds;
    s.videoPacketsQueued = _vq.count;
    s.audioPacketsQueued = _aq.count;
    [_videoR loadVideoPerformanceMetricsWithCompletionHandler:^(AVVideoPerformanceMetrics *m) {
        if (m) {
            s.rendererTotalFrames = m.totalNumberOfFrames;
            s.rendererDroppedFrames = m.numberOfDroppedFrames;
            s.rendererOptimizedFrames = m.numberOfFramesDisplayedUsingOptimizedCompositing;
            s.rendererFrameDelay = m.totalAccumulatedFrameDelay;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(s); });
    }];
}

@end
