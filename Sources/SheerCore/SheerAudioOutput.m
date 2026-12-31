#import "SheerInternal.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <mach/mach_time.h>

typedef struct {
    uint64_t start;     // absolute frame index of the first frame
    uint32_t frames;
    double media;       // media time of the first frame
    double mpf;         // media seconds per frame
} SheerSeg;

#define SHEER_SEGS 4096

static mach_timebase_info_data_t gTimebase;

static uint64_t SheerSecondsToHost(double s) {
    return (uint64_t)(s * 1e9 * gTimebase.denom / gTimebase.numer);
}

double SheerHostToSeconds(uint64_t host) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&gTimebase); });
    return (double)host * gTimebase.numer / gTimebase.denom / 1e9;
}

@implementation SheerAudioOutput {
    AudioUnit _au;
    BOOL _started;
    float *_ring;
    uint32_t _cap;          // frames, power of two
    int _ch;
    double _rate;
    uint32_t _bitmap;

    _Atomic uint64_t _w, _r, _discardUntil;
    SheerSeg _segs[SHEER_SEGS];
    _Atomic uint32_t _segW, _segR;
    _Atomic bool _playing, _running;
    _Atomic float _gain;
    float _gainCur;

    _Atomic uint32_t _seq;
    SheerAudioAnchor _anchor;
    _Atomic uint64_t _latencyHost;
    uint64_t _gen;
    AudioObjectPropertyListenerBlock _deviceListener;
    // Development aid (SHEER_AUDIO_DUMP=path): what the device was handed, to inspect offline.
    float *_dump;
    uint32_t _dumpCap;
    _Atomic uint32_t _dumpN;
}

@synthesize volume = _volume, muted = _muted, allowMultichannel = _allowMultichannel;

- (instancetype)init {
    if ((self = [super init])) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{ mach_timebase_info(&gTimebase); });
        _volume = 1;
        atomic_store(&_gain, 1.0f);
        _gainCur = 1;
        __weak typeof(self) weak = self;
        _deviceListener = ^(UInt32 n, const AudioObjectPropertyAddress *addrs) { [weak updateLatency]; };
        AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &addr, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), _deviceListener);
    }
    return self;
}

- (void)dealloc {
    [self shutdown];
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &addr, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), _deviceListener);
    free(_ring);
}

- (int)channels { return _ch; }
- (double)sampleRate { return _rate; }

- (void)applyGain {
    atomic_store(&_gain, _muted ? 0.0f : _volume);
}
- (void)setVolume:(float)volume { _volume = MAX(0, MIN(2, volume)); [self applyGain]; }
- (float)volume { return _volume; }
- (void)setMuted:(BOOL)muted { _muted = muted; [self applyGain]; }
- (BOOL)muted { return _muted; }

static AudioDeviceID SheerDefaultOutputDevice(void) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &dev);
    return dev;
}

+ (int)outputDeviceChannelCount {
    AudioDeviceID dev = SheerDefaultOutputDevice();
    if (dev == kAudioObjectUnknown) return 2;
    AudioObjectPropertyAddress addr = {kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &addr, 0, NULL, &size) != noErr || size == 0) return 2;
    AudioBufferList *list = malloc(size);
    int ch = 0;
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, list) == noErr)
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) ch += list->mBuffers[i].mNumberChannels;
    free(list);
    return ch > 0 ? ch : 2;
}

/// Time between a sample leaving the render callback and reaching the listener (Bluetooth: ~0.2 s).
- (void)updateLatency {
    AudioDeviceID dev = SheerDefaultOutputDevice();
    double seconds = 0;
    if (dev != kAudioObjectUnknown) {
        Float64 rate = 48000;
        UInt32 size = sizeof(rate);
        AudioObjectPropertyAddress addr = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &rate);
        UInt32 frames = 0, v = 0;
        size = sizeof(v);
        addr = (AudioObjectPropertyAddress){kAudioDevicePropertyLatency, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
        if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &v) == noErr) frames += v;
        size = sizeof(v);
        addr.mSelector = kAudioDevicePropertySafetyOffset;
        if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &v) == noErr) frames += v;
        addr.mSelector = kAudioDevicePropertyStreams;
        UInt32 ssize = 0;
        if (AudioObjectGetPropertyDataSize(dev, &addr, 0, NULL, &ssize) == noErr && ssize >= sizeof(AudioStreamID)) {
            AudioStreamID *streams = malloc(ssize);
            if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &ssize, streams) == noErr) {
                AudioObjectPropertyAddress sa = {kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
                size = sizeof(v);
                if (AudioObjectGetPropertyData(streams[0], &sa, 0, NULL, &size, &v) == noErr) frames += v;
            }
            free(streams);
        }
        if (rate > 0) seconds = frames / rate;
    }
    if (_au) {
        Float64 auLatency = 0;
        UInt32 size = sizeof(auLatency);
        if (AudioUnitGetProperty(_au, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &auLatency, &size) == noErr)
            seconds += auLatency;
    }
    if (seconds < 0 || seconds > 2) seconds = 0;
    atomic_store(&_latencyHost, SheerSecondsToHost(seconds));
}

- (double)outputLatency { return SheerHostToSeconds(atomic_load(&_latencyHost)); }

static OSStatus SheerRender(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                         UInt32 bus, UInt32 nframes, AudioBufferList *io) {
    __unsafe_unretained SheerAudioOutput *o = (__bridge __unsafe_unretained SheerAudioOutput *)ref;
    float *out = io->mBuffers[0].mData;
    const int ch = o->_ch;
    uint64_t r = atomic_load_explicit(&o->_r, memory_order_relaxed);
    uint64_t d = atomic_load_explicit(&o->_discardUntil, memory_order_acquire);
    if (d > r) r = d;
    uint64_t w = atomic_load_explicit(&o->_w, memory_order_acquire);
    bool playing = atomic_load_explicit(&o->_playing, memory_order_relaxed);
    uint32_t avail = (uint32_t)(w - r);
    uint32_t n = playing ? (avail < nframes ? avail : nframes) : 0;

    bool valid = false;
    double media = 0, mpf = 0;
    uint32_t sr = atomic_load_explicit(&o->_segR, memory_order_relaxed);
    uint32_t sw = atomic_load_explicit(&o->_segW, memory_order_acquire);
    while (sr != sw) {
        const SheerSeg *s = &o->_segs[sr % SHEER_SEGS];
        if (s->start + s->frames <= r) { sr++; continue; }
        if (n > 0 && s->start <= r) {
            media = s->media + (double)(r - s->start) * s->mpf;
            mpf = s->mpf;
            valid = true;
        }
        break;
    }
    atomic_store_explicit(&o->_segR, sr, memory_order_release);

    float g0 = o->_gainCur, g1 = atomic_load_explicit(&o->_gain, memory_order_relaxed);
    if (n > 0) {
        uint32_t mask = o->_cap - 1;
        float step = (g1 - g0) / (float)n;
        float g = g0;
        for (uint32_t i = 0; i < n; i++) {
            const float *src = o->_ring + (size_t)((r + i) & mask) * ch;
            float *dst = out + (size_t)i * ch;
            for (int c = 0; c < ch; c++) {
                float x = src[c] * g;
                dst[c] = x > 1.0f ? 1.0f : (x < -1.0f ? -1.0f : x);
            }
            g += step;
        }
        o->_gainCur = g1;
    }
    if (n < nframes) memset(out + (size_t)n * ch, 0, (size_t)(nframes - n) * ch * sizeof(float));
    if (n == 0) *flags |= kAudioUnitRenderAction_OutputIsSilence;
    atomic_store_explicit(&o->_r, r + n, memory_order_release);
    if (o->_dump) {
        uint32_t at = atomic_load_explicit(&o->_dumpN, memory_order_relaxed);
        uint32_t k = at + nframes <= o->_dumpCap ? nframes : o->_dumpCap - at;
        if (k > 0) {
            // Before the volume is applied, so a muted test run still shows what would be heard.
            uint32_t mask = o->_cap - 1;
            float *d = o->_dump + (size_t)at * ch;
            for (uint32_t i = 0; i < k; i++) {
                if (i < n) memcpy(d + (size_t)i * ch, o->_ring + (size_t)((r + i) & mask) * ch, (size_t)ch * sizeof(float));
                else memset(d + (size_t)i * ch, 0, (size_t)ch * sizeof(float));
            }
            atomic_store_explicit(&o->_dumpN, at + k, memory_order_relaxed);
        }
    }

    // Publish where the media clock stands: frame `r` is heard at mHostTime + latency.
    uint32_t seq = atomic_load_explicit(&o->_seq, memory_order_relaxed);
    atomic_store_explicit(&o->_seq, seq + 1, memory_order_release);
    o->_anchor.media = media;
    o->_anchor.mediaRate = mpf * o->_rate;
    o->_anchor.host = ts->mHostTime + atomic_load_explicit(&o->_latencyHost, memory_order_relaxed);
    o->_anchor.gen = ++o->_gen;
    o->_anchor.valid = valid;
    atomic_store_explicit(&o->_seq, seq + 2, memory_order_release);
    return noErr;
}

- (SheerAudioAnchor)anchor {
    SheerAudioAnchor a;
    for (;;) {
        uint32_t s0 = atomic_load_explicit(&_seq, memory_order_acquire);
        if (s0 & 1) continue;
        a = _anchor;
        uint32_t s1 = atomic_load_explicit(&_seq, memory_order_acquire);
        if (s0 == s1) break;
    }
    return a;
}

- (void)shutdown {
    @synchronized (self) {
        if (_au) {
            if (_started) AudioOutputUnitStop(_au);
            AudioUnitUninitialize(_au);
            AudioComponentInstanceDispose(_au);
            _au = NULL;
            _started = NO;
        }
        atomic_store(&_playing, false);
        atomic_store(&_running, false);
    }
}

- (BOOL)isRunning { return atomic_load(&_running); }
- (BOOL)isAvailable { return _ring != NULL; }
- (uint64_t)channelMask { return _bitmap; }

static double SheerDeviceSampleRate(void) {
    AudioDeviceID dev = SheerDefaultOutputDevice();
    Float64 rate = 0;
    if (dev != kAudioObjectUnknown) {
        UInt32 size = sizeof(rate);
        AudioObjectPropertyAddress addr = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &rate);
    }
    return (rate >= 32000 && rate <= 192000) ? rate : 48000;
}

/// Builds the output unit once, in the device's own rate, so no file ever needs it rebuilt.
- (BOOL)createUnit {
    double rate = SheerDeviceSampleRate();
    // Stereo unless multichannel output was asked for: a device that reports 6 or 8 channels is not
    // necessarily a 5.1/7.1 speaker set (displays with speaker arrays report 8), and a wrong guess loses dialogue.
    int deviceCh = [SheerAudioOutput outputDeviceChannelCount];
    int channels = 2;
    if (_allowMultichannel) channels = deviceCh >= 8 ? 8 : (deviceCh >= 6 ? 6 : 2);
    uint32_t bitmap = channels == 8 ? 0x63F : (channels == 6 ? 0x3F : 0x3);

    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    AudioUnit au = NULL;
    if (!comp || AudioComponentInstanceNew(comp, &au) != noErr) return NO;

    AudioStreamBasicDescription asbd = {0};
    asbd.mSampleRate = rate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mChannelsPerFrame = (UInt32)channels;
    asbd.mBitsPerChannel = 32;
    asbd.mBytesPerFrame = 4 * (UInt32)channels;
    asbd.mBytesPerPacket = asbd.mBytesPerFrame;
    asbd.mFramesPerPacket = 1;
    OSStatus st = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, sizeof(asbd));
    if (st == noErr && channels > 2) {
        AudioChannelLayout layout = {0};
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap;
        layout.mChannelBitmap = bitmap;
        AudioUnitSetProperty(au, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, 0, &layout, sizeof(layout));
    }
    _rate = rate;
    _ch = channels;
    _bitmap = bitmap;
    uint32_t cap = 1;
    while (cap < (uint32_t)(rate * 0.5)) cap <<= 1;
    _ring = calloc((size_t)cap * channels, sizeof(float));
    _cap = cap;
    _gainCur = atomic_load(&_gain);

    AURenderCallbackStruct cb = {SheerRender, (__bridge void *)self};
    if (st == noErr) st = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));
    if (st == noErr) st = AudioUnitInitialize(au);
    if (st != noErr) {
        AudioComponentInstanceDispose(au);
        free(_ring);
        _ring = NULL;
        return NO;
    }
    _au = au;
    const char *dumpPath = getenv("SHEER_AUDIO_DUMP");
    if (dumpPath && !_dump) {
        _dumpCap = (uint32_t)(rate * 12);
        _dump = calloc((size_t)_dumpCap * channels, sizeof(float));
        NSString *path = @(dumpPath);
        __unsafe_unretained SheerAudioOutput *me = self;
        atexit_b(^{
            uint32_t frames = atomic_load(&me->_dumpN);
            NSMutableData *d = [NSMutableData data];
            uint32_t bytes = frames * (uint32_t)me->_ch * 4, riff = 36 + bytes, fmtLen = 16, sr = (uint32_t)me->_rate;
            uint16_t tag = 3, chn = (uint16_t)me->_ch, align = (uint16_t)(me->_ch * 4), bits = 32;
            uint32_t byteRate = sr * align;
            [d appendBytes:"RIFF" length:4]; [d appendBytes:&riff length:4]; [d appendBytes:"WAVEfmt " length:8];
            [d appendBytes:&fmtLen length:4]; [d appendBytes:&tag length:2]; [d appendBytes:&chn length:2];
            [d appendBytes:&sr length:4]; [d appendBytes:&byteRate length:4]; [d appendBytes:&align length:2];
            [d appendBytes:&bits length:2]; [d appendBytes:"data" length:4]; [d appendBytes:&bytes length:4];
            [d appendBytes:me->_dump length:bytes];
            [d writeToFile:path atomically:YES];
        });
    }
    return YES;
}

- (BOOL)start {
    @synchronized (self) {
        if (_started) return YES;
        if (!_au && ![self createUnit]) return NO;
        if (AudioOutputUnitStart(_au) != noErr) return NO;
        _started = YES;
        atomic_store(&_running, true);
        [self updateLatency];
        return YES;
    }
}

- (void)restart {
    @synchronized (self) {
        if (_started) { AudioOutputUnitStop(_au); _started = NO; atomic_store(&_running, false); }
    }
    [self start];
}

- (void)stop {
    @synchronized (self) {
        if (!_started) return;
        AudioOutputUnitStop(_au);
        _started = NO;
        atomic_store(&_running, false);
    }
}

- (void)setPlaying:(BOOL)playing { atomic_store(&_playing, playing); }
- (BOOL)isPlaying { return atomic_load(&_playing); }

- (void)flush {
    atomic_store(&_discardUntil, atomic_load(&_w));
}

- (uint64_t)readPosition {
    uint64_t r = atomic_load(&_r), d = atomic_load(&_discardUntil);
    return d > r ? d : r;
}

- (int)queuedFrames {
    if (!_ring) return 0;
    return (int)(atomic_load(&_w) - [self readPosition]);
}

- (int)writableFrames {
    if (!_ring) return 0;
    return (int)_cap - [self queuedFrames];
}

- (void)writeFrames:(const float *)frames count:(int)count media:(double)media mediaPerFrame:(double)mpf {
    if (!_ring || count <= 0) return;
    uint64_t w = atomic_load(&_w);
    uint32_t mask = _cap - 1;
    uint32_t pos = (uint32_t)(w & mask);
    uint32_t first = MIN((uint32_t)count, _cap - pos);
    memcpy(_ring + (size_t)pos * _ch, frames, (size_t)first * _ch * sizeof(float));
    if (first < (uint32_t)count)
        memcpy(_ring, frames + (size_t)first * _ch, (size_t)(count - first) * _ch * sizeof(float));
    uint32_t sw = atomic_load(&_segW);
    _segs[sw % SHEER_SEGS] = (SheerSeg){w, (uint32_t)count, media, mpf};
    atomic_store(&_segW, sw + 1);
    atomic_store(&_w, w + count);
}

@end
