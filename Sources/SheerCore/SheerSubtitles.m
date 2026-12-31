#import "SheerInternal.h"

@implementation SheerTrack
@end
@implementation SheerMediaInfo
@end
@implementation SheerSubtitleRun
@end
@implementation SheerPlaybackStats
@end

@implementation SheerSubtitleCue
- (void)dealloc {
    if (_image) CGImageRelease(_image);
}
- (void)setImage:(CGImageRef)image {
    if (image) CGImageRetain(image);
    if (_image) CGImageRelease(_image);
    _image = image;
}
@end

// ---------------------------------------------------------------- ASS styles

@interface SheerASSStyle : NSObject <NSCopying>
@property (nonatomic, copy) NSString *fontName;
@property (nonatomic) double fontSize;
@property (nonatomic) uint32_t primary, outlineColor, shadowColor;
@property (nonatomic) BOOL bold, italic, underline, strikeout;
@property (nonatomic) double outline, shadow;
@property (nonatomic) NSInteger alignment;
@property (nonatomic) double marginL, marginR, marginV;
@end

@implementation SheerASSStyle
- (instancetype)init {
    if ((self = [super init])) {
        _fontName = @"";
        _fontSize = 0;
        _primary = 0xFFFFFFFF; _outlineColor = 0xFF000000; _shadowColor = 0x80000000;
        _outline = -1; _shadow = -1;
        _alignment = 2;
        _marginL = _marginR = 10; _marginV = 10;
    }
    return self;
}
- (id)copyWithZone:(NSZone *)zone {
    SheerASSStyle *s = [SheerASSStyle new];
    s.fontName = _fontName; s.fontSize = _fontSize;
    s.primary = _primary; s.outlineColor = _outlineColor; s.shadowColor = _shadowColor;
    s.bold = _bold; s.italic = _italic; s.underline = _underline; s.strikeout = _strikeout;
    s.outline = _outline; s.shadow = _shadow; s.alignment = _alignment;
    s.marginL = _marginL; s.marginR = _marginR; s.marginV = _marginV;
    return s;
}
@end

/// ASS colours are &HAABBGGRR with AA = transparency. Returns 0xAARRGGBB with AA = opacity.
static uint32_t SheerParseASSColor(NSString *s, BOOL *ok) {
    NSString *t = [[s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
        stringByReplacingOccurrencesOfString:@"&" withString:@""];
    if (ok) *ok = t.length > 0;
    unsigned long long v = 0;
    if ([t hasPrefix:@"H"] || [t hasPrefix:@"h"]) {
        NSScanner *sc = [NSScanner scannerWithString:[t substringFromIndex:1]];
        if (![sc scanHexLongLong:&v] && ok) *ok = NO;
    } else {
        v = (unsigned long long)(uint32_t)t.longLongValue;
    }
    uint32_t a = (v >> 24) & 0xFF, b = (v >> 16) & 0xFF, g = (v >> 8) & 0xFF, r = v & 0xFF;
    return ((255 - a) << 24) | (r << 16) | (g << 8) | b;
}

static NSInteger SheerLegacyAlignment(NSInteger a) {
    NSInteger h = a & 3;            // 1 left, 2 centre, 3 right
    if (h == 0) h = 2;
    if (a & 4) return 6 + h;        // top
    if (a & 8) return 3 + h;        // middle
    return h;                       // bottom
}

static NSArray<NSString *> *SheerSplitFields(NSString *line, NSInteger maxFields) {
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger start = 0, len = line.length;
    while ((NSInteger)out.count < maxFields - 1) {
        NSRange r = [line rangeOfString:@"," options:0 range:NSMakeRange(start, len - start)];
        if (r.location == NSNotFound) break;
        [out addObject:[line substringWithRange:NSMakeRange(start, r.location - start)]];
        start = r.location + 1;
    }
    [out addObject:[line substringFromIndex:MIN(start, len)]];
    return out;
}

// ---------------------------------------------------------------- store

@implementation SheerSubtitleStore {
    NSMutableArray<SheerSubtitleCue *> *_cues;   // sorted by start
    NSMutableDictionary<NSString *, SheerASSStyle *> *_styles;
    NSMutableSet<NSNumber *> *_seen;
    CGSize _scriptSize;
    CGSize _videoSize;
    BOOL _styled;
    BOOL _bitmap;
    uint64_t _counter;
    uint64_t _generation;
}

- (instancetype)init {
    if ((self = [super init])) {
        _cues = [NSMutableArray array];
        _styles = [NSMutableDictionary dictionary];
        _seen = [NSMutableSet set];
        _scriptSize = CGSizeMake(384, 288);
    }
    return self;
}

- (uint64_t)generation {
    @synchronized (self) { return _generation; }
}

- (void)clear {
    @synchronized (self) {
        [_cues removeAllObjects];
        [_seen removeAllObjects];
        _generation++;
    }
}

- (void)configureWithCodecContext:(AVCodecContext *)ctx videoSize:(CGSize)videoSize {
    @synchronized (self) {
        _videoSize = videoSize;
        _styled = (ctx->codec_id == AV_CODEC_ID_ASS || ctx->codec_id == AV_CODEC_ID_SSA);
        const AVCodecDescriptor *d = avcodec_descriptor_get(ctx->codec_id);
        _bitmap = d && (d->props & AV_CODEC_PROP_BITMAP_SUB);
        if (_bitmap) {
            _scriptSize = (ctx->width > 0 && ctx->height > 0) ? CGSizeMake(ctx->width, ctx->height) : videoSize;
            return;
        }
        if (!ctx->subtitle_header || ctx->subtitle_header_size <= 0) return;
        NSString *header = [[NSString alloc] initWithBytes:ctx->subtitle_header
                                                    length:ctx->subtitle_header_size
                                                  encoding:NSUTF8StringEncoding];
        if (!header) return;
        double resX = 0, resY = 0;
        BOOL legacy = NO;
        NSArray<NSString *> *format = nil;
        for (NSString *raw in [header componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (line.length == 0) continue;
            if ([line hasPrefix:@"["]) {
                legacy = [line.lowercaseString isEqualToString:@"[v4 styles]"];
                format = nil;
                continue;
            }
            NSRange colon = [line rangeOfString:@":"];
            if (colon.location == NSNotFound) continue;
            NSString *key = [line substringToIndex:colon.location].lowercaseString;
            NSString *val = [[line substringFromIndex:colon.location + 1]
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if ([key isEqualToString:@"playresx"]) resX = val.doubleValue;
            else if ([key isEqualToString:@"playresy"]) resY = val.doubleValue;
            else if ([key isEqualToString:@"format"]) {
                NSMutableArray *f = [NSMutableArray array];
                for (NSString *p in [val componentsSeparatedByString:@","])
                    [f addObject:[p stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString];
                format = f;
            } else if ([key isEqualToString:@"style"] && format) {
                NSArray<NSString *> *v = SheerSplitFields(val, (NSInteger)format.count);
                SheerASSStyle *st = [SheerASSStyle new];
                NSString *name = @"Default";
                for (NSUInteger i = 0; i < format.count && i < v.count; i++) {
                    NSString *k = format[i];
                    NSString *x = [v[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                    if ([k isEqualToString:@"name"]) name = x;
                    else if ([k isEqualToString:@"fontname"]) st.fontName = x;
                    else if ([k isEqualToString:@"fontsize"]) st.fontSize = x.doubleValue;
                    else if ([k isEqualToString:@"primarycolour"]) st.primary = SheerParseASSColor(x, NULL);
                    else if ([k isEqualToString:@"outlinecolour"] || [k isEqualToString:@"tertiarycolour"])
                        st.outlineColor = SheerParseASSColor(x, NULL);
                    else if ([k isEqualToString:@"backcolour"]) st.shadowColor = SheerParseASSColor(x, NULL);
                    else if ([k isEqualToString:@"bold"]) st.bold = x.intValue != 0;
                    else if ([k isEqualToString:@"italic"]) st.italic = x.intValue != 0;
                    else if ([k isEqualToString:@"underline"]) st.underline = x.intValue != 0;
                    else if ([k isEqualToString:@"strikeout"]) st.strikeout = x.intValue != 0;
                    else if ([k isEqualToString:@"outline"]) st.outline = x.doubleValue;
                    else if ([k isEqualToString:@"shadow"]) st.shadow = x.doubleValue;
                    else if ([k isEqualToString:@"alignment"])
                        st.alignment = legacy ? SheerLegacyAlignment(x.integerValue) : MAX(1, MIN(9, x.integerValue));
                    else if ([k isEqualToString:@"marginl"]) st.marginL = x.doubleValue;
                    else if ([k isEqualToString:@"marginr"]) st.marginR = x.doubleValue;
                    else if ([k isEqualToString:@"marginv"]) st.marginV = x.doubleValue;
                }
                if ([name hasPrefix:@"*"]) name = [name substringFromIndex:1];
                _styles[name] = st;
            }
        }
        if (resX > 0 && resY > 0) _scriptSize = CGSizeMake(resX, resY);
        else if (resY > 0) _scriptSize = CGSizeMake(resY * 4.0 / 3.0, resY);
        else if (resX > 0) _scriptSize = CGSizeMake(resX, resX * 3.0 / 4.0);
    }
}

// Splits one override block ("\b1\pos(10,20)") into tags, keeping parentheses together.
static NSArray<NSString *> *SheerSplitTags(NSString *block) {
    NSMutableArray *tags = [NSMutableArray array];
    NSMutableString *cur = nil;
    int depth = 0;
    for (NSUInteger i = 0; i < block.length; i++) {
        unichar c = [block characterAtIndex:i];
        if (c == '(') depth++;
        else if (c == ')') depth = MAX(0, depth - 1);
        if (c == '\\' && depth == 0) {
            if (cur.length) [tags addObject:cur];
            cur = [NSMutableString string];
            continue;
        }
        [cur appendFormat:@"%C", c];
    }
    if (cur.length) [tags addObject:cur];
    return tags;
}

static NSArray<NSNumber *> *SheerParseArgs(NSString *tag) {
    NSRange o = [tag rangeOfString:@"("], c = [tag rangeOfString:@")" options:NSBackwardsSearch];
    if (o.location == NSNotFound) return @[];
    NSUInteger end = c.location == NSNotFound ? tag.length : c.location;
    if (end <= o.location + 1) return @[];
    NSString *inner = [tag substringWithRange:NSMakeRange(o.location + 1, end - o.location - 1)];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *p in [inner componentsSeparatedByString:@","]) [out addObject:@(p.doubleValue)];
    return out;
}

- (SheerSubtitleCue *)cueFromASSLine:(const char *)ass start:(double)start end:(double)end {
    NSString *line = [NSString stringWithUTF8String:ass];
    if (!line) return nil;
    // ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text
    NSArray<NSString *> *f = SheerSplitFields(line, 9);
    if (f.count < 9) return nil;
    NSString *styleName = f[2];
    if ([styleName hasPrefix:@"*"]) styleName = [styleName substringFromIndex:1];
    SheerASSStyle *base = _styles[styleName] ?: _styles[@"Default"] ?: [SheerASSStyle new];
    __block SheerASSStyle *cur = [base copy];
    NSString *text = f[8];

    SheerSubtitleCue *cue = [SheerSubtitleCue new];
    cue.start = start; cue.end = end;
    cue.layer = f[1].integerValue;
    cue.alignment = base.alignment;
    cue.marginL = f[4].doubleValue > 0 ? f[4].doubleValue : base.marginL;
    cue.marginR = f[5].doubleValue > 0 ? f[5].doubleValue : base.marginR;
    cue.marginV = f[6].doubleValue > 0 ? f[6].doubleValue : base.marginV;
    cue.scriptSize = _scriptSize;
    cue.styled = _styled;

    NSMutableArray<SheerSubtitleRun *> *runs = [NSMutableArray array];
    NSMutableString *buf = [NSMutableString string];
    __block BOOL colored = NO;
    BOOL drawing = NO;

    void (^flush)(void) = ^{
        if (buf.length == 0) return;
        SheerSubtitleRun *r = [SheerSubtitleRun new];
        r.text = [buf copy];
        r.fontName = cur.fontName.length ? cur.fontName : nil;
        r.fontSize = cur.fontSize;
        r.bold = cur.bold; r.italic = cur.italic; r.underline = cur.underline; r.strikeout = cur.strikeout;
        r.primaryColor = cur.primary; r.outlineColor = cur.outlineColor; r.shadowColor = cur.shadowColor;
        r.hasColor = colored || self->_styled;
        r.outline = cur.outline; r.shadow = cur.shadow;
        [runs addObject:r];
        [buf setString:@""];
    };

    NSUInteger i = 0, n = text.length;
    while (i < n) {
        unichar c = [text characterAtIndex:i];
        if (c == '{') {
            NSRange close = [text rangeOfString:@"}" options:0 range:NSMakeRange(i, n - i)];
            if (close.location != NSNotFound) {
                NSString *block = [text substringWithRange:NSMakeRange(i + 1, close.location - i - 1)];
                i = close.location + 1;
                if ([block rangeOfString:@"\\"].location == NSNotFound) continue;   // a comment
                flush();
                for (NSString *tag in SheerSplitTags(block)) {
                    NSString *t = [tag stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                    if (t.length == 0) continue;
                    #define ARG(prefix) [t substringFromIndex:(prefix)]
                    if ([t hasPrefix:@"pos"]) {
                        NSArray *a = SheerParseArgs(t);
                        if (a.count >= 2) { cue.hasPosition = YES; cue.position = CGPointMake([a[0] doubleValue], [a[1] doubleValue]); }
                    } else if ([t hasPrefix:@"move"]) {
                        NSArray *a = SheerParseArgs(t);
                        if (a.count >= 2) { cue.hasPosition = YES; cue.position = CGPointMake([a[0] doubleValue], [a[1] doubleValue]); }
                    } else if ([t hasPrefix:@"fade"] || [t hasPrefix:@"fad"]) {
                        NSArray *a = SheerParseArgs(t);
                        if (a.count == 2) { cue.fadeIn = [a[0] doubleValue] / 1000.0; cue.fadeOut = [a[1] doubleValue] / 1000.0; }
                    } else if ([t hasPrefix:@"an"]) {
                        NSInteger v = ARG(2).integerValue;
                        if (v >= 1 && v <= 9) cue.alignment = v;
                    } else if ([t hasPrefix:@"alpha"]) {
                        BOOL ok; uint32_t v = SheerParseASSColor(ARG(5), &ok);
                        // \alpha carries only the transparency byte, which lands in the red slot here.
                        if (ok) { uint32_t op = 255 - (v >> 16 & 0xFF);
                                  cur.primary = (cur.primary & 0x00FFFFFF) | (op << 24);
                                  cur.outlineColor = (cur.outlineColor & 0x00FFFFFF) | (op << 24); colored = YES; }
                    } else if ([t hasPrefix:@"1a"]) {
                        BOOL ok; uint32_t v = SheerParseASSColor(ARG(2), &ok);
                        if (ok) { cur.primary = (cur.primary & 0x00FFFFFF) | ((255 - (v >> 16 & 0xFF)) << 24); colored = YES; }
                    } else if ([t hasPrefix:@"3a"] || [t hasPrefix:@"4a"] || [t hasPrefix:@"2a"]) {
                    } else if ([t hasPrefix:@"1c"] || ([t hasPrefix:@"c"] && ![t hasPrefix:@"clip"])) {
                        BOOL ok; uint32_t v = SheerParseASSColor(ARG([t hasPrefix:@"1c"] ? 2 : 1), &ok);
                        if (ok) { cur.primary = (cur.primary & 0xFF000000) | (v & 0x00FFFFFF); colored = YES; }
                        else if (t.length <= 2) { cur.primary = base.primary; }
                    } else if ([t hasPrefix:@"3c"]) {
                        BOOL ok; uint32_t v = SheerParseASSColor(ARG(2), &ok);
                        if (ok) cur.outlineColor = (cur.outlineColor & 0xFF000000) | (v & 0x00FFFFFF);
                    } else if ([t hasPrefix:@"4c"]) {
                        BOOL ok; uint32_t v = SheerParseASSColor(ARG(2), &ok);
                        if (ok) cur.shadowColor = (cur.shadowColor & 0xFF000000) | (v & 0x00FFFFFF);
                    } else if ([t hasPrefix:@"2c"]) {
                    } else if ([t hasPrefix:@"bord"]) {
                        cur.outline = ARG(4).doubleValue;
                    } else if ([t hasPrefix:@"blur"] || [t hasPrefix:@"be"]) {
                    } else if ([t hasPrefix:@"shad"]) {
                        cur.shadow = ARG(4).doubleValue;
                    } else if ([t hasPrefix:@"fn"]) {
                        NSString *v = ARG(2);
                        cur.fontName = v.length ? v : base.fontName;
                    } else if ([t hasPrefix:@"fsc"] || [t hasPrefix:@"fsp"] || [t hasPrefix:@"fr"] ||
                               [t hasPrefix:@"fa"] || [t hasPrefix:@"fe"]) {
                    } else if ([t hasPrefix:@"fs"]) {
                        NSString *v = ARG(2);
                        double d = v.doubleValue;
                        if (v.length == 0) cur.fontSize = base.fontSize;
                        else if ([v hasPrefix:@"+"] || [v hasPrefix:@"-"]) cur.fontSize = cur.fontSize * (1 + d / 10.0);
                        else if (d > 0) cur.fontSize = d;
                    } else if ([t hasPrefix:@"b"] && t.length <= 4) {
                        NSInteger v = ARG(1).integerValue;
                        cur.bold = t.length == 1 ? base.bold : (v == 1 || v >= 600);
                    } else if ([t hasPrefix:@"i"] && t.length <= 2) {
                        cur.italic = t.length == 1 ? base.italic : ARG(1).integerValue != 0;
                    } else if ([t hasPrefix:@"u"] && t.length <= 2) {
                        cur.underline = t.length == 1 ? base.underline : ARG(1).integerValue != 0;
                    } else if ([t hasPrefix:@"s"] && t.length <= 2) {
                        cur.strikeout = t.length == 1 ? base.strikeout : ARG(1).integerValue != 0;
                    } else if ([t hasPrefix:@"p"] && t.length <= 3 && ![t hasPrefix:@"pb"]) {
                        drawing = ARG(1).integerValue > 0;
                    } else if ([t hasPrefix:@"r"]) {
                        NSString *v = ARG(1);
                        SheerASSStyle *s = v.length ? (self->_styles[v] ?: base) : base;
                        NSInteger keepAlign = cue.alignment;
                        cur = [s copy];
                        cue.alignment = keepAlign;
                    } else if ([t hasPrefix:@"a"] && t.length <= 3) {
                        NSInteger v = ARG(1).integerValue;
                        if (v > 0) cue.alignment = SheerLegacyAlignment(v);
                    }
                    #undef ARG
                }
                continue;
            }
        }
        if (c == '\\' && i + 1 < n) {
            unichar d = [text characterAtIndex:i + 1];
            if (d == 'N') { if (!drawing) [buf appendString:@"\n"]; i += 2; continue; }
            if (d == 'n') { if (!drawing) [buf appendString:@" "]; i += 2; continue; }
            if (d == 'h') { if (!drawing) [buf appendString:@"\u00A0"]; i += 2; continue; }
        }
        if (!drawing) [buf appendFormat:@"%C", c];
        i++;
    }
    flush();
    if (runs.count == 0) return nil;
    cue.runs = runs;
    cue.dedupeKey = ((uint64_t)llround(start * 1000.0) * 1000003ULL) ^ (uint64_t)line.hash;
    return cue;
}

- (SheerSubtitleCue *)cueFromBitmapRect:(const AVSubtitleRect *)r start:(double)start end:(double)end {
    if (r->w <= 0 || r->h <= 0 || !r->data[0] || !r->data[1]) return nil;
    size_t w = (size_t)r->w, h = (size_t)r->h;
    NSMutableData *px = [NSMutableData dataWithLength:w * h * 4];
    uint8_t *out = px.mutableBytes;
    const uint32_t *pal = (const uint32_t *)r->data[1];
    int nb = r->nb_colors > 0 ? r->nb_colors : 256;
    for (size_t y = 0; y < h; y++) {
        const uint8_t *src = r->data[0] + (ptrdiff_t)r->linesize[0] * y;
        uint8_t *d = out + y * w * 4;
        for (size_t x = 0; x < w; x++) {
            uint32_t c = src[x] < nb ? pal[src[x]] : 0;     // 0xAARRGGBB, straight alpha
            uint32_t a = c >> 24;
            d[4 * x + 0] = (uint8_t)(((c >> 16) & 0xFF) * a / 255);
            d[4 * x + 1] = (uint8_t)(((c >> 8) & 0xFF) * a / 255);
            d[4 * x + 2] = (uint8_t)((c & 0xFF) * a / 255);
            d[4 * x + 3] = (uint8_t)a;
        }
    }
    CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)px);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef img = CGImageCreate(w, h, 8, 32, w * 4, cs,
                                   kCGImageAlphaPremultipliedLast | kCGBitmapByteOrderDefault,
                                   prov, NULL, true, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(prov);
    if (!img) return nil;
    SheerSubtitleCue *cue = [SheerSubtitleCue new];
    cue.start = start; cue.end = end;
    cue.image = img;
    CGImageRelease(img);
    cue.imageRect = CGRectMake(r->x, r->y, r->w, r->h);
    cue.scriptSize = _scriptSize;
    cue.alignment = 2;
    cue.runs = @[];
    cue.dedupeKey = ((uint64_t)llround(start * 1000.0) * 1000003ULL) ^
                    ((uint64_t)r->x << 48 | (uint64_t)r->y << 32 | (uint64_t)r->w << 16 | (uint64_t)r->h);
    return cue;
}

- (void)addSubtitle:(AVSubtitle *)sub pts:(double)pts packetDuration:(double)packetDuration {
    double start = pts + sub->start_display_time / 1000.0;
    BOOL openEnded = (sub->end_display_time == 0 || sub->end_display_time == UINT32_MAX);
    double end;
    if (!openEnded) end = pts + sub->end_display_time / 1000.0;
    else if (packetDuration > 0 && !_bitmap) end = start + packetDuration;
    else end = INFINITY;

    @synchronized (self) {
        if (_bitmap) {
            // A new display set replaces whatever was still up.
            for (SheerSubtitleCue *c in _cues)
                if (isinf(c.end) && c.start < start) c.end = start;
            if (isinf(end)) end = start + 60.0 * 60.0;   // closed by the next set; bounded if none comes
        }
        for (unsigned i = 0; i < sub->num_rects; i++) {
            const AVSubtitleRect *r = sub->rects[i];
            SheerSubtitleCue *cue = nil;
            if (r->type == SUBTITLE_ASS && r->ass) {
                cue = [self cueFromASSLine:r->ass start:start end:isinf(end) ? start + 5 : end];
            } else if (r->type == SUBTITLE_TEXT && r->text) {
                NSString *t = [NSString stringWithUTF8String:r->text];
                if (t.length) {
                    SheerSubtitleRun *run = [SheerSubtitleRun new];
                    run.text = t; run.primaryColor = 0xFFFFFFFF; run.outline = -1; run.shadow = -1;
                    cue = [SheerSubtitleCue new];
                    cue.start = start; cue.end = isinf(end) ? start + 5 : end;
                    cue.alignment = 2; cue.scriptSize = _scriptSize; cue.runs = @[run];
                    cue.dedupeKey = ((uint64_t)llround(start * 1000.0) * 1000003ULL) ^ (uint64_t)t.hash;
                }
            } else if (r->type == SUBTITLE_BITMAP) {
                cue = [self cueFromBitmapRect:r start:start end:_bitmap ? INFINITY : end];
                if (cue && _bitmap && !openEnded) cue.end = end;
            }
            if (!cue) continue;
            NSNumber *key = @(cue.dedupeKey);
            if ([_seen containsObject:key]) continue;
            [_seen addObject:key];
            cue.serial = ++_counter;
            NSUInteger idx = [_cues indexOfObject:cue
                                    inSortedRange:NSMakeRange(0, _cues.count)
                                          options:NSBinarySearchingInsertionIndex | NSBinarySearchingLastEqual
                                  usingComparator:^NSComparisonResult(SheerSubtitleCue *a, SheerSubtitleCue *b) {
                return a.start < b.start ? NSOrderedAscending : (a.start > b.start ? NSOrderedDescending : NSOrderedSame);
            }];
            [_cues insertObject:cue atIndex:idx];
        }
        if (_bitmap && _cues.count > 400) {
            // Bitmap cues are large; keep the most recent ones.
            NSRange drop = NSMakeRange(0, _cues.count - 300);
            for (SheerSubtitleCue *c in [_cues subarrayWithRange:drop]) [_seen removeObject:@(c.dedupeKey)];
            [_cues removeObjectsInRange:drop];
        }
        _generation++;
    }
}

- (NSArray<SheerSubtitleCue *> *)cuesAtTime:(double)time {
    NSMutableArray *out = nil;
    @synchronized (self) {
        for (SheerSubtitleCue *c in _cues) {
            if (c.start > time) break;
            if (time < c.end) {
                if (!out) out = [NSMutableArray array];
                [out addObject:c];
            }
        }
    }
    if (!out) return @[];
    [out sortUsingComparator:^NSComparisonResult(SheerSubtitleCue *a, SheerSubtitleCue *b) {
        if (a.layer != b.layer) return a.layer < b.layer ? NSOrderedAscending : NSOrderedDescending;
        return a.serial < b.serial ? NSOrderedAscending : NSOrderedDescending;
    }];
    return out;
}

/// Subtitle files are often not UTF-8 (GBK, Big5, Shift-JIS…). Returns a UTF-8 copy when needed.
static NSURL *SheerUTF8CopyIfNeeded(NSURL *url) {
    NSString *ext = url.pathExtension.lowercaseString;
    if (![@[@"srt", @"ass", @"ssa", @"vtt", @"smi", @"sub", @"txt", @"lrc"] containsObject:ext]) return url;
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL];
    if (!data || data.length == 0 || data.length > 64 * 1024 * 1024) return url;
    const uint8_t *b = data.bytes;
    BOOL utf16 = data.length >= 2 && ((b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF));
    if (!utf16 && [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]) return url;
    NSString *converted = nil;
    if (utf16) {
        converted = [[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding];
    } else {
        NSArray *suggested = @[
            @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)),
            @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingBig5)),
            @(NSShiftJISStringEncoding),
            @(CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingEUC_KR)),
            @(NSWindowsCP1252StringEncoding),
        ];
        [NSString stringEncodingForData:data
                        encodingOptions:@{NSStringEncodingDetectionSuggestedEncodingsKey: suggested,
                                          NSStringEncodingDetectionUseOnlySuggestedEncodingsKey: @YES}
                        convertedString:&converted
                    usedLossyConversion:NULL];
    }
    if (!converted) return url;
    NSString *name = [NSString stringWithFormat:@"sheer-sub-%@.%@", NSUUID.UUID.UUIDString, ext];
    NSURL *tmp = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:name];
    if (![converted writeToURL:tmp atomically:YES encoding:NSUTF8StringEncoding error:NULL]) return url;
    return tmp;
}

+ (SheerSubtitleStore *)storeWithFileURL:(NSURL *)url videoSize:(CGSize)videoSize codec:(NSString **)outCodec {
    NSURL *readURL = SheerUTF8CopyIfNeeded(url);
    AVFormatContext *ic = NULL;
    SheerSubtitleStore *store = nil;
    AVCodecContext *ctx = NULL;
    AVPacket *pkt = NULL;
    if (avformat_open_input(&ic, readURL.path.fileSystemRepresentation, NULL, NULL) < 0) goto done;
    if (avformat_find_stream_info(ic, NULL) < 0) goto done;
    int idx = av_find_best_stream(ic, AVMEDIA_TYPE_SUBTITLE, -1, -1, NULL, 0);
    if (idx < 0) goto done;
    AVStream *st = ic->streams[idx];
    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) goto done;
    ctx = avcodec_alloc_context3(codec);
    avcodec_parameters_to_context(ctx, st->codecpar);
    ctx->pkt_timebase = st->time_base;
    if (avcodec_open2(ctx, codec, NULL) < 0) goto done;
    if (outCodec) *outCodec = @(avcodec_get_name(st->codecpar->codec_id));

    store = [SheerSubtitleStore new];
    [store configureWithCodecContext:ctx videoSize:videoSize];
    pkt = av_packet_alloc();
    double tb = av_q2d(st->time_base);
    while (av_read_frame(ic, pkt) >= 0) {
        if (pkt->stream_index == idx) {
            AVSubtitle sub;
            int got = 0;
            if (avcodec_decode_subtitle2(ctx, &sub, &got, pkt) >= 0 && got) {
                double pts = pkt->pts == AV_NOPTS_VALUE ? 0 : pkt->pts * tb;
                [store addSubtitle:&sub pts:pts packetDuration:pkt->duration > 0 ? pkt->duration * tb : 0];
                avsubtitle_free(&sub);
            }
        }
        av_packet_unref(pkt);
    }
done:
    if (pkt) av_packet_free(&pkt);
    if (ctx) avcodec_free_context(&ctx);
    if (ic) avformat_close_input(&ic);
    if (![readURL isEqual:url]) [NSFileManager.defaultManager removeItemAtURL:readURL error:NULL];
    return store;
}

@end
