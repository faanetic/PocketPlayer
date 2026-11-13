#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>

#define ACCENT [UIColor colorWithRed:1.0 green:0.42 blue:0.61 alpha:1.0]
#define WHITEA(a) [UIColor colorWithWhite:1.0 alpha:(a)]

static NSString *const kTrack = @"EngineTrack";
static NSString *const kPlay = @"EnginePlay";
static NSString *const kLib = @"EngineLib";
static NSString *const kTick = @"EngineTick";
static const CGFloat kBottomPad = 170;

#pragma mark - helpers

static BOOL IsAudioExt(NSString *e) {
    static NSSet *s; static dispatch_once_t o;
    dispatch_once(&o, ^{ s = [NSSet setWithObjects:@"mp3", @"m4a", @"aac", @"wav", @"aif", @"aiff", @"caf", @"mp4", nil]; });
    return [s containsObject:[e lowercaseString]];
}
static void Post(NSString *n) { [[NSNotificationCenter defaultCenter] postNotificationName:n object:nil]; }
static NSString *Fmt(NSTimeInterval t) {
    if (!isfinite(t) || t < 0) t = 0;
    NSInteger s = (NSInteger)t;
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(s / 60), (long)(s % 60)];
}
static NSString *DocsDir(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}
static UIImage *Downscale(UIImage *img, CGFloat maxDim) {
    CGSize s = img.size;
    CGFloat m = MAX(s.width, s.height);
    if (m <= maxDim || m <= 0) return img;
    CGFloat k = maxDim / m;
    CGSize ns = CGSizeMake(floor(s.width * k), floor(s.height * k));
    UIGraphicsBeginImageContextWithOptions(ns, YES, 1);
    [img drawInRect:CGRectMake(0, 0, ns.width, ns.height)];
    UIImage *o = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return o ?: img;
}
static UIColor *AvgColor(UIImage *img) {
    UIColor *def = [UIColor colorWithRed:0.17 green:0.09 blue:0.13 alpha:1];
    if (!img || !img.CGImage) return def;
    unsigned char px[4] = {0, 0, 0, 0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return def;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), img.CGImage);
    CGContextRelease(ctx);
    return [UIColor colorWithRed:px[0] / 255.0 * 0.72 green:px[1] / 255.0 * 0.72 blue:px[2] / 255.0 * 0.72 alpha:1];
}

#pragma mark - models

@interface Track : NSObject
@property (nonatomic, copy) NSString *path, *rel, *title, *artist, *ext;
@end
@implementation Track
@end

@interface Line : NSObject
@property (nonatomic) NSTimeInterval t;
@property (nonatomic, copy) NSString *text;
@end
@implementation Line
@end

#pragma mark - embedded lyrics (ID3v2.3 / 2.4)

static NSString *ID3Text(const uint8_t *b, NSUInteger len, uint8_t enc) {
    if (len == 0) return @"";
    NSStringEncoding e = NSISOLatin1StringEncoding;
    if (enc == 3) e = NSUTF8StringEncoding;
    else if (enc == 2) e = NSUTF16BigEndianStringEncoding;
    else if (enc == 1) {
        e = NSUTF16LittleEndianStringEncoding;
        if (len >= 2 && b[0] == 0xFE && b[1] == 0xFF) { e = NSUTF16BigEndianStringEncoding; b += 2; len -= 2; }
        else if (len >= 2 && b[0] == 0xFF && b[1] == 0xFE) { b += 2; len -= 2; }
    }
    NSString *s = [[NSString alloc] initWithBytes:b length:len encoding:e];
    return s ?: @"";
}

static NSUInteger ID3Term(const uint8_t *b, NSUInteger len, uint8_t enc, NSUInteger *tlen) {
    if (enc == 1 || enc == 2) {
        *tlen = 2;
        for (NSUInteger i = 0; i + 1 < len; i += 2) if (b[i] == 0 && b[i + 1] == 0) return i;
    } else {
        *tlen = 1;
        for (NSUInteger i = 0; i < len; i++) if (b[i] == 0) return i;
    }
    return len;
}

static NSUInteger ID3Synch(const uint8_t *b) { return ((b[0] & 0x7F) << 21) | ((b[1] & 0x7F) << 14) | ((b[2] & 0x7F) << 7) | (b[3] & 0x7F); }
static NSUInteger ID3Be32(const uint8_t *b) { return ((NSUInteger)b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3]; }

// Returns @{@"text": NSString, @"sylt": NSArray<Line *>} (keys only when found)
static NSDictionary *ReadEmbeddedLyrics(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    const uint8_t *b = data.bytes;
    NSUInteger n = data.length;
    NSMutableDictionary *out = [NSMutableDictionary new];
    if (n < 10 || b[0] != 'I' || b[1] != 'D' || b[2] != '3') return out;
    uint8_t ver = b[3];
    if (ver != 3 && ver != 4) return out;
    NSUInteger tagEnd = MIN(n, ID3Synch(b + 6) + 10);
    NSUInteger pos = 10;
    if (b[5] & 0x40) pos += (ver == 4) ? ID3Synch(b + pos) : ID3Be32(b + pos) + 4;
    NSString *best = nil;
    while (pos + 10 <= tagEnd) {
        char fid[5] = {(char)b[pos], (char)b[pos + 1], (char)b[pos + 2], (char)b[pos + 3], 0};
        if (fid[0] == 0) break;
        NSUInteger fs = (ver == 4) ? ID3Synch(b + pos + 4) : ID3Be32(b + pos + 4);
        uint16_t fl = (uint16_t)((b[pos + 8] << 8) | b[pos + 9]);
        NSUInteger d = pos + 10;
        if (fs == 0 || d + fs > tagEnd) break;
        const uint8_t *body = b + d;
        NSUInteger blen = fs;
        BOOL bad = NO;
        if (ver == 4) {
            if (fl & 0x0001) { if (blen < 4) bad = YES; else { body += 4; blen -= 4; } }
            if (fl & 0x000C) bad = YES;
        } else if (fl & 0x00C0) bad = YES;
        if (!bad && blen > 5) {
            if (!strcmp(fid, "USLT")) {
                uint8_t enc = body[0];
                NSUInteger tl, di = ID3Term(body + 4, blen - 4, enc, &tl);
                NSUInteger ts = 4 + di + tl;
                if (ts < blen) {
                    NSString *t = ID3Text(body + ts, blen - ts, enc);
                    if (t.length > best.length) best = t;
                }
            } else if (!strcmp(fid, "TXXX")) {
                uint8_t enc = body[0];
                NSUInteger tl, di = ID3Term(body + 1, blen - 1, enc, &tl);
                NSString *desc = [ID3Text(body + 1, di, enc) uppercaseString];
                if ([desc isEqualToString:@"USLT"] || [desc isEqualToString:@"LYRICS"] || [desc isEqualToString:@"UNSYNCEDLYRICS"] || [desc isEqualToString:@"UNSYNCED LYRICS"]) {
                    NSUInteger ts = 1 + di + tl;
                    if (ts < blen) {
                        NSString *t = ID3Text(body + ts, blen - ts, enc);
                        if (t.length > best.length) best = t;
                    }
                }
            } else if (!strcmp(fid, "SYLT") && !out[@"sylt"] && blen > 7) {
                uint8_t enc = body[0], tsf = body[4];
                NSUInteger tl, di = ID3Term(body + 6, blen - 6, enc, &tl);
                NSUInteger q = 6 + di + tl;
                NSMutableArray<Line *> *ls = [NSMutableArray new];
                while (q < blen && tsf == 2) {
                    NSUInteger tl2, ti = ID3Term(body + q, blen - q, enc, &tl2);
                    if (ti >= blen - q) break;
                    NSUInteger r = q + ti + tl2;
                    if (r + 4 > blen) break;
                    NSString *txt = [ID3Text(body + q, ti, enc) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (txt.length) {
                        Line *l = [Line new];
                        l.t = ID3Be32(body + r) / 1000.0;
                        l.text = txt;
                        [ls addObject:l];
                    }
                    q = r + 4;
                }
                if (ls.count) out[@"sylt"] = ls;
            }
        }
        pos = d + fs;
    }
    if (best.length) out[@"text"] = best;
    return out;
}

#pragma mark - lightweight tag + artwork reading (no AVFoundation for MP3)

// Walks ID3v2.3/2.4 frames of a (memory-mapped) file. Returns NO if the file has no usable tag.
static BOOL ID3Frames(NSData *data, BOOL (^cb)(const char *fid, const uint8_t *body, NSUInteger blen)) {
    const uint8_t *b = data.bytes;
    NSUInteger n = data.length;
    if (n < 10 || b[0] != 'I' || b[1] != 'D' || b[2] != '3') return NO;
    uint8_t ver = b[3];
    if (ver != 3 && ver != 4) return NO;
    if (b[5] & 0x80) return NO; // unsynchronised tag: leave to AVFoundation
    NSUInteger tagEnd = MIN(n, ID3Synch(b + 6) + 10);
    NSUInteger pos = 10;
    if (b[5] & 0x40) pos += (ver == 4) ? ID3Synch(b + pos) : ID3Be32(b + pos) + 4;
    while (pos + 10 <= tagEnd) {
        char fid[5] = {(char)b[pos], (char)b[pos + 1], (char)b[pos + 2], (char)b[pos + 3], 0};
        if (fid[0] == 0) break;
        NSUInteger fs = (ver == 4) ? ID3Synch(b + pos + 4) : ID3Be32(b + pos + 4);
        uint16_t fl = (uint16_t)((b[pos + 8] << 8) | b[pos + 9]);
        NSUInteger d = pos + 10;
        if (fs == 0 || d + fs > tagEnd) break;
        const uint8_t *body = b + d;
        NSUInteger blen = fs;
        BOOL bad = NO;
        if (ver == 4) {
            if (fl & 0x0001) { if (blen < 4) bad = YES; else { body += 4; blen -= 4; } }
            if (fl & 0x000E) bad = YES;
        } else if (fl & 0x00C0) bad = YES;
        if (!bad && blen > 1 && cb(fid, body, blen)) break;
        pos = d + fs;
    }
    return YES;
}

static NSString *ID3Clean(NSString *s) {
    NSMutableCharacterSet *cs = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
    [cs addCharactersInRange:NSMakeRange(0, 1)];
    s = [s stringByTrimmingCharactersInSet:cs];
    return [s stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"%C", (unichar)0] withString:@", "];
}

// Title + artist straight from the tag. Returns NO when the file is not an ID3v2.3/2.4 file.
static BOOL ReadID3Basic(NSString *path, NSString **title, NSString **artist) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    __block NSString *t = nil, *a = nil;
    BOOL ok = ID3Frames(data, ^BOOL(const char *fid, const uint8_t *body, NSUInteger blen) {
        if (!strcmp(fid, "TIT2") && !t) t = ID3Clean(ID3Text(body + 1, blen - 1, body[0]));
        else if (!strcmp(fid, "TPE1") && !a) a = ID3Clean(ID3Text(body + 1, blen - 1, body[0]));
        return t != nil && a != nil;
    });
    if (title) *title = t;
    if (artist) *artist = a;
    return ok;
}

// Decodes a small thumbnail without ever creating the full-size bitmap.
static UIImage *ThumbFromBytes(const void *bytes, NSUInteger len, CGFloat maxDim) {
    NSData *nd = [NSData dataWithBytesNoCopy:(void *)bytes length:len freeWhenDone:NO];
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)nd, NULL);
    if (!src) return nil;
    NSDictionary *opt = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                          (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                          (id)kCGImageSourceShouldCacheImmediately: @YES,
                          (id)kCGImageSourceThumbnailMaxPixelSize: @(maxDim)};
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opt);
    CFRelease(src);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

// 1 = found, 0 = tag read but no artwork, -1 = not an ID3v2.3/2.4 file (use AVFoundation)
static int ReadID3Art(NSString *path, CGFloat maxDim, UIImage **out) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    __block UIImage *img = nil;
    BOOL ok = ID3Frames(data, ^BOOL(const char *fid, const uint8_t *body, NSUInteger blen) {
        if (strcmp(fid, "APIC")) return NO;
        uint8_t enc = body[0];
        NSUInteger p = 1;
        while (p < blen && body[p] != 0) p++;   // mime type
        p += 2;                                  // terminator + picture type
        if (p >= blen) return NO;
        if (enc == 0 || enc == 3) { while (p < blen && body[p] != 0) p++; p++; }
        else { while (p + 1 < blen && !(body[p] == 0 && body[p + 1] == 0)) p += 2; p += 2; }
        if (p >= blen) return NO;
        img = ThumbFromBytes(body + p, blen - p, maxDim);
        return img != nil;
    });
    if (!ok) return -1;
    if (out) *out = img;
    return img ? 1 : 0;
}

#pragma mark - engine

@interface Engine : NSObject <AVAudioPlayerDelegate>
@property (nonatomic, strong) NSArray<Track *> *tracks;
@property (nonatomic) NSInteger idx;
@property (nonatomic, strong) AVAudioPlayer *player;
@property (nonatomic, strong) NSArray<Line *> *lines;
@property (nonatomic) NSInteger activeLine;
@property (nonatomic) BOOL lyricsSynced;
@property (nonatomic, strong) UIImage *coverImg;
@property (nonatomic) BOOL shuffleOn;
@property (nonatomic) NSInteger repeatMode, sleepMin;
+ (instancetype)shared;
- (Track *)current;
- (BOOL)isPlaying;
- (void)scanLibrary;
- (void)playIndex:(NSInteger)i autoplay:(BOOL)ap;
- (void)playTrack:(Track *)t;
- (void)togglePlay;
- (void)next;
- (void)prev;
- (void)seek:(NSTimeInterval)t;
- (void)deleteTrack:(Track *)t;
- (void)clearMetaCache;
- (void)artForPath:(NSString *)path maxDim:(CGFloat)d done:(void (^)(UIImage *))done;
- (NSArray<Track *> *)recentTracks;
- (NSArray<Track *> *)mostPlayed;
- (BOOL)isFav:(Track *)t;
- (void)toggleFav:(Track *)t;
- (void)cycleSleep;
@end

@implementation Engine {
    NSCache *artCache;
    NSMutableSet *noArt;
    NSMutableDictionary<NSString *, NSDictionary *> *meta;
    dispatch_queue_t artQ, metaQ;
    NSTimer *tick, *sleepTimer;
    BOOL recorded;
}

+ (instancetype)shared {
    static Engine *e; static dispatch_once_t o;
    dispatch_once(&o, ^{ e = [Engine new]; [e setup]; });
    return e;
}

- (void)setup {
    _tracks = @[]; _idx = -1; _activeLine = -1;
    artCache = [NSCache new]; artCache.countLimit = 150;
    noArt = [NSMutableSet new];
    meta = [NSMutableDictionary new];
    [self loadMetaCache];
    artQ = dispatch_queue_create("pp.art", DISPATCH_QUEUE_SERIAL);
    metaQ = dispatch_queue_create("pp.meta", DISPATCH_QUEUE_SERIAL);
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onInterrupt:) name:AVAudioSessionInterruptionNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(scanLibrary) name:UIApplicationDidBecomeActiveNotification object:nil];
    [self setupRemote];
    tick = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self selector:@selector(onTick) userInfo:nil repeats:YES];
}

- (Track *)current { return (_idx >= 0 && _idx < (NSInteger)_tracks.count) ? _tracks[_idx] : nil; }
- (BOOL)isPlaying { return _player.playing; }

#pragma mark library

- (void)scanLibrary {
    NSString *curRel = [self current].rel;
    NSString *docs = DocsDir();
    NSMutableArray<NSString *> *rels = [NSMutableArray new];
    NSDirectoryEnumerator *en = [[NSFileManager defaultManager] enumeratorAtPath:docs];
    for (NSString *rel in en) {
        if (IsAudioExt(rel.pathExtension)) [rels addObject:rel];
    }
    [rels sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSMutableArray<Track *> *nt = [NSMutableArray new];
    for (NSString *rel in rels) {
        Track *t = [Track new];
        t.rel = rel;
        t.path = [docs stringByAppendingPathComponent:rel];
        t.ext = rel.pathExtension;
        NSDictionary *m = meta[t.path];
        NSString *mt = m[@"title"], *ma = m[@"artist"];
        t.title = mt.length ? mt : [rel.lastPathComponent stringByDeletingPathExtension];
        t.artist = ma ?: @"";
        [nt addObject:t];
    }
    _tracks = nt;
    _idx = -1;
    for (NSInteger i = 0; i < (NSInteger)nt.count; i++) {
        if (curRel && [nt[i].rel isEqualToString:curRel]) { _idx = i; break; }
    }
    if (_idx < 0 && curRel) {
        _player.delegate = nil; [_player stop]; _player = nil;
        _coverImg = nil; _lines = nil;
    }
    if (_idx < 0 && !_player) {
        if (nt.count) {
            NSString *last = [[NSUserDefaults standardUserDefaults] stringForKey:@"last"];
            NSInteger i = 0;
            for (NSInteger k = 0; k < (NSInteger)nt.count; k++) if (last && [nt[k].rel isEqualToString:last]) { i = k; break; }
            [self playIndex:i autoplay:NO];
        } else {
            Post(kTrack); Post(kPlay);
            [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
        }
    }
    Post(kLib);
    [self loadMeta];
}

- (NSString *)metaCachePath {
    return [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"pp-meta.plist"];
}

- (void)loadMetaCache {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[self metaCachePath]];
    NSString *docs = DocsDir();
    for (NSString *rel in d) meta[[docs stringByAppendingPathComponent:rel]] = d[rel];
}

- (void)saveMetaCache {
    NSString *prefix = [DocsDir() stringByAppendingString:@"/"];
    NSMutableDictionary *o = [NSMutableDictionary new];
    for (NSString *p in meta) if ([p hasPrefix:prefix]) o[[p substringFromIndex:prefix.length]] = meta[p];
    [o writeToFile:[self metaCachePath] atomically:YES];
}

- (void)clearMetaCache {
    [meta removeAllObjects];
    [[NSFileManager defaultManager] removeItemAtPath:[self metaCachePath] error:nil];
}

- (void)loadMeta {
    NSMutableArray *todo = [NSMutableArray new];
    for (Track *t in _tracks) if (!meta[t.path]) [todo addObject:t.path];
    if (!todo.count) return;
    dispatch_async(metaQ, ^{
        NSMutableDictionary *batch = [NSMutableDictionary new];
        NSInteger n = 0;
        for (NSString *p in todo) {
            @autoreleasepool {
                NSString *ti = nil, *ar = nil;
                if (!ReadID3Basic(p, &ti, &ar)) {
                    // not an ID3v2.3/2.4 file (m4a, wav, ...): AVFoundation, one file at a time
                    AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:p] options:nil];
                    for (AVMetadataItem *m in a.commonMetadata) {
                        if ([m.commonKey isEqualToString:AVMetadataCommonKeyTitle]) ti = m.stringValue;
                        else if ([m.commonKey isEqualToString:AVMetadataCommonKeyArtist]) ar = m.stringValue;
                    }
                }
                batch[p] = @{@"title": ti ?: @"", @"artist": ar ?: @""};
            }
            n++;
            if (n % 25 == 0 || n == (NSInteger)todo.count) {
                NSDictionary *b = [batch copy];
                [batch removeAllObjects];
                dispatch_async(dispatch_get_main_queue(), ^{ [self mergeMeta:b]; });
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self saveMetaCache]; });
    });
}

- (void)mergeMeta:(NSDictionary *)b {
    for (NSString *p in b) meta[p] = b[p];
    for (Track *t in _tracks) {
        NSDictionary *m = b[t.path];
        if (!m) continue;
        if ([m[@"title"] length]) t.title = m[@"title"];
        if ([m[@"artist"] length]) t.artist = m[@"artist"];
    }
    Post(kLib);
    Post(kTrack);
}

- (void)deleteTrack:(Track *)t {
    if ([[self current].rel isEqualToString:t.rel]) { _player.delegate = nil; [_player stop]; _player = nil; _idx = -1; }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:t.path error:nil];
    NSString *l = [self lrcPathFor:t.path];
    if (l) [fm removeItemAtPath:l error:nil];
    [meta removeObjectForKey:t.path];
    [self scanLibrary];
}

#pragma mark art

- (void)artForPath:(NSString *)path maxDim:(CGFloat)d done:(void (^)(UIImage *))done {
    NSString *key = [NSString stringWithFormat:@"%@|%d", path, (int)d];
    UIImage *c = [artCache objectForKey:key];
    if (c) { done(c); return; }
    if ([noArt containsObject:path]) { done(nil); return; }
    dispatch_async(artQ, ^{
        UIImage *out = nil;
        @autoreleasepool {
            int st = ReadID3Art(path, d, &out);
            if (st < 0) {
                AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
                UIImage *img = nil;
                for (AVMetadataItem *m in a.commonMetadata) {
                    if ([m.commonKey isEqualToString:AVMetadataCommonKeyArtwork]) {
                        id v = m.value;
                        NSData *data = nil;
                        if ([v isKindOfClass:[NSData class]]) data = v;
                        else if ([v isKindOfClass:[NSDictionary class]]) data = v[@"data"];
                        else data = m.dataValue;
                        if (data) {
                            CGFloat dd = d;
                            img = ThumbFromBytes(data.bytes, data.length, dd);
                        }
                        break;
                    }
                }
                out = img;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (out) [self->artCache setObject:out forKey:key]; else [self->noArt addObject:path];
            done(out);
        });
    });
}

#pragma mark history

- (void)recordPlay:(Track *)t {
    if (!t || recorded) return;
    recorded = YES;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSMutableArray *r = [[d arrayForKey:@"recent"] mutableCopy] ?: [NSMutableArray new];
    [r removeObject:t.rel];
    [r insertObject:t.rel atIndex:0];
    while (r.count > 30) [r removeLastObject];
    NSMutableDictionary *pl = [[d dictionaryForKey:@"plays"] mutableCopy] ?: [NSMutableDictionary new];
    pl[t.rel] = @([pl[t.rel] integerValue] + 1);
    [d setObject:r forKey:@"recent"];
    [d setObject:pl forKey:@"plays"];
    [d setObject:t.rel forKey:@"last"];
    Post(kLib);
}

- (NSArray<Track *> *)recentTracks {
    NSMutableDictionary *by = [NSMutableDictionary new];
    for (Track *t in _tracks) by[t.rel] = t;
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *r in [[NSUserDefaults standardUserDefaults] arrayForKey:@"recent"]) if (by[r]) [out addObject:by[r]];
    return out;
}

- (NSArray<Track *> *)mostPlayed {
    NSDictionary *pl = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"plays"];
    NSMutableArray *out = [NSMutableArray new];
    for (Track *t in _tracks) if ([pl[t.rel] integerValue] > 0) [out addObject:t];
    [out sortUsingComparator:^NSComparisonResult(Track *a, Track *b) {
        NSInteger x = [pl[a.rel] integerValue], y = [pl[b.rel] integerValue];
        return x > y ? NSOrderedAscending : (x < y ? NSOrderedDescending : NSOrderedSame);
    }];
    if (out.count > 20) [out removeObjectsInRange:NSMakeRange(20, out.count - 20)];
    return out;
}

- (BOOL)isFav:(Track *)t { return t && [[[NSUserDefaults standardUserDefaults] arrayForKey:@"favs"] containsObject:t.rel]; }
- (void)toggleFav:(Track *)t {
    if (!t) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSMutableArray *f = [[d arrayForKey:@"favs"] mutableCopy] ?: [NSMutableArray new];
    if ([f containsObject:t.rel]) [f removeObject:t.rel]; else [f addObject:t.rel];
    [d setObject:f forKey:@"favs"];
    Post(kTrack);
}

#pragma mark playback

- (void)playTrack:(Track *)t {
    for (NSInteger i = 0; i < (NSInteger)_tracks.count; i++) {
        if ([_tracks[i].rel isEqualToString:t.rel]) { [self playIndex:i autoplay:YES]; return; }
    }
}

- (void)playIndex:(NSInteger)i autoplay:(BOOL)ap {
    if (i < 0 || i >= (NSInteger)_tracks.count) return;
    _player.delegate = nil;
    [_player stop];
    _idx = i;
    Track *t = _tracks[i];
    recorded = NO;
    _player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:t.path] error:nil];
    _coverImg = nil;
    [self loadLyrics:t];
    if (_player) {
        _player.delegate = self;
        [_player prepareToPlay];
        if (ap) { [_player play]; [self recordPlay:t]; }
    }
    Post(kTrack); Post(kPlay);
    [self updateNowPlaying];
    [self artForPath:t.path maxDim:900 done:^(UIImage *img) {
        if ([[self current].rel isEqualToString:t.rel]) {
            self->_coverImg = img;
            Post(kTrack);
            [self updateNowPlaying];
        }
    }];
}

- (void)togglePlay {
    if (!_player) return;
    if (_player.playing) [_player pause];
    else { [_player play]; [self recordPlay:[self current]]; }
    Post(kPlay);
    [self updateNowPlaying];
}

- (NSInteger)nextIndex {
    if (_shuffleOn && _tracks.count > 1) {
        NSInteger n;
        do { n = arc4random_uniform((uint32_t)_tracks.count); } while (n == _idx);
        return n;
    }
    return (_idx + 1) % MAX(1, (NSInteger)_tracks.count);
}

- (void)next { if (_tracks.count) [self playIndex:[self nextIndex] autoplay:YES]; }

- (void)prev {
    if (!_tracks.count) return;
    if (_player.currentTime > 3) { [self seek:0]; return; }
    [self playIndex:(_idx - 1 + (NSInteger)_tracks.count) % (NSInteger)_tracks.count autoplay:YES];
}

- (void)seek:(NSTimeInterval)t {
    _player.currentTime = t;
    [self updateNowPlaying];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)p successfully:(BOOL)flag {
    if (_repeatMode == 2) { p.currentTime = 0; [p play]; }
    else if (_repeatMode == 1 || _shuffleOn || _idx < (NSInteger)_tracks.count - 1) [self next];
    else { Post(kPlay); [self updateNowPlaying]; }
}

- (void)cycleSleep {
    NSInteger opts[] = {0, 15, 30, 60};
    int k = 0;
    for (int i = 0; i < 4; i++) if (opts[i] == _sleepMin) k = i;
    _sleepMin = opts[(k + 1) % 4];
    [sleepTimer invalidate]; sleepTimer = nil;
    if (_sleepMin) sleepTimer = [NSTimer scheduledTimerWithTimeInterval:_sleepMin * 60 target:self selector:@selector(sleepFire) userInfo:nil repeats:NO];
    Post(kPlay);
}

- (void)sleepFire {
    [_player pause];
    _sleepMin = 0;
    Post(kPlay);
    [self updateNowPlaying];
}

- (void)onInterrupt:(NSNotification *)n {
    NSUInteger type = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) { Post(kPlay); return; }
    NSUInteger o = [n.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
    if (o & AVAudioSessionInterruptionOptionShouldResume) {
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
        [_player play];
    }
    Post(kPlay);
}

- (void)onTick {
    if (!_player) return;
    NSInteger a = -1;
    NSTimeInterval t = _player.currentTime;
    if (_lyricsSynced) {
        for (NSInteger i = 0; i < (NSInteger)_lines.count; i++) {
            if (_lines[i].t <= t + 0.2) a = i; else break;
        }
    }
    _activeLine = a;
    Post(kTick);
}

#pragma mark lyrics

- (NSString *)lrcPathFor:(NSString *)path {
    NSString *b = [path stringByDeletingPathExtension];
    for (NSString *e in @[@"lrc", @"LRC", @"Lrc"]) {
        NSString *p = [b stringByAppendingPathExtension:e];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    }
    return nil;
}

- (NSArray<Line *> *)parseLRC:(NSString *)s {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\[(\\d+):(\\d+(?:\\.\\d+)?)\\]" options:0 error:nil];
    NSMutableArray<Line *> *out = [NSMutableArray new];
    [s enumerateLinesUsingBlock:^(NSString *ln, BOOL *stop) {
        NSArray *ms = [re matchesInString:ln options:0 range:NSMakeRange(0, ln.length)];
        if (!ms.count) return;
        NSString *txt = [[ln stringByReplacingOccurrencesOfString:@"\\[[^\\]]*\\]" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, ln.length)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!txt.length) return;
        for (NSTextCheckingResult *m in ms) {
            Line *l = [Line new];
            l.t = [[ln substringWithRange:[m rangeAtIndex:1]] doubleValue] * 60 + [[ln substringWithRange:[m rangeAtIndex:2]] doubleValue];
            l.text = txt;
            [out addObject:l];
        }
    }];
    [out sortUsingComparator:^NSComparisonResult(Line *a, Line *b) {
        return a.t < b.t ? NSOrderedAscending : (a.t > b.t ? NSOrderedDescending : NSOrderedSame);
    }];
    return out;
}

// Plain (unsynced) lyrics: drop [ti:]/[ar:]/[by:] header lines, keep paragraph breaks
- (NSArray<Line *> *)plainLines:(NSString *)s {
    NSRegularExpression *meta = [NSRegularExpression regularExpressionWithPattern:@"^\\[[A-Za-z]+:.*\\]$" options:0 error:nil];
    NSMutableArray<Line *> *out = [NSMutableArray new];
    __block BOOL lastBlank = YES;
    [s enumerateLinesUsingBlock:^(NSString *ln, BOOL *stop) {
        NSString *t = [ln stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length && [meta numberOfMatchesInString:t options:0 range:NSMakeRange(0, t.length)] > 0) return;
        if (!t.length) { if (lastBlank) return; lastBlank = YES; } else lastBlank = NO;
        Line *l = [Line new];
        l.t = -1;
        l.text = t;
        [out addObject:l];
    }];
    while (out.count && out.lastObject.text.length == 0) [out removeLastObject];
    return out;
}

- (void)loadLyrics:(Track *)t {
    _lines = nil; _activeLine = -1; _lyricsSynced = NO;
    NSString *text = nil;
    // 1) a .lrc file next to the song wins
    NSString *p = [self lrcPathFor:t.path];
    if (p) {
        NSStringEncoding enc;
        text = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (!text) text = [NSString stringWithContentsOfFile:p usedEncoding:&enc error:nil];
    }
    // 2) lyrics embedded in the file's ID3 tag (USLT / SYLT / TXXX)
    if (!text.length) {
        NSDictionary *emb = ReadEmbeddedLyrics(t.path);
        NSArray<Line *> *sylt = emb[@"sylt"];
        if (sylt.count) { _lines = sylt; _lyricsSynced = YES; return; }
        text = emb[@"text"];
    }
    // 3) whatever AVFoundation can find (m4a and others)
    if (!text.length) {
        AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:t.path] options:nil];
        text = a.lyrics;
    }
    if (!text.length) return;
    NSArray<Line *> *syn = [self parseLRC:text];
    if (syn.count >= 3) { _lines = syn; _lyricsSynced = YES; return; }
    NSArray<Line *> *plain = [self plainLines:text];
    if (plain.count) _lines = plain;
}

#pragma mark lock screen

- (void)setupRemote {
    MPRemoteCommandCenter *rc = [MPRemoteCommandCenter sharedCommandCenter];
    [rc.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        [self->_player play]; Post(kPlay); [self updateNowPlaying];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        [self->_player pause]; Post(kPlay); [self updateNowPlaying];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        [self togglePlay];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        [self next];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        [self prev];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [rc.changePlaybackPositionCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
        [self seek:((MPChangePlaybackPositionCommandEvent *)e).positionTime];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
}

- (void)updateNowPlaying {
    Track *t = [self current];
    if (!t || !_player) { [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil; return; }
    NSMutableDictionary *i = [NSMutableDictionary new];
    i[MPMediaItemPropertyTitle] = t.title;
    i[MPMediaItemPropertyArtist] = t.artist ?: @"";
    i[MPMediaItemPropertyPlaybackDuration] = @(_player.duration);
    i[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(_player.currentTime);
    i[MPNowPlayingInfoPropertyPlaybackRate] = @(_player.playing ? 1.0 : 0.0);
    UIImage *img = _coverImg;
    if (img) i[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc] initWithBoundsSize:img.size requestHandler:^UIImage *(CGSize s) { return img; }];
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = i;
}
@end

#pragma mark - icons

typedef NS_ENUM(NSInteger, IconType) {
    IconHome, IconSearch, IconLibrary, IconImport, IconRewind, IconForward,
    IconPause, IconPlay, IconHeart, IconHeartFill, IconChevUp, IconChevDown,
    IconChevRight, IconDice, IconLogo, IconDots,
    IconShuffle, IconMoon, IconRepeat, IconRepeatOne
};

@interface IconView : UIView
@property (nonatomic) IconType type;
@property (nonatomic, strong) UIColor *color;
@property (nonatomic) BOOL filled;
+ (instancetype)icon:(IconType)t;
@end

static void DrawNote(CGRect b) {
    CGFloat bw = MIN(b.size.width, b.size.height);
    CGFloat ox = b.origin.x + (b.size.width - bw) / 2, oy = b.origin.y + (b.size.height - bw) / 2;
#define NPX(u) (ox + (u) * bw)
#define NPY(v) (oy + (v) * bw)
    UIBezierPath *beam = [UIBezierPath bezierPath];
    [beam moveToPoint:CGPointMake(NPX(0.372), NPY(0.26))];
    [beam addLineToPoint:CGPointMake(NPX(0.962), NPY(0.10))];
    [beam addLineToPoint:CGPointMake(NPX(0.962), NPY(0.28))];
    [beam addLineToPoint:CGPointMake(NPX(0.372), NPY(0.44))];
    [beam closePath];
    [beam fill];
    CGFloat sw = 0.085 * bw;
    [[UIBezierPath bezierPathWithRect:CGRectMake(NPX(0.415) - sw / 2, NPY(0.30), sw, 0.50 * bw)] fill];
    [[UIBezierPath bezierPathWithRect:CGRectMake(NPX(0.915) - sw / 2, NPY(0.14), sw, 0.54 * bw)] fill];
    CGFloat cxs[2] = {0.25, 0.75}, cys[2] = {0.80, 0.68};
    for (int i = 0; i < 2; i++) {
        UIBezierPath *hd = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-0.19 * bw, -0.14 * bw, 0.38 * bw, 0.28 * bw)];
        CGAffineTransform t = CGAffineTransformMakeTranslation(NPX(cxs[i]), NPY(cys[i]));
        t = CGAffineTransformRotate(t, -20.0 * M_PI / 180.0);
        [hd applyTransform:t];
        [hd fill];
    }
#undef NPX
#undef NPY
}

@implementation IconView
+ (instancetype)icon:(IconType)t {
    IconView *v = [IconView new];
    v.type = t;
    v.color = [UIColor whiteColor];
    v.backgroundColor = [UIColor clearColor];
    v.opaque = NO;
    v.userInteractionEnabled = NO;
    return v;
}
- (void)setType:(IconType)t { _type = t; [self setNeedsDisplay]; }
- (void)setColor:(UIColor *)c { _color = c; [self setNeedsDisplay]; }
- (void)setFilled:(BOOL)f { _filled = f; [self setNeedsDisplay]; }

- (void)drawRect:(CGRect)rect {
    CGRect b = CGRectInset(self.bounds, self.bounds.size.width * 0.1, self.bounds.size.height * 0.1);
    CGFloat x = b.origin.x, y = b.origin.y, w = b.size.width, h = b.size.height;
    [self.color setFill];
    [self.color setStroke];
    UIBezierPath *p = [UIBezierPath bezierPath];
    p.lineCapStyle = kCGLineCapRound;
    p.lineJoinStyle = kCGLineJoinRound;
    p.lineWidth = MAX(2.0, w * 0.09);
    switch (self.type) {
        case IconHome: {
            [p moveToPoint:CGPointMake(x + w / 2, y)];
            [p addLineToPoint:CGPointMake(x + w, y + h * 0.45)];
            [p addLineToPoint:CGPointMake(x + w * 0.85, y + h * 0.45)];
            [p addLineToPoint:CGPointMake(x + w * 0.85, y + h)];
            [p addLineToPoint:CGPointMake(x + w * 0.15, y + h)];
            [p addLineToPoint:CGPointMake(x + w * 0.15, y + h * 0.45)];
            [p addLineToPoint:CGPointMake(x, y + h * 0.45)];
            [p closePath];
            if (self.filled) [p fill];
            [p stroke];
            if (!self.filled) {
                // door of the outlined house
                UIBezierPath *door = [UIBezierPath bezierPath];
                door.lineWidth = p.lineWidth; door.lineCapStyle = kCGLineCapRound; door.lineJoinStyle = kCGLineJoinRound;
                [door moveToPoint:CGPointMake(x + w * 0.4, y + h)];
                [door addLineToPoint:CGPointMake(x + w * 0.4, y + h * 0.7)];
                [door addLineToPoint:CGPointMake(x + w * 0.6, y + h * 0.7)];
                [door addLineToPoint:CGPointMake(x + w * 0.6, y + h)];
                [door stroke];
            }
            break;
        }
        case IconSearch: {
            UIBezierPath *c = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(x, y, w * 0.72, h * 0.72)];
            c.lineWidth = p.lineWidth;
            if (self.filled) [c fill];
            [c stroke];
            [p moveToPoint:CGPointMake(x + w * 0.64, y + h * 0.64)];
            [p addLineToPoint:CGPointMake(x + w, y + h)];
            [p stroke];
            break;
        }
        case IconLibrary: {
            CGContextRef c = UIGraphicsGetCurrentContext();
            CGRect sq = CGRectMake(x + w * 0.2, y + h * 0.04, w * 0.8, h * 0.92);
            UIBezierPath *r = [UIBezierPath bezierPathWithRoundedRect:sq cornerRadius:w * 0.2];
            r.lineWidth = p.lineWidth;
            [p moveToPoint:CGPointMake(x + w * 0.04, y + h * 0.2)];
            [p addLineToPoint:CGPointMake(x + w * 0.04, y + h * 0.8)];
            [p stroke];
            if (self.filled) [r fill]; else [r stroke];
            CGContextSaveGState(c);
            if (self.filled) CGContextSetBlendMode(c, kCGBlendModeClear);
            CGFloat nx = CGRectGetMidX(sq), ny = CGRectGetMidY(sq);
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(nx - w * 0.17, ny + h * 0.04, w * 0.21, h * 0.17)] fill];
            UIBezierPath *st = [UIBezierPath bezierPath];
            st.lineWidth = p.lineWidth * 0.9; st.lineCapStyle = kCGLineCapRound; st.lineJoinStyle = kCGLineJoinRound;
            [st moveToPoint:CGPointMake(nx + w * 0.03, ny + h * 0.12)];
            [st addLineToPoint:CGPointMake(nx + w * 0.03, ny - h * 0.2)];
            [st addLineToPoint:CGPointMake(nx + w * 0.19, ny - h * 0.13)];
            [st stroke];
            CGContextRestoreGState(c);
            break;
        }
        case IconImport: {
            [p moveToPoint:CGPointMake(x + w / 2, y)];
            [p addLineToPoint:CGPointMake(x + w / 2, y + h * 0.62)];
            [p moveToPoint:CGPointMake(x + w * 0.25, y + h * 0.4)];
            [p addLineToPoint:CGPointMake(x + w / 2, y + h * 0.65)];
            [p addLineToPoint:CGPointMake(x + w * 0.75, y + h * 0.4)];
            [p stroke];
            if (self.filled) {
                [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x, y + h * 0.7, w, h * 0.3) cornerRadius:w * 0.12] fill];
            } else {
                UIBezierPath *tray = [UIBezierPath bezierPath];
                tray.lineWidth = p.lineWidth; tray.lineCapStyle = kCGLineCapRound; tray.lineJoinStyle = kCGLineJoinRound;
                [tray moveToPoint:CGPointMake(x, y + h * 0.62)];
                [tray addLineToPoint:CGPointMake(x, y + h)];
                [tray addLineToPoint:CGPointMake(x + w, y + h)];
                [tray addLineToPoint:CGPointMake(x + w, y + h * 0.62)];
                [tray stroke];
            }
            break;
        }
        case IconRewind: {
            [p moveToPoint:CGPointMake(x + w * 0.5, y)];
            [p addLineToPoint:CGPointMake(x + w * 0.5, y + h)];
            [p addLineToPoint:CGPointMake(x, y + h / 2)];
            [p closePath];
            [p moveToPoint:CGPointMake(x + w, y)];
            [p addLineToPoint:CGPointMake(x + w, y + h)];
            [p addLineToPoint:CGPointMake(x + w * 0.5, y + h / 2)];
            [p closePath];
            p.lineWidth = w * 0.12;
            [p fill]; [p stroke];
            break;
        }
        case IconForward: {
            [p moveToPoint:CGPointMake(x + w * 0.5, y)];
            [p addLineToPoint:CGPointMake(x + w * 0.5, y + h)];
            [p addLineToPoint:CGPointMake(x + w, y + h / 2)];
            [p closePath];
            [p moveToPoint:CGPointMake(x, y)];
            [p addLineToPoint:CGPointMake(x, y + h)];
            [p addLineToPoint:CGPointMake(x + w * 0.5, y + h / 2)];
            [p closePath];
            p.lineWidth = w * 0.12;
            [p fill]; [p stroke];
            break;
        }
        case IconPause: {
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x + w * 0.12, y, w * 0.28, h) cornerRadius:w * 0.12] fill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x + w * 0.6, y, w * 0.28, h) cornerRadius:w * 0.12] fill];
            break;
        }
        case IconPlay: {
            [p moveToPoint:CGPointMake(x + w * 0.15, y)];
            [p addLineToPoint:CGPointMake(x + w, y + h / 2)];
            [p addLineToPoint:CGPointMake(x + w * 0.15, y + h)];
            [p closePath];
            p.lineWidth = w * 0.14;
            [p fill]; [p stroke];
            break;
        }
        case IconHeart:
        case IconHeartFill: {
            [p moveToPoint:CGPointMake(x + w / 2, y + h)];
            [p addCurveToPoint:CGPointMake(x, y + h * 0.3) controlPoint1:CGPointMake(x + w * 0.3, y + h * 0.85) controlPoint2:CGPointMake(x, y + h * 0.6)];
            [p addArcWithCenter:CGPointMake(x + w * 0.25, y + h * 0.3) radius:w * 0.25 startAngle:M_PI endAngle:0 clockwise:YES];
            [p addArcWithCenter:CGPointMake(x + w * 0.75, y + h * 0.3) radius:w * 0.25 startAngle:M_PI endAngle:0 clockwise:YES];
            [p addCurveToPoint:CGPointMake(x + w / 2, y + h) controlPoint1:CGPointMake(x + w, y + h * 0.6) controlPoint2:CGPointMake(x + w * 0.7, y + h * 0.85)];
            [p closePath];
            if (self.type == IconHeartFill) [p fill];
            [p stroke];
            break;
        }
        case IconChevUp: {
            [p moveToPoint:CGPointMake(x + w * 0.1, y + h * 0.65)];
            [p addLineToPoint:CGPointMake(x + w / 2, y + h * 0.3)];
            [p addLineToPoint:CGPointMake(x + w * 0.9, y + h * 0.65)];
            [p stroke];
            break;
        }
        case IconChevDown: {
            [p moveToPoint:CGPointMake(x + w * 0.1, y + h * 0.35)];
            [p addLineToPoint:CGPointMake(x + w / 2, y + h * 0.7)];
            [p addLineToPoint:CGPointMake(x + w * 0.9, y + h * 0.35)];
            [p stroke];
            break;
        }
        case IconChevRight: {
            [p moveToPoint:CGPointMake(x + w * 0.3, y + h * 0.1)];
            [p addLineToPoint:CGPointMake(x + w * 0.7, y + h / 2)];
            [p addLineToPoint:CGPointMake(x + w * 0.3, y + h * 0.9)];
            [p stroke];
            break;
        }
        case IconDots: {
            CGFloat r = w * 0.09;
            for (int i = 0; i < 3; i++) {
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(x + w * (0.15 + 0.35 * i) - r, y + h / 2 - r, r * 2, r * 2)] fill];
            }
            break;
        }
        case IconDice: {
            [[UIBezierPath bezierPathWithRoundedRect:b cornerRadius:w * 0.3] fill];
            [[UIColor colorWithWhite:0.25 alpha:1] setFill];
            CGFloat r = w * 0.075;
            CGFloat px[4] = {0.3, 0.7, 0.3, 0.7}, py[4] = {0.3, 0.3, 0.7, 0.7};
            for (int i = 0; i < 4; i++) {
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(x + w * px[i] - r, y + h * py[i] - r, r * 2, r * 2)] fill];
            }
            break;
        }
        case IconLogo: {
            DrawNote(b);
            break;
        }
        case IconShuffle: {
            [p moveToPoint:CGPointMake(x, y + h * 0.72)];
            [p addLineToPoint:CGPointMake(x + w * 0.25, y + h * 0.72)];
            [p addCurveToPoint:CGPointMake(x + w * 0.7, y + h * 0.28) controlPoint1:CGPointMake(x + w * 0.5, y + h * 0.72) controlPoint2:CGPointMake(x + w * 0.45, y + h * 0.28)];
            [p addLineToPoint:CGPointMake(x + w * 0.88, y + h * 0.28)];
            [p moveToPoint:CGPointMake(x + w * 0.74, y + h * 0.12)];
            [p addLineToPoint:CGPointMake(x + w * 0.92, y + h * 0.28)];
            [p addLineToPoint:CGPointMake(x + w * 0.74, y + h * 0.44)];
            [p moveToPoint:CGPointMake(x, y + h * 0.28)];
            [p addLineToPoint:CGPointMake(x + w * 0.25, y + h * 0.28)];
            [p addCurveToPoint:CGPointMake(x + w * 0.7, y + h * 0.72) controlPoint1:CGPointMake(x + w * 0.5, y + h * 0.28) controlPoint2:CGPointMake(x + w * 0.45, y + h * 0.72)];
            [p addLineToPoint:CGPointMake(x + w * 0.88, y + h * 0.72)];
            [p moveToPoint:CGPointMake(x + w * 0.74, y + h * 0.56)];
            [p addLineToPoint:CGPointMake(x + w * 0.92, y + h * 0.72)];
            [p addLineToPoint:CGPointMake(x + w * 0.74, y + h * 0.88)];
            [p stroke];
            break;
        }
        case IconMoon: {
            CGContextRef c = UIGraphicsGetCurrentContext();
            CGContextSaveGState(c);
            [[UIBezierPath bezierPathWithOvalInRect:b] fill];
            CGContextSetBlendMode(c, kCGBlendModeClear);
            CGFloat r = w * 0.4;
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(x + w * 0.36, y - h * 0.06, r * 2, r * 2)] fill];
            CGContextRestoreGState(c);
            break;
        }
        case IconRepeat:
        case IconRepeatOne: {
            [p moveToPoint:CGPointMake(x + w * 0.1, y + h * 0.52)];
            [p addLineToPoint:CGPointMake(x + w * 0.1, y + h * 0.4)];
            [p addQuadCurveToPoint:CGPointMake(x + w * 0.24, y + h * 0.26) controlPoint:CGPointMake(x + w * 0.1, y + h * 0.26)];
            [p addLineToPoint:CGPointMake(x + w * 0.82, y + h * 0.26)];
            [p moveToPoint:CGPointMake(x + w * 0.68, y + h * 0.1)];
            [p addLineToPoint:CGPointMake(x + w * 0.86, y + h * 0.26)];
            [p addLineToPoint:CGPointMake(x + w * 0.68, y + h * 0.42)];
            [p moveToPoint:CGPointMake(x + w * 0.9, y + h * 0.48)];
            [p addLineToPoint:CGPointMake(x + w * 0.9, y + h * 0.6)];
            [p addQuadCurveToPoint:CGPointMake(x + w * 0.76, y + h * 0.74) controlPoint:CGPointMake(x + w * 0.9, y + h * 0.74)];
            [p addLineToPoint:CGPointMake(x + w * 0.18, y + h * 0.74)];
            [p moveToPoint:CGPointMake(x + w * 0.32, y + h * 0.58)];
            [p addLineToPoint:CGPointMake(x + w * 0.14, y + h * 0.74)];
            [p addLineToPoint:CGPointMake(x + w * 0.32, y + h * 0.9)];
            [p stroke];
            if (self.type == IconRepeatOne) {
                NSDictionary *at = @{NSFontAttributeName: [UIFont boldSystemFontOfSize:h * 0.36], NSForegroundColorAttributeName: self.color};
                CGSize sz = [@"1" sizeWithAttributes:at];
                [@"1" drawAtPoint:CGPointMake(x + (w - sz.width) / 2, y + h * 0.5 - sz.height / 2) withAttributes:at];
            }
            break;
        }
    }
}
@end

#define ICON_TAG 777
static UIButton *IconBtn(UIView *parent, IconType t, id target, SEL sel) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    IconView *ic = [IconView icon:t];
    ic.tag = ICON_TAG;
    [b addSubview:ic];
    [b addTarget:target action:sel forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:b];
    return b;
}
static void PlaceBtn(UIButton *b, CGRect f, CGFloat inset) {
    b.frame = f;
    CGFloat side = MAX(4, MIN(f.size.width, f.size.height) - 2 * inset);
    [b viewWithTag:ICON_TAG].frame = CGRectMake((f.size.width - side) / 2, (f.size.height - side) / 2, side, side);
}
static void TintBtn(UIButton *b, UIColor *c) { ((IconView *)[b viewWithTag:ICON_TAG]).color = c; }
static void SetIcon(UIButton *b, IconType t) { ((IconView *)[b viewWithTag:ICON_TAG]).type = t; }

#pragma mark - forward

@class RootVC;
static __weak RootVC *gRoot;
@interface RootVC : UIViewController
- (void)showPlayer;
@end

#pragma mark - tab bar

@interface TabBarView : UIView
@property (nonatomic, copy) void (^onSelect)(NSInteger);
@property (nonatomic) NSInteger selected;
@end

@implementation TabBarView {
    UIVisualEffectView *blur;
    UIView *pill;
    NSMutableArray<IconView *> *icons;
    NSMutableArray<UIButton *> *btns;
}
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    self.layer.cornerRadius = 32;
    self.clipsToBounds = YES;
    blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    [self addSubview:blur];
    pill = [UIView new];
    pill.backgroundColor = WHITEA(0.16);
    [self addSubview:pill];
    icons = [NSMutableArray new]; btns = [NSMutableArray new];
    IconType ts[] = {IconHome, IconSearch, IconLibrary, IconImport};
    for (int i = 0; i < 4; i++) {
        IconView *ic = [IconView icon:ts[i]];
        [self addSubview:ic];
        [icons addObject:ic];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = i;
        [b addTarget:self action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:b];
        [btns addObject:b];
    }
    [self refreshIcons:NO];
    return self;
}
// active tab: filled + white, inactive tabs: outline + grey
- (void)refreshIcons:(BOOL)animated {
    for (NSInteger i = 0; i < (NSInteger)icons.count; i++) {
        IconView *ic = icons[i];
        BOOL on = (i == _selected);
        void (^apply)(void) = ^{ ic.filled = on; ic.color = on ? [UIColor whiteColor] : WHITEA(0.62); };
        if (animated) [UIView transitionWithView:ic duration:0.2 options:UIViewAnimationOptionTransitionCrossDissolve animations:apply completion:nil];
        else apply();
    }
}
- (void)placePill {
    CGFloat sw = (self.bounds.size.width - 16) / 4;
    pill.frame = CGRectMake(8 + _selected * sw + 4, 8, sw - 8, self.bounds.size.height - 16);
    pill.layer.cornerRadius = pill.frame.size.height / 2;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    blur.frame = self.bounds;
    CGFloat sw = (self.bounds.size.width - 16) / 4, H = self.bounds.size.height;
    for (int i = 0; i < 4; i++) {
        CGFloat x = 8 + i * sw;
        btns[i].frame = CGRectMake(x, 0, sw, H);
        icons[i].frame = CGRectMake(x + (sw - 30) / 2, (H - 30) / 2, 30, 30);
    }
    [self placePill];
}
- (void)setSelected:(NSInteger)s {
    _selected = s;
    [self refreshIcons:YES];
    [UIView animateWithDuration:0.25 animations:^{ [self placePill]; }];
}
- (void)tap:(UIButton *)b {
    self.selected = b.tag;
    if (self.onSelect) self.onSelect(b.tag);
}
@end

#pragma mark - mini player

@interface MiniPlayer : UIView
@end

@implementation MiniPlayer {
    UIVisualEffectView *blur;
    UIImageView *thumb;
    UILabel *titleL, *artistL;
    UIButton *playB, *nextB;
}
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    self.layer.cornerRadius = 22;
    self.clipsToBounds = YES;
    blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    [self addSubview:blur];
    thumb = [UIImageView new];
    thumb.contentMode = UIViewContentModeScaleAspectFill;
    thumb.clipsToBounds = YES;
    thumb.layer.cornerRadius = 10;
    thumb.backgroundColor = WHITEA(0.15);
    [self addSubview:thumb];
    titleL = [UILabel new]; titleL.font = [UIFont boldSystemFontOfSize:15]; titleL.textColor = [UIColor whiteColor];
    artistL = [UILabel new]; artistL.font = [UIFont systemFontOfSize:12]; artistL.textColor = WHITEA(0.6);
    [self addSubview:titleL]; [self addSubview:artistL];
    playB = IconBtn(self, IconPause, self, @selector(toggle));
    nextB = IconBtn(self, IconForward, self, @selector(skip));
    [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(open)]];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:kTrack object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:kPlay object:nil];
    return self;
}
- (void)toggle { [[Engine shared] togglePlay]; }
- (void)skip { [[Engine shared] next]; }
- (void)open { [gRoot showPlayer]; }
- (void)refresh {
    Engine *e = [Engine shared];
    Track *t = [e current];
    titleL.text = t.title;
    artistL.text = t.artist.length ? t.artist : @"Unknown artist";
    thumb.image = e.coverImg;
    SetIcon(playB, e.isPlaying ? IconPause : IconPlay);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    blur.frame = self.bounds;
    thumb.frame = CGRectMake(8, 8, H - 16, H - 16);
    titleL.frame = CGRectMake(H, 10, W - H - 118, 20);
    artistL.frame = CGRectMake(H, 30, W - H - 118, 16);
    PlaceBtn(playB, CGRectMake(W - 114, 0, 54, H), 13);
    PlaceBtn(nextB, CGRectMake(W - 60, 0, 54, H), 13);
}
@end

static BOOL SameTracks(NSArray<Track *> *a, NSArray<Track *> *b) {
    if (a.count != b.count) return NO;
    for (NSUInteger i = 0; i < a.count; i++) {
        if (![a[i].rel isEqualToString:b[i].rel] || ![a[i].title isEqualToString:b[i].title] || ![a[i].artist isEqualToString:b[i].artist]) return NO;
    }
    return YES;
}

#pragma mark - shelf (horizontal card list)

static const CGFloat kCard = 132;
static const CGFloat kShelfH = 214;
static const CGFloat kRankH = 228;

@interface CardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *img;
@property (nonatomic, strong) UILabel *t, *s, *ph;
@property (nonatomic, copy) NSString *rel;
@end
@implementation CardCell
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    _img = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, kCard, kCard)];
    _img.contentMode = UIViewContentModeScaleAspectFill;
    _img.clipsToBounds = YES;
    _img.layer.cornerRadius = 26;
    _img.backgroundColor = WHITEA(0.1);
    [self.contentView addSubview:_img];
    _ph = [[UILabel alloc] initWithFrame:_img.bounds];
    _ph.text = @"\u266A"; _ph.font = [UIFont systemFontOfSize:44]; _ph.textAlignment = NSTextAlignmentCenter; _ph.textColor = WHITEA(0.3);
    [_img addSubview:_ph];
    _t = [[UILabel alloc] initWithFrame:CGRectMake(2, kCard + 7, kCard - 4, 18)];
    _t.font = [UIFont boldSystemFontOfSize:14]; _t.textColor = [UIColor whiteColor];
    _s = [[UILabel alloc] initWithFrame:CGRectMake(2, kCard + 25, kCard - 4, 15)];
    _s.font = [UIFont systemFontOfSize:12]; _s.textColor = WHITEA(0.5);
    [self.contentView addSubview:_t]; [self.contentView addSubview:_s];
    return self;
}
@end

@interface ShelfView : UIView <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, copy) NSArray<Track *> *items;
@property (nonatomic, copy) void (^onTap)(Track *);
- (instancetype)initWithTitle:(NSString *)t;
@end

@implementation ShelfView {
    UILabel *head;
    IconView *chev;
    UICollectionView *cv;
}
- (instancetype)initWithTitle:(NSString *)t {
    self = [super initWithFrame:CGRectZero];
    head = [UILabel new];
    head.text = t; head.font = [UIFont boldSystemFontOfSize:19]; head.textColor = [UIColor whiteColor];
    [self addSubview:head];
    chev = [IconView icon:IconChevRight];
    chev.color = WHITEA(0.7);
    [self addSubview:chev];
    UICollectionViewFlowLayout *fl = [UICollectionViewFlowLayout new];
    fl.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    fl.itemSize = CGSizeMake(kCard, kCard + 42);
    fl.minimumLineSpacing = 14;
    fl.sectionInset = UIEdgeInsetsMake(0, 24, 0, 24);
    cv = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:fl];
    cv.backgroundColor = [UIColor clearColor];
    cv.showsHorizontalScrollIndicator = NO;
    cv.dataSource = self; cv.delegate = self;
    [cv registerClass:[CardCell class] forCellWithReuseIdentifier:@"c"];
    [self addSubview:cv];
    return self;
}
- (void)setItems:(NSArray<Track *> *)items { if (SameTracks(_items, items)) return; _items = [items copy]; [cv reloadData]; }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat hw = ceil([head.text sizeWithAttributes:@{NSFontAttributeName: head.font}].width);
    head.frame = CGRectMake(24, 0, hw + 2, 26);
    chev.frame = CGRectMake(24 + hw + 8, 5, 16, 16);
    cv.frame = CGRectMake(0, 38, self.bounds.size.width, kCard + 44);
}
- (NSInteger)collectionView:(UICollectionView *)c numberOfItemsInSection:(NSInteger)s { return _items.count; }
- (UICollectionViewCell *)collectionView:(UICollectionView *)c cellForItemAtIndexPath:(NSIndexPath *)ip {
    CardCell *cell = [c dequeueReusableCellWithReuseIdentifier:@"c" forIndexPath:ip];
    Track *tr = _items[ip.item];
    cell.t.text = tr.title;
    cell.s.text = tr.artist.length ? tr.artist : @"Unknown artist";
    cell.rel = tr.rel;
    cell.img.image = nil;
    cell.ph.hidden = NO;
    [[Engine shared] artForPath:tr.path maxDim:300 done:^(UIImage *i) {
        if ([cell.rel isEqualToString:tr.rel]) { cell.img.image = i; cell.ph.hidden = (i != nil); }
    }];
    return cell;
}
- (void)collectionView:(UICollectionView *)c didSelectItemAtIndexPath:(NSIndexPath *)ip {
    if (self.onTap) self.onTap(_items[ip.item]);
}
@end

#pragma mark - numbered list (Most Played)

@interface RankShelf : UIView
@property (nonatomic, copy) NSArray<Track *> *items;
@property (nonatomic, copy) void (^onTap)(Track *);
@property (nonatomic, copy) void (^onMore)(Track *);
- (instancetype)initWithTitle:(NSString *)t;
@end

@implementation RankShelf {
    UILabel *head;
    IconView *chev;
    UIScrollView *sc;
    CGFloat lastW;
}
- (instancetype)initWithTitle:(NSString *)t {
    self = [super initWithFrame:CGRectZero];
    head = [UILabel new];
    head.text = t; head.font = [UIFont boldSystemFontOfSize:19]; head.textColor = [UIColor whiteColor];
    [self addSubview:head];
    chev = [IconView icon:IconChevRight];
    chev.color = WHITEA(0.7);
    [self addSubview:chev];
    sc = [UIScrollView new];
    sc.pagingEnabled = YES;
    sc.clipsToBounds = NO;
    sc.showsHorizontalScrollIndicator = NO;
    [self addSubview:sc];
    return self;
}
- (void)setItems:(NSArray<Track *> *)items { if (SameTracks(_items, items)) return; _items = [items copy]; [self rebuild]; }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.bounds.size.width;
    CGFloat hw = ceil([head.text sizeWithAttributes:@{NSFontAttributeName: head.font}].width);
    head.frame = CGRectMake(24, 0, hw + 2, 26);
    chev.frame = CGRectMake(24 + hw + 8, 5, 16, 16);
    sc.frame = CGRectMake(0, 40, W - 36, 3 * 62);
    if (W != lastW) { lastW = W; [self rebuild]; }
}
- (void)rebuild {
    for (UIView *v in [sc.subviews copy]) [v removeFromSuperview];
    CGFloat colW = self.bounds.size.width - 36;
    if (colW < 120) return;
    NSInteger cols = (_items.count + 2) / 3;
    sc.contentSize = CGSizeMake(colW * MAX(cols, 1), 3 * 62);
    for (NSInteger i = 0; i < (NSInteger)_items.count; i++) {
        Track *t = _items[i];
        CGFloat x = (i / 3) * colW, y = (i % 3) * 62;
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.frame = CGRectMake(x, y, colW - 30, 62);
        row.tag = i;
        [row addTarget:self action:@selector(rowTap:) forControlEvents:UIControlEventTouchUpInside];
        [sc addSubview:row];
        UILabel *n = [[UILabel alloc] initWithFrame:CGRectMake(24, 0, 28, 62)];
        n.text = [NSString stringWithFormat:@"%ld", (long)(i + 1)];
        n.font = [UIFont systemFontOfSize:20 weight:UIFontWeightMedium];
        n.textColor = [UIColor whiteColor];
        n.userInteractionEnabled = NO;
        [row addSubview:n];
        UIImageView *th = [[UIImageView alloc] initWithFrame:CGRectMake(56, 8, 46, 46)];
        th.contentMode = UIViewContentModeScaleAspectFill;
        th.clipsToBounds = YES;
        th.layer.cornerRadius = 9;
        th.backgroundColor = WHITEA(0.12);
        th.userInteractionEnabled = NO;
        [row addSubview:th];
        [[Engine shared] artForPath:t.path maxDim:120 done:^(UIImage *img) { th.image = img; }];
        UILabel *tl = [[UILabel alloc] initWithFrame:CGRectMake(114, 12, colW - 114 - 56, 20)];
        tl.text = t.title; tl.font = [UIFont boldSystemFontOfSize:16]; tl.textColor = [UIColor whiteColor];
        tl.userInteractionEnabled = NO;
        [row addSubview:tl];
        UILabel *al = [[UILabel alloc] initWithFrame:CGRectMake(114, 33, colW - 114 - 56, 16)];
        al.text = t.artist.length ? t.artist : @"Unknown artist"; al.font = [UIFont systemFontOfSize:13]; al.textColor = WHITEA(0.5);
        al.userInteractionEnabled = NO;
        [row addSubview:al];
        UIButton *m = IconBtn(sc, IconDots, self, @selector(moreTap:));
        m.tag = i;
        m.backgroundColor = WHITEA(0.12);
        m.layer.cornerRadius = 17;
        PlaceBtn(m, CGRectMake(x + colW - 56, y + 13, 34, 34), 8);
    }
}
- (void)rowTap:(UIButton *)b { if (b.tag < (NSInteger)_items.count && self.onTap) self.onTap(_items[b.tag]); }
- (void)moreTap:(UIButton *)b { if (b.tag < (NSInteger)_items.count && self.onMore) self.onMore(_items[b.tag]); }
@end

#pragma mark - Home

@interface PassView : UIView
@end
@implementation PassView
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    return v == self ? nil : v;
}
@end

@interface HomeVC : UIViewController <UIScrollViewDelegate>
@end

@implementation HomeVC {
    UIScrollView *sv, *pager;
    UIView *heroBox, *contPage, *gachaPage, *fade, *dim;
    UIImageView *bgImg, *artV;
    UIVisualEffectView *bgBlur;
    CAGradientLayer *grad;
    UILabel *contL, *titleL, *emptyL, *artPh, *gSmall, *gTitle;
    UIButton *playBtn, *rollBtn;
    IconView *logo, *gIcon;
    UIPageControl *pc;
    NSArray<UIImageView *> *tiles;
    ShelfView *recentShelf;
    RankShelf *mostShelf;
    NSTimer *rollTimer;
    NSInteger rollN, lastCount;
    BOOL rolling;
    Track *pick;
    UIImage *lastCover;
}

- (UILabel *)label:(CGFloat)sz bold:(BOOL)b color:(UIColor *)c in:(UIView *)p {
    UILabel *l = [UILabel new];
    l.font = b ? [UIFont boldSystemFontOfSize:sz] : [UIFont systemFontOfSize:sz];
    l.textColor = c;
    [p addSubview:l];
    return l;
}

- (UIButton *)pill:(NSString *)t icon:(IconType)ic width:(CGFloat)w action:(SEL)a {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(0, 0, w, 38);
    b.backgroundColor = WHITEA(0.28);
    b.layer.cornerRadius = 19;
    [b setTitle:t forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    b.titleEdgeInsets = UIEdgeInsetsMake(0, 28, 0, 0);
    IconView *iv = [IconView icon:ic];
    iv.frame = CGRectMake(14, 9, 20, 20);
    [b addSubview:iv];
    [b addTarget:self action:a forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    lastCount = -1;

    sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    sv.showsVerticalScrollIndicator = NO;
    sv.delegate = self;
    [self.view addSubview:sv];

    heroBox = [UIView new];
    [sv addSubview:heroBox];
    bgImg = [UIImageView new];
    bgImg.contentMode = UIViewContentModeScaleAspectFill;
    bgImg.clipsToBounds = YES;
    bgImg.backgroundColor = [UIColor colorWithRed:0.14 green:0.1 blue:0.13 alpha:1];
    [heroBox addSubview:bgImg];
    bgBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    bgBlur.alpha = 0.55;
    [heroBox addSubview:bgBlur];
    dim = [UIView new]; dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
    [heroBox addSubview:dim];
    fade = [UIView new];
    fade.userInteractionEnabled = NO;
    grad = [CAGradientLayer layer];
    grad.colors = @[(id)[UIColor colorWithWhite:0 alpha:0].CGColor, (id)[UIColor blackColor].CGColor];
    [fade.layer addSublayer:grad];
    [heroBox addSubview:fade];

    pager = [UIScrollView new];
    pager.pagingEnabled = YES;
    pager.showsHorizontalScrollIndicator = NO;
    pager.bounces = NO;
    pager.directionalLockEnabled = YES;
    pager.delegate = self;
    [heroBox addSubview:pager];
    contPage = [PassView new]; gachaPage = [PassView new];
    [heroBox addSubview:contPage]; [heroBox addSubview:gachaPage];
    // swipe anywhere on the hero; the pages animate from the scroll progress
    [heroBox addGestureRecognizer:pager.panGestureRecognizer];

    // page 1: continue
    artV = [UIImageView new];
    artV.contentMode = UIViewContentModeScaleAspectFill;
    artV.clipsToBounds = YES;
    artV.layer.cornerRadius = 8;
    artV.backgroundColor = WHITEA(0.1);
    [contPage addSubview:artV];
    artPh = [UILabel new];
    artPh.text = @"\u266A"; artPh.font = [UIFont systemFontOfSize:64]; artPh.textAlignment = NSTextAlignmentCenter; artPh.textColor = WHITEA(0.3);
    [artV addSubview:artPh];
    contL = [self label:15 bold:YES color:WHITEA(0.6) in:contPage];
    contL.text = @"Continue";
    titleL = [self label:26 bold:YES color:[UIColor whiteColor] in:contPage];
    titleL.adjustsFontSizeToFitWidth = YES; titleL.minimumScaleFactor = 0.6;
    playBtn = [self pill:@"Play" icon:IconPlay width:104 action:@selector(playTap)];
    [contPage addSubview:playBtn];

    // page 2: random plays (gacha)
    NSMutableArray *ts = [NSMutableArray new];
    for (int i = 0; i < 3; i++) {
        UIImageView *t = [UIImageView new];
        t.contentMode = UIViewContentModeScaleAspectFill;
        t.clipsToBounds = YES;
        t.layer.cornerRadius = 28;
        t.backgroundColor = WHITEA(0.14);
        [gachaPage addSubview:t];
        [ts addObject:t];
    }
    tiles = ts;
    gIcon = [IconView icon:IconPlay];
    gIcon.color = [UIColor colorWithRed:0.97 green:0.52 blue:0.52 alpha:1];
    [gachaPage addSubview:gIcon];
    gSmall = [self label:15 bold:YES color:WHITEA(0.6) in:gachaPage];
    gSmall.text = @"Gacha here!";
    gTitle = [self label:26 bold:YES color:[UIColor whiteColor] in:gachaPage];
    gTitle.text = @"Random plays";
    rollBtn = [self pill:@"roll!!" icon:IconDice width:116 action:@selector(roll)];
    [gachaPage addSubview:rollBtn];

    pc = [UIPageControl new];
    pc.numberOfPages = 2;
    pc.pageIndicatorTintColor = WHITEA(0.3);
    pc.currentPageIndicatorTintColor = [UIColor whiteColor];
    pc.userInteractionEnabled = NO;
    [heroBox addSubview:pc];

    logo = [IconView icon:IconLogo];
    logo.color = [UIColor whiteColor];
    [self.view addSubview:logo];

    recentShelf = [[ShelfView alloc] initWithTitle:@"Recently Played"];
    mostShelf = [[RankShelf alloc] initWithTitle:@"Most Played"];
    recentShelf.onTap = ^(Track *t) { [[Engine shared] playTrack:t]; };
    mostShelf.onTap = ^(Track *t) { [[Engine shared] playTrack:t]; };
    __weak HomeVC *ws = self;
    mostShelf.onMore = ^(Track *t) { [ws more:t]; };
    [sv addSubview:recentShelf]; [sv addSubview:mostShelf];

    emptyL = [UILabel new];
    emptyL.numberOfLines = 0;
    emptyL.textAlignment = NSTextAlignmentCenter;
    emptyL.textColor = WHITEA(0.6);
    emptyL.font = [UIFont systemFontOfSize:17];
    emptyL.text = @"Your library is empty.\nOpen the Import tab to add songs.";
    [sv addSubview:emptyL];

    for (NSString *n in @[kTrack, kLib, kPlay])
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:n object:nil];
    [self refresh];
}

- (void)setTile:(UIImageView *)tile track:(Track *)t {
    NSInteger token = ++tile.tag;
    if (!t) { tile.image = nil; return; }
    [[Engine shared] artForPath:t.path maxDim:320 done:^(UIImage *i) {
        if (tile.tag == token) tile.image = i;
    }];
}

- (Track *)randomTrack:(Track *)avoid {
    NSArray<Track *> *all = [Engine shared].tracks;
    if (!all.count) return nil;
    if (all.count == 1) return all[0];
    Track *t;
    do { t = all[arc4random_uniform((uint32_t)all.count)]; } while (avoid && [t.rel isEqualToString:avoid.rel]);
    return t;
}

- (void)refresh {
    Engine *e = [Engine shared];
    Track *t = [e current];
    BOOL has = e.tracks.count > 0;
    pager.hidden = !has; pc.hidden = !has;
    contPage.hidden = !has; gachaPage.hidden = !has;
    emptyL.hidden = has;
    contL.text = e.isPlaying ? @"Now playing" : @"Continue";
    titleL.text = t ? (t.artist.length ? [NSString stringWithFormat:@"%@ - %@", t.title, t.artist] : t.title) : @"";
    UIImage *img = e.coverImg;
    artV.image = img;
    artPh.hidden = (img != nil);
    if (img != lastCover) {
        lastCover = img;
        UIImage *blurred = img ? Downscale(img, 24) : nil;
        [UIView transitionWithView:bgImg duration:0.4 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{ self->bgImg.image = blurred; } completion:nil];
    }
    if (!rolling) {
        if (lastCount != (NSInteger)e.tracks.count) {
            lastCount = e.tracks.count;
            [self setTile:tiles[0] track:[self randomTrack:nil]];
            [self setTile:tiles[2] track:[self randomTrack:nil]];
        }
        if (img) { tiles[1].image = img; tiles[1].tag++; }
        else [self setTile:tiles[1] track:t];
    }
    recentShelf.items = [e recentTracks];
    mostShelf.items = [e mostPlayed];
    [self.view setNeedsLayout];
}

- (void)playTap {
    Engine *e = [Engine shared];
    if (!e.isPlaying) [e togglePlay];
    [gRoot showPlayer];
}

- (void)roll {
    if (rolling || ![Engine shared].tracks.count) return;
    rolling = YES; rollN = 0;
    [rollBtn setTitle:@"rolling!!" forState:UIControlStateNormal];
    rollTimer = [NSTimer scheduledTimerWithTimeInterval:0.12 target:self selector:@selector(rollStep) userInfo:nil repeats:YES];
}

- (void)rollStep {
    rollN++;
    BOOL last = rollN >= 14;
    for (NSInteger i = 0; i < 3; i++) {
        UIImageView *tv = tiles[i];
        Track *t = [self randomTrack:nil];
        if (last && i == 1) { t = [self randomTrack:[Engine shared].current]; pick = t; }
        [self setTile:tv track:t];
        tv.transform = CGAffineTransformMakeScale(0.93, 0.93);
        [UIView animateWithDuration:0.11 animations:^{ tv.transform = CGAffineTransformIdentity; }];
    }
    if (last) {
        [rollTimer invalidate]; rollTimer = nil;
        Track *chosen = pick;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (chosen) [[Engine shared] playTrack:chosen];
            self->rolling = NO;
            [self->rollBtn setTitle:@"roll!!" forState:UIControlStateNormal];
            [self->pager setContentOffset:CGPointZero animated:YES];
        });
    }
}

- (void)more:(Track *)t {
    Engine *e = [Engine shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:t.title message:(t.artist.length ? t.artist : nil) preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:@"Play" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [e playTrack:t]; }]];
    [a addAction:[UIAlertAction actionWithTitle:([e isFav:t] ? @"Remove from favorites" : @"Add to favorites") style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [e toggleFav:t]; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (NSArray<UIView *> *)animViews {
    return @[artV, contL, titleL, playBtn, tiles[0], tiles[1], tiles[2], gIcon, gSmall, gTitle, rollBtn];
}

// p = 0: "Continue" page, p = 1: "Random plays" page. Everything moves with the finger.
- (void)applyProgress {
    CGFloat W = self.view.bounds.size.width;
    if (W <= 0) return;
    CGFloat p = MAX(0, MIN(1, pager.contentOffset.x / W));
    CGFloat q = 1 - p;
    CGFloat ca = MAX(0, 1 - p * 1.7);
    CGFloat ga = MAX(0, MIN(1, (p - 0.12) * 1.6));
    artV.alpha = ca; contL.alpha = ca; titleL.alpha = ca; playBtn.alpha = ca;
    CGFloat sc = 1 - 0.16 * p;
    artV.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(sc, sc), CGAffineTransformMakeTranslation(-p * W * 0.5, 0));
    contL.transform = CGAffineTransformMakeTranslation(-p * 50, 0);
    titleL.transform = CGAffineTransformMakeTranslation(-p * 85, 0);
    playBtn.transform = CGAffineTransformMakeTranslation(-p * 120, 0);

    CGFloat k[3] = {0.55, 0.8, 0.68};
    CGFloat dy[3] = {-80, 0, 80};
    for (int i = 0; i < 3; i++) {
        UIImageView *t = tiles[i];
        t.alpha = ga;
        t.transform = CGAffineTransformMakeTranslation(q * W * k[i], q * dy[i]);
    }
    CGFloat gs = 0.55 + 0.45 * p;
    gIcon.alpha = ga;
    gIcon.transform = CGAffineTransformMakeScale(gs, gs);
    gSmall.alpha = ga; gTitle.alpha = ga; rollBtn.alpha = ga;
    gSmall.transform = CGAffineTransformMakeTranslation(q * 55, 0);
    gTitle.transform = CGAffineTransformMakeTranslation(q * 85, 0);
    rollBtn.transform = CGAffineTransformMakeTranslation(q * 120, 0);

    playBtn.userInteractionEnabled = (p < 0.5);
    rollBtn.userInteractionEnabled = (p >= 0.5);
    pc.currentPage = (p >= 0.5) ? 1 : 0;
}

- (void)scrollViewDidScroll:(UIScrollView *)s {
    if (s == pager) { [self applyProgress]; return; }
    if (s == sv) {
        CGFloat heroH = self.view.bounds.size.height * 0.6;
        CGFloat k = MAX(0, s.contentOffset.y);
        heroBox.transform = CGAffineTransformMakeTranslation(0, k * 0.45);
        heroBox.alpha = MAX(0, 1 - k / (heroH * 0.85));
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat top = MAX(self.view.safeAreaInsets.top, 20);
    CGFloat heroH = H * 0.6;
    sv.frame = self.view.bounds;
    heroBox.transform = CGAffineTransformIdentity;
    for (UIView *v in [self animViews]) v.transform = CGAffineTransformIdentity;
    heroBox.frame = CGRectMake(0, 0, W, heroH);
    bgImg.frame = CGRectMake(0, -320, W, heroH + 320);
    bgBlur.frame = bgImg.frame;
    dim.frame = bgImg.frame;
    fade.frame = CGRectMake(0, heroH * 0.42, W, heroH * 0.58 + 1);
    grad.frame = fade.bounds;
    pager.frame = CGRectMake(0, 0, W, heroH);
    pager.contentSize = CGSizeMake(W * 2, heroH);
    contPage.frame = CGRectMake(0, 0, W, heroH);
    gachaPage.frame = CGRectMake(0, 0, W, heroH);
    pc.frame = CGRectMake(0, heroH - 14, W, 10);
    logo.frame = CGRectMake(24, top + 8, 34, 34);

    // shared text rows (bottom anchored)
    CGFloat by = heroH - 18 - 38;
    playBtn.frame = CGRectMake(24, by, 104, 38);
    rollBtn.frame = CGRectMake(24, by, 116, 38);
    titleL.frame = CGRectMake(24, by - 44, W - 48, 36);
    contL.frame = CGRectMake(24, by - 66, W - 48, 20);
    gTitle.frame = CGRectMake(24, by - 44, W * 0.6, 36);
    gSmall.frame = CGRectMake(24, by - 66, W - 48, 20);

    // continue page art
    CGFloat as = W * 0.48;
    artV.frame = CGRectMake((W - as) / 2, MAX(top + 52, H * 0.12), as, as);
    artPh.frame = artV.bounds;

    // gacha page collage
    CGFloat ts = W * 0.42, y0 = H * 0.12;
    tiles[0].frame = CGRectMake(W * 0.6, y0 - ts - 12, ts, ts);
    tiles[1].frame = CGRectMake(W * 0.5, y0, ts, ts);
    tiles[2].frame = CGRectMake(W * 0.56, y0 + ts + 12, ts, ts);
    gIcon.frame = CGRectMake(28, y0 + ts * 0.3, 64, 64);

    // shelves
    CGFloat y = heroH + 6;
    BOOL r = recentShelf.items.count > 0, m = mostShelf.items.count > 0;
    recentShelf.hidden = !r; mostShelf.hidden = !m;
    recentShelf.frame = CGRectMake(0, y, W, kShelfH);
    if (r) y += kShelfH + 14;
    mostShelf.frame = CGRectMake(0, y, W, kRankH);
    if (m) y += kRankH + 14;
    emptyL.frame = CGRectMake(24, heroH * 0.55, W - 48, 80);
    sv.contentSize = CGSizeMake(W, MAX(y + kBottomPad, H + 1));
    [self applyProgress];
    [self scrollViewDidScroll:sv];
}
@end

#pragma mark - Library / Search list

@interface TrackCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, copy) NSString *rel;
@end
@implementation TrackCell
- (instancetype)initWithStyle:(UITableViewCellStyle)s reuseIdentifier:(NSString *)r {
    self = [super initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:r];
    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    _thumb = [UIImageView new];
    _thumb.contentMode = UIViewContentModeScaleAspectFill;
    _thumb.clipsToBounds = YES;
    _thumb.layer.cornerRadius = 8;
    _thumb.backgroundColor = WHITEA(0.12);
    [self.contentView addSubview:_thumb];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _thumb.frame = CGRectMake(24, 7, 52, 52);
    self.textLabel.frame = CGRectMake(92, 10, self.contentView.bounds.size.width - 110, 22);
    self.detailTextLabel.frame = CGRectMake(92, 33, self.contentView.bounds.size.width - 110, 18);
}
@end

@interface ListVC : UIViewController <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
@property (nonatomic) BOOL searchMode;
@end

@implementation ListVC {
    UILabel *head, *sub;
    UITextField *field;
    UITableView *table;
    NSArray<Track *> *shown;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1];
    head = [UILabel new];
    head.text = self.searchMode ? @"Search" : @"Library";
    head.font = [UIFont boldSystemFontOfSize:34]; head.textColor = [UIColor whiteColor];
    [self.view addSubview:head];
    sub = [UILabel new];
    sub.font = [UIFont systemFontOfSize:14]; sub.textColor = WHITEA(0.55);
    [self.view addSubview:sub];
    if (self.searchMode) {
        field = [UITextField new];
        field.backgroundColor = WHITEA(0.12);
        field.layer.cornerRadius = 14;
        field.textColor = [UIColor whiteColor];
        field.font = [UIFont systemFontOfSize:17];
        field.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"Songs or artists" attributes:@{NSForegroundColorAttributeName: WHITEA(0.45)}];
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.returnKeyType = UIReturnKeySearch;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14, 10)];
        field.leftViewMode = UITextFieldViewModeAlways;
        field.delegate = self;
        [field addTarget:self action:@selector(refresh) forControlEvents:UIControlEventEditingChanged];
        [self.view addSubview:field];
    }
    table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    table.backgroundColor = [UIColor clearColor];
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.dataSource = self; table.delegate = self;
    table.rowHeight = 66;
    table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:table];
    for (NSString *n in @[kTrack, kLib, kPlay])
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:n object:nil];
    [self refresh];
}
- (BOOL)textFieldShouldReturn:(UITextField *)f { [f resignFirstResponder]; return YES; }
- (void)refresh {
    NSArray *all = [Engine shared].tracks;
    NSString *q = [field.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (self.searchMode) {
        if (q.length) {
            NSMutableArray *r = [NSMutableArray new];
            for (Track *t in all) {
                if ([t.title rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound ||
                    [t.artist rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) [r addObject:t];
            }
            shown = r;
            sub.text = [NSString stringWithFormat:@"%lu results", (unsigned long)r.count];
        } else { shown = @[]; sub.text = @"Type to search your songs"; }
    } else {
        shown = all;
        sub.text = [NSString stringWithFormat:@"%lu songs", (unsigned long)all.count];
    }
    [table reloadData];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat y = MAX(self.view.safeAreaInsets.top, 20) + 12;
    head.frame = CGRectMake(24, y, W - 48, 40); y += 42;
    sub.frame = CGRectMake(24, y, W - 48, 18); y += 26;
    if (field) { field.frame = CGRectMake(24, y, W - 48, 42); y += 52; }
    table.frame = CGRectMake(0, y, W, H - y);
    table.contentInset = UIEdgeInsetsMake(0, 0, kBottomPad, 0);
    table.scrollIndicatorInsets = table.contentInset;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return shown.count; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TrackCell *c = [tv dequeueReusableCellWithIdentifier:@"t"];
    if (!c) c = [[TrackCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"t"];
    Track *t = shown[ip.row];
    BOOL cur = [[[Engine shared] current].rel isEqualToString:t.rel];
    c.textLabel.text = t.title;
    c.textLabel.font = [UIFont systemFontOfSize:17 weight:cur ? UIFontWeightBold : UIFontWeightSemibold];
    c.textLabel.textColor = cur ? ACCENT : [UIColor whiteColor];
    c.detailTextLabel.text = t.artist.length ? t.artist : @"Unknown artist";
    c.detailTextLabel.textColor = WHITEA(0.55);
    c.rel = t.rel;
    c.thumb.image = nil;
    [[Engine shared] artForPath:t.path maxDim:120 done:^(UIImage *i) {
        if ([c.rel isEqualToString:t.rel]) c.thumb.image = i;
    }];
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [field resignFirstResponder];
    [[Engine shared] playTrack:shown[ip.row]];
}
- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip { return YES; }
- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)st forRowAtIndexPath:(NSIndexPath *)ip {
    if (st == UITableViewCellEditingStyleDelete) [[Engine shared] deleteTrack:shown[ip.row]];
}
@end

#pragma mark - Import

@interface ImportVC : UIViewController <UIDocumentPickerDelegate>
@end

@implementation ImportVC {
    UIScrollView *sv;
    UILabel *head, *statusL, *noteL;
    NSMutableArray<UIButton *> *cards;
    NSInteger mode; // 0 songs, 1 lyrics, 2 folder
}
- (UIButton *)cardTitle:(NSString *)t detail:(NSString *)d icon:(IconType)ic action:(SEL)a {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = WHITEA(0.09);
    b.layer.cornerRadius = 22;
    [b addTarget:self action:a forControlEvents:UIControlEventTouchUpInside];
    IconView *iv = [IconView icon:ic];
    iv.frame = CGRectMake(20, 28, 30, 30);
    [b addSubview:iv];
    UILabel *tl = [UILabel new];
    tl.text = t; tl.font = [UIFont boldSystemFontOfSize:19]; tl.textColor = [UIColor whiteColor];
    tl.frame = CGRectMake(68, 14, 240, 24); tl.tag = 1;
    UILabel *dl = [UILabel new];
    dl.text = d; dl.font = [UIFont systemFontOfSize:13]; dl.textColor = WHITEA(0.55); dl.numberOfLines = 2;
    dl.frame = CGRectMake(68, 38, 240, 36); dl.tag = 2;
    [b addSubview:tl]; [b addSubview:dl];
    [sv addSubview:b];
    [cards addObject:b];
    return b;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1];
    cards = [NSMutableArray new];
    sv = [UIScrollView new];
    sv.alwaysBounceVertical = YES;
    [self.view addSubview:sv];
    head = [UILabel new];
    head.text = @"Import"; head.font = [UIFont boldSystemFontOfSize:34]; head.textColor = [UIColor whiteColor];
    [sv addSubview:head];
    [self cardTitle:@"Import songs" detail:@"Pick audio files. To add a whole folder: open it, tap Select, then Select All." icon:IconImport action:@selector(pickSongs)];
    [self cardTitle:@"Import folder" detail:@"Choose a folder and import every song and lyric inside it (iOS 13 or later)." icon:IconLibrary action:@selector(pickFolder)];
    [self cardTitle:@"Import lyrics (.lrc)" detail:@"Lyrics match a song when the file names are the same." icon:IconSearch action:@selector(pickLyrics)];
    [self cardTitle:@"Rescan library" detail:@"Use after copying files into the app with Filza or Files." icon:IconHome action:@selector(rescan)];
    statusL = [UILabel new];
    statusL.font = [UIFont boldSystemFontOfSize:15]; statusL.textColor = ACCENT; statusL.numberOfLines = 0;
    [sv addSubview:statusL];
    noteL = [UILabel new];
    noteL.font = [UIFont systemFontOfSize:12]; noteL.textColor = WHITEA(0.45); noteL.numberOfLines = 0;
    noteL.text = [NSString stringWithFormat:@"Songs are stored inside the app, so they play offline. Jailbroken tip: copy files or whole folders with Filza into:\n%@\nSubfolders are scanned too.", DocsDir()];
    [sv addSubview:noteL];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(updateStatus) name:kLib object:nil];
    [self updateStatus];
}
- (void)updateStatus {
    if (statusL.tag == 99) return;
    statusL.text = [NSString stringWithFormat:@"%lu songs in your library", (unsigned long)[Engine shared].tracks.count];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    sv.frame = self.view.bounds;
    CGFloat y = MAX(self.view.safeAreaInsets.top, 20) + 12;
    head.frame = CGRectMake(24, y, W - 48, 40); y += 56;
    for (UIButton *b in cards) {
        b.frame = CGRectMake(24, y, W - 48, 84);
        [b viewWithTag:1].frame = CGRectMake(68, 14, W - 48 - 84, 24);
        [b viewWithTag:2].frame = CGRectMake(68, 38, W - 48 - 84, 36);
        y += 96;
    }
    y += 6;
    statusL.frame = CGRectMake(24, y, W - 48, 40);
    y += 46;
    CGSize ns = [noteL sizeThatFits:CGSizeMake(W - 48, CGFLOAT_MAX)];
    noteL.frame = CGRectMake(24, y, W - 48, ns.height);
    y += ns.height;
    sv.contentSize = CGSizeMake(W, MAX(y + kBottomPad, H + 1));
}
- (void)present:(NSArray *)types open:(BOOL)open {
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:types inMode:open ? UIDocumentPickerModeOpen : UIDocumentPickerModeImport];
    if (!open) p.allowsMultipleSelection = YES;
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}
- (void)pickSongs { mode = 0; [self present:@[@"public.audio"] open:NO]; }
- (void)pickLyrics { mode = 1; [self present:@[@"public.item"] open:NO]; }
- (void)pickFolder {
    if (@available(iOS 13.0, *)) {
        mode = 2;
        [self present:@[@"public.folder"] open:YES];
    } else {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Folders on iOS 12" message:@"iOS 12 cannot pick a folder directly.\n\nUse Import songs, open the folder, tap Select, then Select All.\n\nOn a jailbroken phone you can also copy the whole folder with Filza into the app\u2019s Documents folder, then tap Rescan library." preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
}
- (void)rescan { [[Engine shared] clearMetaCache]; [[Engine shared] scanLibrary]; statusL.tag = 0; [self updateStatus]; }

- (void)documentPicker:(UIDocumentPickerViewController *)c didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    statusL.tag = 99;
    statusL.text = @"Importing\u2026";
    NSInteger m = mode;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *docs = DocsDir();
        NSInteger count = 0;
        for (NSURL *u in urls) {
            BOOL scoped = [u startAccessingSecurityScopedResource];
            if (m == 2) {
                NSString *root = [docs stringByAppendingPathComponent:u.lastPathComponent];
                NSDirectoryEnumerator *en = [fm enumeratorAtURL:u includingPropertiesForKeys:@[NSURLIsDirectoryKey] options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
                for (NSURL *f in en) {
                    NSNumber *isDir = nil;
                    [f getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
                    if (isDir.boolValue) continue;
                    NSString *ext = f.pathExtension;
                    if (!IsAudioExt(ext) && ![ext.lowercaseString isEqualToString:@"lrc"]) continue;
                    NSString *rel = f.path.length > u.path.length ? [f.path substringFromIndex:u.path.length + 1] : f.lastPathComponent;
                    NSString *dest = [root stringByAppendingPathComponent:rel];
                    [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
                    [fm removeItemAtPath:dest error:nil];
                    if ([fm copyItemAtURL:f toURL:[NSURL fileURLWithPath:dest] error:nil]) count++;
                }
            } else {
                NSString *dest = [docs stringByAppendingPathComponent:u.lastPathComponent];
                [fm removeItemAtPath:dest error:nil];
                if ([fm copyItemAtURL:u toURL:[NSURL fileURLWithPath:dest] error:nil]) count++;
            }
            if (scoped) [u stopAccessingSecurityScopedResource];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->statusL.tag = 0;
            [[Engine shared] scanLibrary];
            self->statusL.tag = 99;
            self->statusL.text = [NSString stringWithFormat:@"Imported %ld file%@. %lu songs in your library.", (long)count, count == 1 ? @"" : @"s", (unsigned long)[Engine shared].tracks.count];
        });
    });
}
@end

#pragma mark - Player

@interface ProgressBar : UIControl
@property (nonatomic) CGFloat value;
@end
@implementation ProgressBar {
    UIView *trackV, *fillV;
}
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    trackV = [UIView new]; trackV.backgroundColor = WHITEA(0.28); trackV.clipsToBounds = YES; trackV.userInteractionEnabled = NO;
    fillV = [UIView new]; fillV.backgroundColor = [UIColor whiteColor];
    [trackV addSubview:fillV];
    [self addSubview:trackV];
    return self;
}
- (void)setValue:(CGFloat)v { _value = MAX(0, MIN(1, v)); [self setNeedsLayout]; }
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    trackV.frame = CGRectMake(0, (H - 10) / 2, W, 10);
    trackV.layer.cornerRadius = 5;
    fillV.frame = CGRectMake(0, 0, W * _value, 10);
}
- (void)update:(UITouch *)t {
    CGFloat w = self.bounds.size.width;
    if (w <= 0) return;
    self.value = [t locationInView:self].x / w;
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}
- (BOOL)beginTrackingWithTouch:(UITouch *)t withEvent:(UIEvent *)e { [self update:t]; return YES; }
- (BOOL)continueTrackingWithTouch:(UITouch *)t withEvent:(UIEvent *)e { [self update:t]; return YES; }
- (void)endTrackingWithTouch:(UITouch *)t withEvent:(UIEvent *)e { [self sendActionsForControlEvents:UIControlEventTouchUpInside]; }
@end

@interface LyricCell : UITableViewCell
@property (nonatomic, strong) UILabel *lbl;
@end
@implementation LyricCell
- (instancetype)initWithStyle:(UITableViewCellStyle)s reuseIdentifier:(NSString *)r {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:r];
    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    _lbl = [UILabel new];
    _lbl.numberOfLines = 0;
    [self.contentView addSubview:_lbl];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _lbl.frame = CGRectMake(22, 5, self.contentView.bounds.size.width - 44, self.contentView.bounds.size.height - 10);
}
@end

@interface PlayerVC : UIViewController <UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate>
@end

@implementation PlayerVC {
    UIImageView *coverView;
    UILabel *placeholder, *titleL, *badgeL, *artistL, *curL, *durL;
    UILabel *shufL, *sleepL, *repL;
    UIView *fadeV, *grab, *card, *menuV, *menuDim, *menuDot;
    CAGradientLayer *grad;
    ProgressBar *bar;
    UIButton *closeB, *heartB, *menuB, *rwB, *playB, *fwB, *shufB, *sleepB, *repB;
    UITableView *lyricsT;
    NSInteger shownLine;
    NSArray *lastLines;
    BOOL menuOpen, lyricsInit;
    CGFloat lastLyricW;
}
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }

- (UILabel *)lbl:(CGFloat)sz bold:(BOOL)b color:(UIColor *)c {
    UILabel *l = [UILabel new];
    l.font = b ? [UIFont boldSystemFontOfSize:sz] : [UIFont systemFontOfSize:sz];
    l.textColor = c;
    [self.view addSubview:l];
    return l;
}
- (UIButton *)menuItem:(IconType)t action:(SEL)a {
    UIButton *b = IconBtn(menuV, t, self, a);
    b.layer.cornerRadius = 22;
    return b;
}
- (UILabel *)menuLabel {
    UILabel *l = [UILabel new];
    l.font = [UIFont boldSystemFontOfSize:22];
    l.textColor = [UIColor whiteColor];
    l.textAlignment = NSTextAlignmentRight;
    [menuV addSubview:l];
    return l;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    shownLine = -2;
    coverView = [UIImageView new];
    coverView.contentMode = UIViewContentModeScaleAspectFill;
    coverView.clipsToBounds = YES;
    coverView.userInteractionEnabled = YES;
    [self.view addSubview:coverView];
    placeholder = [UILabel new];
    placeholder.text = @"\U0001F3B5"; placeholder.font = [UIFont systemFontOfSize:90]; placeholder.textAlignment = NSTextAlignmentCenter;
    [coverView addSubview:placeholder];
    UISwipeGestureRecognizer *sw = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(close)];
    sw.direction = UISwipeGestureRecognizerDirectionDown;
    sw.delegate = self;
    [self.view addGestureRecognizer:sw];

    fadeV = [UIView new]; fadeV.userInteractionEnabled = NO;
    grad = [CAGradientLayer layer];
    [fadeV.layer addSublayer:grad];
    [self.view addSubview:fadeV];
    grab = [UIView new]; grab.backgroundColor = WHITEA(0.6); grab.layer.cornerRadius = 2.5;
    [self.view addSubview:grab];
    closeB = [UIButton buttonWithType:UIButtonTypeCustom];
    [closeB addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:closeB];

    titleL = [self lbl:28 bold:YES color:[UIColor whiteColor]];
    titleL.adjustsFontSizeToFitWidth = YES; titleL.minimumScaleFactor = 0.6;
    badgeL = [self lbl:11 bold:YES color:WHITEA(0.85)];
    badgeL.textAlignment = NSTextAlignmentCenter;
    badgeL.layer.borderColor = WHITEA(0.7).CGColor; badgeL.layer.borderWidth = 1.5; badgeL.layer.cornerRadius = 6;
    artistL = [self lbl:19 bold:YES color:WHITEA(0.6)];
    heartB = IconBtn(self.view, IconHeart, self, @selector(favTap));
    menuB = IconBtn(self.view, IconChevUp, self, @selector(toggleMenu));
    for (UIButton *b in @[heartB, menuB]) { b.backgroundColor = WHITEA(0.18); b.layer.cornerRadius = 22; }

    bar = [ProgressBar new];
    [bar addTarget:self action:@selector(scrub) forControlEvents:UIControlEventValueChanged];
    [bar addTarget:self action:@selector(seeked) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:bar];
    curL = [self lbl:14 bold:NO color:WHITEA(0.75)];
    durL = [self lbl:14 bold:NO color:WHITEA(0.75)];
    durL.textAlignment = NSTextAlignmentRight;

    rwB = IconBtn(self.view, IconRewind, self, @selector(prevTap));
    playB = IconBtn(self.view, IconPause, self, @selector(playTap));
    fwB = IconBtn(self.view, IconForward, self, @selector(nextTap));

    // lyrics live only in this bottom card
    card = [UIView new];
    card.backgroundColor = WHITEA(0.14);
    card.layer.cornerRadius = 30;
    card.clipsToBounds = YES;
    [self.view addSubview:card];
    lyricsT = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    lyricsT.backgroundColor = [UIColor clearColor];
    lyricsT.separatorStyle = UITableViewCellSeparatorStyleNone;
    lyricsT.dataSource = self; lyricsT.delegate = self;
    lyricsT.showsVerticalScrollIndicator = NO;
    lyricsT.estimatedRowHeight = 0;
    [card addSubview:lyricsT];

    // menu (shuffle / sleep timer / repeat), opened by the button next to the heart
    menuV = [UIView new];
    menuV.hidden = YES;
    [self.view addSubview:menuV];
    menuDim = [UIView new];
    menuDim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
    [menuDim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleMenu)]];
    [menuV addSubview:menuDim];
    shufB = [self menuItem:IconShuffle action:@selector(shufTap)];
    sleepB = [self menuItem:IconMoon action:@selector(sleepTap)];
    repB = [self menuItem:IconRepeat action:@selector(repTap)];
    shufL = [self menuLabel]; sleepL = [self menuLabel]; repL = [self menuLabel];
    [self.view bringSubviewToFront:menuB];
    menuDot = [UIView new];
    menuDot.backgroundColor = [UIColor whiteColor];
    menuDot.layer.cornerRadius = 4.5;
    menuDot.userInteractionEnabled = NO;
    menuDot.hidden = YES;
    [self.view addSubview:menuDot];

    for (NSString *n in @[kTrack, kPlay])
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:n object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onTick) name:kTick object:nil];
    [self refresh];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t {
    return !menuOpen && ![t.view isDescendantOfView:card];
}

- (void)styleItem:(UIButton *)b on:(BOOL)on {
    b.backgroundColor = on ? WHITEA(0.92) : WHITEA(0.22);
    TintBtn(b, on ? [UIColor colorWithWhite:0.1 alpha:1] : [UIColor whiteColor]);
}

- (void)refresh {
    Engine *e = [Engine shared];
    Track *t = [e current];
    titleL.text = t ? t.title : @"Nothing playing";
    artistL.text = t ? (t.artist.length ? t.artist : @"Unknown artist") : @"";
    badgeL.text = t.ext.length ? t.ext.uppercaseString : @"";
    badgeL.hidden = !t.ext.length;
    UIImage *img = e.coverImg;
    coverView.image = img;
    coverView.backgroundColor = ACCENT;
    placeholder.hidden = (img != nil);
    UIColor *bg = AvgColor(img);
    self.view.backgroundColor = bg;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    grad.colors = @[(id)[bg colorWithAlphaComponent:0].CGColor, (id)bg.CGColor];
    [CATransaction commit];
    SetIcon(heartB, [e isFav:t] ? IconHeartFill : IconHeart);
    SetIcon(playB, e.isPlaying ? IconPause : IconPlay);

    // menu state
    [self styleItem:shufB on:e.shuffleOn];
    [self styleItem:sleepB on:e.sleepMin > 0];
    [self styleItem:repB on:e.repeatMode > 0];
    SetIcon(repB, e.repeatMode == 2 ? IconRepeatOne : IconRepeat);
    shufL.text = e.shuffleOn ? @"Shuffle: on" : @"Shuffle";
    sleepL.text = e.sleepMin ? [NSString stringWithFormat:@"Sleep timer: %ld min", (long)e.sleepMin] : @"Sleep timer";
    repL.text = e.repeatMode == 0 ? @"Repeat" : (e.repeatMode == 1 ? @"Repeat: all" : @"Repeat: one");
    menuDot.hidden = menuOpen || !(e.shuffleOn || e.sleepMin > 0 || e.repeatMode > 0);

    // lyrics: reload only when the song's lyrics actually changed
    if (!lyricsInit || e.lines != lastLines) {
        lyricsInit = YES;
        lastLines = e.lines;
        shownLine = -2;
        [lyricsT reloadData];
        [lyricsT setContentOffset:CGPointMake(0, -lyricsT.contentInset.top) animated:NO];
    }
    [self.view setNeedsLayout];
    [self onTick];
}

- (void)onTick {
    Engine *e = [Engine shared];
    AVAudioPlayer *p = e.player;
    if (!p) return;
    if (!bar.tracking) {
        bar.value = p.duration > 0 ? p.currentTime / p.duration : 0;
        curL.text = Fmt(p.currentTime);
    }
    durL.text = Fmt(p.duration);
    if (e.lyricsSynced && e.activeLine != shownLine) {
        NSInteger old = shownLine, n = (NSInteger)e.lines.count;
        shownLine = e.activeLine;
        NSMutableArray *rows = [NSMutableArray new];
        if (old >= 0 && old < n) [rows addObject:[NSIndexPath indexPathForRow:old inSection:0]];
        if (shownLine >= 0 && shownLine < n) [rows addObject:[NSIndexPath indexPathForRow:shownLine inSection:0]];
        if (rows.count) [lyricsT reloadRowsAtIndexPaths:rows withRowAnimation:UITableViewRowAnimationNone];
        if (shownLine >= 0 && shownLine < n && !lyricsT.dragging && !lyricsT.decelerating) {
            [lyricsT scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:shownLine inSection:0] atScrollPosition:UITableViewScrollPositionTop animated:YES];
        }
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat top = MAX(self.view.safeAreaInsets.top, 20), bot = self.view.safeAreaInsets.bottom;
    CGFloat coverH = H * 0.50;
    coverView.frame = CGRectMake(0, 0, W, coverH);
    placeholder.frame = coverView.bounds;
    fadeV.frame = CGRectMake(0, coverH * 0.5, W, coverH * 0.5 + 1);
    grad.frame = fadeV.bounds;
    grab.frame = CGRectMake(W / 2 - 30, top + 4, 60, 5);
    closeB.frame = CGRectMake(W / 2 - 70, top - 8, 140, 34);
    CGFloat ty = coverH - 34;
    PlaceBtn(menuB, CGRectMake(W - 24 - 44, ty - 2, 44, 44), 11);
    PlaceBtn(heartB, CGRectMake(W - 24 - 44 - 10 - 44, ty - 2, 44, 44), 11);
    menuDot.frame = CGRectMake(CGRectGetMaxX(menuB.frame) - 11, CGRectGetMinY(menuB.frame) + 3, 9, 9);
    CGFloat maxTitle = CGRectGetMinX(heartB.frame) - 24 - 8;
    badgeL.font = [UIFont boldSystemFontOfSize:11];
    CGFloat bw = badgeL.hidden ? 0 : [badgeL.text sizeWithAttributes:@{NSFontAttributeName: badgeL.font}].width + 14;
    CGFloat tw = [titleL.text sizeWithAttributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:28]}].width;
    tw = MIN(tw, maxTitle - bw - (bw ? 8 : 0));
    titleL.frame = CGRectMake(24, ty, tw, 40);
    badgeL.frame = CGRectMake(24 + tw + 8, ty + 10, bw, 22);
    artistL.frame = CGRectMake(24, ty + 40, W - 48, 24);
    CGFloat by = ty + 78;
    bar.frame = CGRectMake(24, by, W - 48, 24);
    curL.frame = CGRectMake(24, by + 26, 80, 18);
    durL.frame = CGRectMake(W - 24 - 80, by + 26, 80, 18);
    // roomy media controls (nothing else competes with them now)
    CGFloat cy = by + 100;
    PlaceBtn(rwB, CGRectMake(W * 0.22 - 40, cy - 32, 80, 64), 10);
    PlaceBtn(playB, CGRectMake(W * 0.5 - 40, cy - 32, 80, 64), 12);
    PlaceBtn(fwB, CGRectMake(W * 0.78 - 40, cy - 32, 80, 64), 10);
    // lyrics card takes the remaining space
    CGFloat cardY = cy + 52;
    CGFloat cardH = MAX(96, H - bot - 14 - cardY);
    card.frame = CGRectMake(20, cardY, W - 40, cardH);
    lyricsT.frame = card.bounds;
    if (lyricsT.contentInset.top != 14) lyricsT.contentInset = UIEdgeInsetsMake(14, 0, 14, 0);
    if (fabs(lyricsT.bounds.size.width - lastLyricW) > 0.5) { lastLyricW = lyricsT.bounds.size.width; [lyricsT reloadData]; }

    // menu items stack upwards from the toggle button
    menuV.frame = self.view.bounds;
    menuDim.frame = menuV.bounds;
    NSArray<UIButton *> *btns = @[shufB, sleepB, repB];
    NSArray<UILabel *> *labs = @[shufL, sleepL, repL];
    CGFloat tcy = CGRectGetMidY(menuB.frame), bx = CGRectGetMinX(menuB.frame);
    for (NSInteger i = 0; i < 3; i++) {
        CGFloat cyi = tcy - (3 - i) * 60;
        PlaceBtn(btns[i], CGRectMake(bx, cyi - 22, 44, 44), 11);
        labs[i].frame = CGRectMake(bx - 14 - 240, cyi - 15, 240, 30);
    }
}

#pragma mark menu

- (void)toggleMenu {
    Engine *e = [Engine shared];
    menuOpen = !menuOpen;
    SetIcon(menuB, menuOpen ? IconChevDown : IconChevUp);
    menuB.backgroundColor = menuOpen ? WHITEA(0.45) : WHITEA(0.18);
    menuDot.hidden = menuOpen || !(e.shuffleOn || e.sleepMin > 0 || e.repeatMode > 0);
    NSArray<UIButton *> *btns = @[shufB, sleepB, repB];
    NSArray<UILabel *> *labs = @[shufL, sleepL, repL];
    if (menuOpen) {
        menuV.hidden = NO;
        menuDim.alpha = 0;
        for (NSInteger i = 0; i < 3; i++) {
            btns[i].alpha = 0; labs[i].alpha = 0;
            btns[i].transform = CGAffineTransformMakeTranslation(0, 28);
            labs[i].transform = CGAffineTransformMakeTranslation(0, 28);
        }
        [UIView animateWithDuration:0.25 animations:^{ self->menuDim.alpha = 1; }];
        for (NSInteger i = 0; i < 3; i++) {
            UIButton *b = btns[i]; UILabel *l = labs[i];
            [UIView animateWithDuration:0.5 delay:(2 - i) * 0.045 usingSpringWithDamping:0.78 initialSpringVelocity:0.5 options:0 animations:^{
                b.alpha = 1; l.alpha = 1;
                b.transform = CGAffineTransformIdentity; l.transform = CGAffineTransformIdentity;
            } completion:nil];
        }
    } else {
        [UIView animateWithDuration:0.2 animations:^{
            self->menuDim.alpha = 0;
            for (NSInteger i = 0; i < 3; i++) {
                btns[i].alpha = 0; labs[i].alpha = 0;
                btns[i].transform = CGAffineTransformMakeTranslation(0, 16);
                labs[i].transform = CGAffineTransformMakeTranslation(0, 16);
            }
        } completion:^(BOOL f) {
            if (!self->menuOpen) self->menuV.hidden = YES;
        }];
    }
}

- (void)close {
    if (menuOpen) { [self toggleMenu]; return; }
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)playTap { [[Engine shared] togglePlay]; }
- (void)nextTap { [[Engine shared] next]; }
- (void)prevTap { [[Engine shared] prev]; }
- (void)favTap { Engine *e = [Engine shared]; [e toggleFav:[e current]]; }
- (void)shufTap { Engine *e = [Engine shared]; e.shuffleOn = !e.shuffleOn; [self refresh]; }
- (void)repTap { Engine *e = [Engine shared]; e.repeatMode = (e.repeatMode + 1) % 3; [self refresh]; }
- (void)sleepTap { [[Engine shared] cycleSleep]; }
- (void)scrub { AVAudioPlayer *p = [Engine shared].player; curL.text = Fmt(bar.value * p.duration); }
- (void)seeked { AVAudioPlayer *p = [Engine shared].player; if (p) [[Engine shared] seek:bar.value * p.duration]; }

#pragma mark lyrics table

- (UIFont *)lyricFont { return [UIFont boldSystemFontOfSize:[Engine shared].lyricsSynced ? 21 : 18]; }

- (NSString *)lyricTextAt:(NSInteger)row {
    Engine *e = [Engine shared];
    if (!e.lines.count) return @"No lyrics for this song.\nAdd a .lrc file, or use a song with embedded lyrics.";
    return e.lines[row].text;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return MAX((NSInteger)[Engine shared].lines.count, 1); }

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    NSString *tx = [self lyricTextAt:ip.row];
    if (!tx.length) return 12;
    UIFont *f = [Engine shared].lines.count ? [self lyricFont] : [UIFont systemFontOfSize:15];
    CGFloat w = MAX(tv.bounds.size.width - 44, 60);
    CGRect r = [tx boundingRectWithSize:CGSizeMake(w, CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin attributes:@{NSFontAttributeName: f} context:nil];
    return ceil(r.size.height) + 12;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    LyricCell *c = [tv dequeueReusableCellWithIdentifier:@"l"];
    if (!c) c = [[LyricCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"l"];
    Engine *e = [Engine shared];
    NSString *tx = [self lyricTextAt:ip.row];
    c.lbl.text = tx.length ? tx : @" ";
    if (!e.lines.count) { c.lbl.font = [UIFont systemFontOfSize:15]; c.lbl.textColor = WHITEA(0.6); }
    else if (!e.lyricsSynced) { c.lbl.font = [self lyricFont]; c.lbl.textColor = WHITEA(0.92); }
    else { c.lbl.font = [self lyricFont]; c.lbl.textColor = (ip.row == e.activeLine) ? [UIColor whiteColor] : WHITEA(0.38); }
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    Engine *e = [Engine shared];
    if (e.lines.count && e.lyricsSynced) [e seek:e.lines[ip.row].t];
}
@end

#pragma mark - Root

@implementation RootVC {
    NSMutableArray<UIViewController *> *pages;
    TabBarView *tabBar;
    MiniPlayer *mini;
}
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
- (void)viewDidLoad {
    [super viewDidLoad];
    gRoot = self;
    self.view.backgroundColor = [UIColor blackColor];
    ListVC *search = [ListVC new]; search.searchMode = YES;
    ListVC *lib = [ListVC new];
    pages = [NSMutableArray arrayWithObjects:[HomeVC new], search, lib, [ImportVC new], nil];
    for (UIViewController *p in pages) {
        [self addChildViewController:p];
        [self.view addSubview:p.view];
        [p didMoveToParentViewController:self];
        p.view.hidden = YES;
    }
    pages[0].view.hidden = NO;
    mini = [[MiniPlayer alloc] initWithFrame:CGRectZero];
    mini.hidden = YES;
    [self.view addSubview:mini];
    tabBar = [[TabBarView alloc] initWithFrame:CGRectZero];
    __weak RootVC *ws = self;
    tabBar.onSelect = ^(NSInteger i) { [ws selectTab:i]; };
    [self.view addSubview:tabBar];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(updateMini) name:kTrack object:nil];
    [[Engine shared] scanLibrary];
    [self updateMini];
}
- (void)selectTab:(NSInteger)i {
    for (NSInteger k = 0; k < (NSInteger)pages.count; k++) pages[k].view.hidden = (k != i);
}
- (void)updateMini {
    mini.hidden = ([Engine shared].current == nil);
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat bot = MAX(self.view.safeAreaInsets.bottom, 10);
    for (UIViewController *p in pages) p.view.frame = self.view.bounds;
    tabBar.frame = CGRectMake(16, H - 64 - bot - 4, W - 32, 64);
    mini.frame = CGRectMake(16, tabBar.frame.origin.y - 8 - 58, W - 32, 58);
}
- (void)showPlayer {
    if (self.presentedViewController) return;
    PlayerVC *p = [PlayerVC new];
    p.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:p animated:YES completion:nil];
}
@end

#pragma mark - app

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [RootVC new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
