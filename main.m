#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <AudioToolbox/AudioToolbox.h>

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
@property (nonatomic, copy) NSString *path, *rel, *title, *artist, *album, *ext;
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
static BOOL ReadID3Basic(NSString *path, NSString **title, NSString **artist, NSString **album) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    __block NSString *t = nil, *a = nil, *al = nil;
    BOOL ok = ID3Frames(data, ^BOOL(const char *fid, const uint8_t *body, NSUInteger blen) {
        if (!strcmp(fid, "TIT2") && !t) t = ID3Clean(ID3Text(body + 1, blen - 1, body[0]));
        else if (!strcmp(fid, "TPE1") && !a) a = ID3Clean(ID3Text(body + 1, blen - 1, body[0]));
        else if (!strcmp(fid, "TALB") && !al) al = ID3Clean(ID3Text(body + 1, blen - 1, body[0]));
        return t != nil && a != nil && al != nil;
    });
    if (title) *title = t;
    if (artist) *artist = a;
    if (album) *album = al;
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
- (NSArray<Track *> *)favoriteTracks;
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
    artCache = [NSCache new]; artCache.countLimit = 150; artCache.totalCostLimit = 20 * 1024 * 1024;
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
        t.album = m[@"album"] ?: @"";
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
    for (Track *t in _tracks) { NSDictionary *m0 = meta[t.path]; if (!m0 || !m0[@"album"]) [todo addObject:t.path]; }
    if (!todo.count) return;
    dispatch_async(metaQ, ^{
        NSMutableDictionary *batch = [NSMutableDictionary new];
        NSInteger n = 0;
        for (NSString *p in todo) {
            @autoreleasepool {
                NSString *ti = nil, *ar = nil, *al = nil;
                if (!ReadID3Basic(p, &ti, &ar, &al)) {
                    // not an ID3v2.3/2.4 file (m4a, wav, ...): AVFoundation, one file at a time
                    AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:p] options:nil];
                    for (AVMetadataItem *m in a.commonMetadata) {
                        if ([m.commonKey isEqualToString:AVMetadataCommonKeyTitle]) ti = m.stringValue;
                        else if ([m.commonKey isEqualToString:AVMetadataCommonKeyArtist]) ar = m.stringValue;
                        else if ([m.commonKey isEqualToString:AVMetadataCommonKeyAlbumName]) al = m.stringValue;
                    }
                }
                batch[p] = @{@"title": ti ?: @"", @"artist": ar ?: @"", @"album": al ?: @""};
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
        if ([m[@"album"] length]) t.album = m[@"album"];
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
            if (out) [self->artCache setObject:out forKey:key cost:(NSUInteger)(out.size.width * out.size.height * out.scale * out.scale * 4)]; else [self->noArt addObject:path];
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

- (NSArray<Track *> *)favoriteTracks {
    NSArray *f = [[NSUserDefaults standardUserDefaults] arrayForKey:@"favs"];
    NSMutableArray *out = [NSMutableArray new];
    for (Track *t in _tracks) if ([f containsObject:t.rel]) [out addObject:t];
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
    IconShuffle, IconMoon, IconRepeat, IconRepeatOne, IconWheel, IconSliders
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
        case IconSliders: {
            CGFloat ys[3] = {0.2, 0.5, 0.8}, ks[3] = {0.7, 0.3, 0.6};
            for (int i = 0; i < 3; i++) {
                UIBezierPath *ln = [UIBezierPath bezierPath];
                ln.lineWidth = p.lineWidth; ln.lineCapStyle = kCGLineCapRound;
                [ln moveToPoint:CGPointMake(x, y + h * ys[i])];
                [ln addLineToPoint:CGPointMake(x + w, y + h * ys[i])];
                [ln stroke];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(x + w * ks[i] - w * 0.13, y + h * ys[i] - w * 0.13, w * 0.26, w * 0.26)] fill];
            }
            break;
        }
        case IconWheel: {
            UIBezierPath *o = [UIBezierPath bezierPathWithOvalInRect:b];
            o.lineWidth = p.lineWidth;
            [o stroke];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(x + w * 0.31, y + h * 0.31, w * 0.38, h * 0.38)] fill];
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
- (void)showSettings;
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
    UIButton *playBtn, *rollBtn, *gearBtn;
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
    gearBtn = IconBtn(self.view, IconSliders, self, @selector(gearTap));
    gearBtn.backgroundColor = WHITEA(0.16);
    gearBtn.layer.cornerRadius = 19;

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

- (void)gearTap { [gRoot showSettings]; }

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
    PlaceBtn(gearBtn, CGRectMake(W - 24 - 38, top + 10, 38, 38), 9);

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

#pragma mark - iPod mode (click wheel)

static NSURL *MakeClickWav(NSString *name, double ms, double freq, double amp) {
    const int sr = 44100;
    int n = (int)(sr * ms / 1000.0);
    NSMutableData *d = [NSMutableData dataWithLength:44 + n * 2];
    uint8_t *b = d.mutableBytes;
#define PUT32(o, v) do { uint32_t x_ = (uint32_t)(v); b[o] = x_ & 255; b[(o) + 1] = (x_ >> 8) & 255; b[(o) + 2] = (x_ >> 16) & 255; b[(o) + 3] = (x_ >> 24) & 255; } while (0)
#define PUT16(o, v) do { uint16_t x_ = (uint16_t)(v); b[o] = x_ & 255; b[(o) + 1] = (x_ >> 8) & 255; } while (0)
    memcpy(b, "RIFF", 4); PUT32(4, 36 + n * 2);
    memcpy(b + 8, "WAVEfmt ", 8); PUT32(16, 16); PUT16(20, 1); PUT16(22, 1);
    PUT32(24, sr); PUT32(28, sr * 2); PUT16(32, 2); PUT16(34, 16);
    memcpy(b + 36, "data", 4); PUT32(40, n * 2);
#undef PUT32
#undef PUT16
    int16_t *s = (int16_t *)(b + 44);
    for (int i = 0; i < n; i++) {
        double t = (double)i / sr;
        double env = exp(-t / (ms / 1000.0 / 5.0));
        double noise = ((double)arc4random() / (double)UINT32_MAX) * 2.0 - 1.0;
        double v = amp * env * (0.7 * sin(2 * M_PI * freq * t) + 0.3 * noise);
        s[i] = (int16_t)(v * 32767.0);
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    [d writeToFile:path atomically:YES];
    return [NSURL fileURLWithPath:path];
}

// The "feel" of the wheel: a short click sound + haptics where the phone has a Taptic Engine.
@interface Clicker : NSObject
+ (void)tick;
+ (void)press;
+ (BOOL)soundOn;
+ (BOOL)hapticsOn;
+ (BOOL)hapticsSupported;
@end

@implementation Clicker
static SystemSoundID tickID, pressID;
+ (void)setup {
    static dispatch_once_t o;
    dispatch_once(&o, ^{
        AudioServicesCreateSystemSoundID((__bridge CFURLRef)MakeClickWav(@"pp-tick.wav", 14, 2600, 0.55), &tickID);
        AudioServicesCreateSystemSoundID((__bridge CFURLRef)MakeClickWav(@"pp-press.wav", 24, 1500, 0.85), &pressID);
    });
}
+ (BOOL)soundOn { id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"ipodSound"]; return v ? [v boolValue] : YES; }
+ (BOOL)hapticsOn { id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"ipodHaptics"]; return v ? [v boolValue] : YES; }
+ (BOOL)hapticsSupported {
    @try {
        NSNumber *n = [[UIDevice currentDevice] valueForKey:@"_feedbackSupportLevel"];
        return n.integerValue > 0;
    } @catch (NSException *e) { return YES; }
}
+ (void)tick {
    [self setup];
    if ([self soundOn]) AudioServicesPlaySystemSound(tickID);
    if ([self hapticsOn]) {
        static UISelectionFeedbackGenerator *g;
        if (!g) g = [UISelectionFeedbackGenerator new];
        [g selectionChanged];
        [g prepare];
    }
}
+ (void)press {
    [self setup];
    if ([self soundOn]) AudioServicesPlaySystemSound(pressID);
    if ([self hapticsOn]) {
        static UIImpactFeedbackGenerator *g;
        if (!g) g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [g impactOccurred];
        [g prepare];
    }
}
@end

#pragma mark wheel

@class WheelView;
@protocol WheelDelegate <NSObject>
- (void)wheel:(WheelView *)w rotated:(NSInteger)steps;
- (void)wheel:(WheelView *)w pressed:(NSInteger)button; // 0 MENU, 1 prev, 2 next, 3 play/pause, 4 centre
- (void)wheel:(WheelView *)w holdBegan:(NSInteger)button;
- (void)wheelHoldEnded:(WheelView *)w;
@end

// returns -1 outside the wheel, 4 for the centre button, 0..3 for MENU / prev / next / play
static NSInteger WheelZone(CGPoint p, CGPoint c, CGFloat R, CGFloat cr) {
    CGFloat dx = p.x - c.x, dy = p.y - c.y;
    CGFloat r = hypot(dx, dy);
    if (r > R) return -1;
    if (r <= cr) return 4;
    CGFloat a = atan2(dy, dx) * 180.0 / M_PI;
    if (a >= -135 && a < -45) return 0;
    if (a >= -45 && a < 45) return 2;
    if (a >= 45 && a < 135) return 3;
    return 1;
}

@interface WheelView : UIView
@property (nonatomic, weak) id<WheelDelegate> delegate;
@property (nonatomic) BOOL dark;
@end

@implementation WheelView {
    NSInteger zone;
    CGFloat lastAngle, accum, moved;
    BOOL holding, centerDown;
    NSTimer *holdTimer;
}
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    self.multipleTouchEnabled = NO;
    return self;
}
- (void)setDark:(BOOL)d { _dark = d; [self setNeedsDisplay]; }

- (void)drawRect:(CGRect)rect {
    CGContextRef c = UIGraphicsGetCurrentContext();
    CGFloat W = self.bounds.size.width;
    CGPoint ctr = CGPointMake(W / 2, self.bounds.size.height / 2);
    CGFloat R = W / 2 - 1, cr = R * 0.37;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    UIColor *r1 = _dark ? [UIColor colorWithWhite:0.20 alpha:1] : [UIColor colorWithWhite:0.99 alpha:1];
    UIColor *r2 = _dark ? [UIColor colorWithWhite:0.09 alpha:1] : [UIColor colorWithWhite:0.93 alpha:1];
    NSArray *ringCols = @[(id)r1.CGColor, (id)r2.CGColor];
    CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)ringCols, NULL);
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(ctr.x - R, ctr.y - R, R * 2, R * 2));
    CGContextClip(c);
    CGContextDrawLinearGradient(c, g, CGPointMake(ctr.x, ctr.y - R), CGPointMake(ctr.x, ctr.y + R), 0);
    CGContextRestoreGState(c);
    CGGradientRelease(g);
    [(_dark ? [UIColor colorWithWhite:0.32 alpha:1] : [UIColor colorWithWhite:0.72 alpha:1]) setStroke];
    UIBezierPath *edge = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(ctr.x - R, ctr.y - R, R * 2, R * 2)];
    edge.lineWidth = 1;
    [edge stroke];

    // gap + centre button
    [(_dark ? [UIColor colorWithWhite:0.04 alpha:1] : [UIColor colorWithWhite:0.70 alpha:1]) setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(ctr.x - cr - 1.5, ctr.y - cr - 1.5, (cr + 1.5) * 2, (cr + 1.5) * 2)] fill];
    UIColor *c1 = _dark ? [UIColor colorWithWhite:0.17 alpha:1] : [UIColor colorWithWhite:0.93 alpha:1];
    UIColor *c2 = _dark ? [UIColor colorWithWhite:0.08 alpha:1] : [UIColor colorWithWhite:0.88 alpha:1];
    if (centerDown) { c1 = _dark ? [UIColor colorWithWhite:0.12 alpha:1] : [UIColor colorWithWhite:0.88 alpha:1]; c2 = _dark ? [UIColor colorWithWhite:0.05 alpha:1] : [UIColor colorWithWhite:0.78 alpha:1]; }
    NSArray *btnCols = @[(id)c1.CGColor, (id)c2.CGColor];
    CGGradientRef g2 = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)btnCols, NULL);
    CGContextSaveGState(c);
    CGContextAddEllipseInRect(c, CGRectMake(ctr.x - cr, ctr.y - cr, cr * 2, cr * 2));
    CGContextClip(c);
    CGContextDrawLinearGradient(c, g2, CGPointMake(ctr.x, ctr.y - cr), CGPointMake(ctr.x, ctr.y + cr), 0);
    CGContextRestoreGState(c);
    CGGradientRelease(g2);
    CGColorSpaceRelease(cs);

    // labels
    UIColor *lab = _dark ? [UIColor colorWithWhite:0.85 alpha:1] : [UIColor colorWithWhite:0.50 alpha:1];
    [lab setFill];
    NSDictionary *at = @{NSFontAttributeName: [UIFont boldSystemFontOfSize:R * 0.115], NSForegroundColorAttributeName: lab};
    CGSize ms = [@"MENU" sizeWithAttributes:at];
    [@"MENU" drawAtPoint:CGPointMake(ctr.x - ms.width / 2, ctr.y - R * 0.70 - ms.height / 2) withAttributes:at];
    CGFloat s = R * 0.085;
    // previous (two triangles pointing left)
    UIBezierPath *pv = [UIBezierPath bezierPath];
    CGFloat lx = ctr.x - R * 0.70;
    [pv moveToPoint:CGPointMake(lx - s * 0.1, ctr.y - s)]; [pv addLineToPoint:CGPointMake(lx - s * 0.1, ctr.y + s)]; [pv addLineToPoint:CGPointMake(lx - s * 1.2, ctr.y)]; [pv closePath];
    [pv moveToPoint:CGPointMake(lx + s * 1.1, ctr.y - s)]; [pv addLineToPoint:CGPointMake(lx + s * 1.1, ctr.y + s)]; [pv addLineToPoint:CGPointMake(lx, ctr.y)]; [pv closePath];
    [pv fill];
    // next (two triangles pointing right)
    UIBezierPath *nx = [UIBezierPath bezierPath];
    CGFloat rx = ctr.x + R * 0.70;
    [nx moveToPoint:CGPointMake(rx + s * 0.1, ctr.y - s)]; [nx addLineToPoint:CGPointMake(rx + s * 0.1, ctr.y + s)]; [nx addLineToPoint:CGPointMake(rx + s * 1.2, ctr.y)]; [nx closePath];
    [nx moveToPoint:CGPointMake(rx - s * 1.1, ctr.y - s)]; [nx addLineToPoint:CGPointMake(rx - s * 1.1, ctr.y + s)]; [nx addLineToPoint:CGPointMake(rx, ctr.y)]; [nx closePath];
    [nx fill];
    // play / pause
    UIBezierPath *pp = [UIBezierPath bezierPath];
    CGFloat by = ctr.y + R * 0.70;
    [pp moveToPoint:CGPointMake(ctr.x - s * 1.5, by - s)]; [pp addLineToPoint:CGPointMake(ctr.x - s * 1.5, by + s)]; [pp addLineToPoint:CGPointMake(ctr.x - s * 0.1, by)]; [pp closePath];
    [pp appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(ctr.x + s * 0.35, by - s, s * 0.45, s * 2)]];
    [pp appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(ctr.x + s * 1.15, by - s, s * 0.45, s * 2)]];
    [pp fill];
}

- (void)holdFire { holding = YES; [self.delegate wheel:self holdBegan:zone]; }

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    UITouch *t = touches.anyObject;
    CGPoint p = [t locationInView:self];
    CGFloat R = self.bounds.size.width / 2 - 1;
    CGPoint ctr = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height / 2);
    zone = WheelZone(p, ctr, R, R * 0.37);
    accum = 0; moved = 0; holding = NO;
    lastAngle = atan2(p.y - ctr.y, p.x - ctr.x);
    centerDown = (zone == 4);
    if (centerDown) [self setNeedsDisplay];
    if (zone == 1 || zone == 2) holdTimer = [NSTimer scheduledTimerWithTimeInterval:0.45 target:self selector:@selector(holdFire) userInfo:nil repeats:NO];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    if (zone < 0 || zone == 4) return;
    UITouch *t = touches.anyObject;
    CGPoint p = [t locationInView:self];
    CGPoint ctr = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height / 2);
    CGFloat a = atan2(p.y - ctr.y, p.x - ctr.x);
    CGFloat d = a - lastAngle;
    while (d > M_PI) d -= 2 * M_PI;
    while (d < -M_PI) d += 2 * M_PI;
    lastAngle = a;
    moved += fabs(d);
    if (moved < 0.14) return;               // still a tap
    if (holdTimer) { [holdTimer invalidate]; holdTimer = nil; }
    if (holding) return;
    accum += d;
    const CGFloat step = 0.30;
    NSInteger steps = (NSInteger)(accum / step);
    if (steps != 0) {
        accum -= steps * step;
        [self.delegate wheel:self rotated:steps];
    }
}

- (void)finish:(BOOL)cancelled {
    [holdTimer invalidate]; holdTimer = nil;
    BOOL wasHolding = holding;
    holding = NO;
    BOOL wasCenter = centerDown;
    centerDown = NO;
    if (wasCenter) [self setNeedsDisplay];
    if (wasHolding) { [self.delegate wheelHoldEnded:self]; return; }
    if (!cancelled && zone >= 0 && moved < 0.14) [self.delegate wheel:self pressed:zone];
    zone = -1;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e { [self finish:NO]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e { [self finish:YES]; }
@end

#pragma mark LCD pieces

@interface IPodItem : NSObject
@property (nonatomic, copy) NSString *text, *value;
@property (nonatomic) BOOL chevron;
@property (nonatomic, copy) void (^action)(void);
@end
@implementation IPodItem
@end

@interface IPodScreen : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, strong) NSArray<IPodItem *> *items;
@property (nonatomic) NSInteger sel;
@property (nonatomic) BOOL nowPlaying, coverFlow;
@property (nonatomic, copy) NSArray<IPodItem *> *(^rebuild)(void);
@end
@implementation IPodScreen
@end

@interface IPodCell : UITableViewCell
@property (nonatomic, strong) UILabel *lbl, *val, *chev;
@property (nonatomic, strong) CAGradientLayer *selG;
- (void)setItem:(IPodItem *)it selected:(BOOL)sel;
@end
@implementation IPodCell
- (instancetype)initWithStyle:(UITableViewCellStyle)s reuseIdentifier:(NSString *)r {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:r];
    self.backgroundColor = [UIColor whiteColor];
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    _selG = [CAGradientLayer layer];
    _selG.colors = @[(id)[UIColor colorWithRed:0.30 green:0.62 blue:0.96 alpha:1].CGColor, (id)[UIColor colorWithRed:0.10 green:0.42 blue:0.84 alpha:1].CGColor];
    [self.contentView.layer insertSublayer:_selG atIndex:0];
    _lbl = [UILabel new]; _lbl.font = [UIFont boldSystemFontOfSize:15];
    _val = [UILabel new]; _val.font = [UIFont boldSystemFontOfSize:13]; _val.textAlignment = NSTextAlignmentRight;
    _chev = [UILabel new]; _chev.text = @"\u203A"; _chev.font = [UIFont boldSystemFontOfSize:22]; _chev.textAlignment = NSTextAlignmentCenter;
    [self.contentView addSubview:_lbl]; [self.contentView addSubview:_val]; [self.contentView addSubview:_chev];
    return self;
}
- (void)setItem:(IPodItem *)it selected:(BOOL)sel {
    _lbl.text = it.text;
    _val.text = it.value;
    _chev.hidden = !it.chevron;
    _selG.hidden = !sel;
    UIColor *fg = sel ? [UIColor whiteColor] : [UIColor blackColor];
    _lbl.textColor = fg;
    _val.textColor = sel ? [UIColor whiteColor] : [UIColor colorWithWhite:0.45 alpha:1];
    _chev.textColor = sel ? [UIColor whiteColor] : [UIColor colorWithWhite:0.45 alpha:1];
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.contentView.bounds.size.width, H = self.contentView.bounds.size.height;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _selG.frame = self.contentView.bounds;
    [CATransaction commit];
    CGFloat right = _chev.hidden ? 8 : 22;
    _chev.frame = CGRectMake(W - 20, -1, 16, H);
    _val.frame = CGRectMake(W - right - 130, 0, 130, H);
    _lbl.frame = CGRectMake(10, 0, W - right - 20 - (_val.text.length ? 100 : 0), H);
}
@end

@interface BatteryView : UIView
@end
@implementation BatteryView
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    [UIDevice currentDevice].batteryMonitoringEnabled = YES;
    return self;
}
- (void)drawRect:(CGRect)r {
    float lvl = [UIDevice currentDevice].batteryLevel;
    if (lvl < 0) lvl = 1;
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    CGRect body = CGRectMake(0.5, 0.5, W - 3.5, H - 1);
    UIBezierPath *o = [UIBezierPath bezierPathWithRoundedRect:body cornerRadius:2];
    [[UIColor colorWithWhite:0.38 alpha:1] setStroke];
    o.lineWidth = 1;
    [o stroke];
    [[UIColor colorWithWhite:0.38 alpha:1] setFill];
    [[UIBezierPath bezierPathWithRect:CGRectMake(W - 3, H * 0.3, 2.5, H * 0.4)] fill];
    UIColor *fill = lvl < 0.2 ? [UIColor colorWithRed:0.85 green:0.2 blue:0.2 alpha:1] : [UIColor colorWithRed:0.33 green:0.75 blue:0.33 alpha:1];
    [fill setFill];
    [[UIBezierPath bezierPathWithRect:CGRectMake(2, 2, (body.size.width - 3) * lvl, H - 4)] fill];
}
@end

@interface IPodNPView : UIView
@property (nonatomic) BOOL scrub;
@property (nonatomic) float volume;
- (void)refresh;
- (void)update;
- (void)showVolumeFor:(NSTimeInterval)sec;
@end

@implementation IPodNPView {
    UIImageView *art;
    UILabel *artPh, *titleL, *artistL, *albumL, *countL, *curL, *remL;
    UIView *barBg, *barFill, *knob;
    CAGradientLayer *fillG;
    BOOL showVol;
    NSTimer *volTimer;
}
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    self.backgroundColor = [UIColor whiteColor];
    art = [[UIImageView alloc] initWithFrame:CGRectMake(12, 10, 104, 104)];
    art.contentMode = UIViewContentModeScaleAspectFill;
    art.clipsToBounds = YES;
    art.backgroundColor = [UIColor colorWithWhite:0.86 alpha:1];
    art.layer.borderColor = [UIColor colorWithWhite:0.6 alpha:1].CGColor;
    art.layer.borderWidth = 0.5;
    [self addSubview:art];
    artPh = [[UILabel alloc] initWithFrame:art.bounds];
    artPh.text = @"\u266A"; artPh.font = [UIFont systemFontOfSize:44]; artPh.textAlignment = NSTextAlignmentCenter; artPh.textColor = [UIColor colorWithWhite:0.6 alpha:1];
    [art addSubview:artPh];
    titleL = [[UILabel alloc] initWithFrame:CGRectMake(128, 10, 182, 40)];
    titleL.font = [UIFont boldSystemFontOfSize:15]; titleL.numberOfLines = 2; titleL.textColor = [UIColor blackColor];
    artistL = [[UILabel alloc] initWithFrame:CGRectMake(128, 54, 182, 18)];
    artistL.font = [UIFont boldSystemFontOfSize:13]; artistL.textColor = [UIColor colorWithWhite:0.33 alpha:1];
    albumL = [[UILabel alloc] initWithFrame:CGRectMake(128, 74, 182, 18)];
    albumL.font = [UIFont systemFontOfSize:13]; albumL.textColor = [UIColor colorWithWhite:0.45 alpha:1];
    countL = [[UILabel alloc] initWithFrame:CGRectMake(128, 98, 182, 16)];
    countL.font = [UIFont systemFontOfSize:11]; countL.textColor = [UIColor colorWithWhite:0.55 alpha:1];
    for (UIView *v in @[titleL, artistL, albumL, countL]) [self addSubview:v];
    barBg = [[UIView alloc] initWithFrame:CGRectMake(14, 150, 292, 11)];
    barBg.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1];
    barBg.layer.cornerRadius = 5.5;
    barBg.layer.borderColor = [UIColor colorWithWhite:0.55 alpha:1].CGColor;
    barBg.layer.borderWidth = 1;
    barBg.clipsToBounds = YES;
    [self addSubview:barBg];
    barFill = [UIView new];
    fillG = [CAGradientLayer layer];
    fillG.colors = @[(id)[UIColor colorWithRed:0.45 green:0.75 blue:1 alpha:1].CGColor, (id)[UIColor colorWithRed:0.12 green:0.45 blue:0.88 alpha:1].CGColor];
    [barFill.layer addSublayer:fillG];
    [barBg addSubview:barFill];
    knob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 11, 11)];
    knob.backgroundColor = [UIColor whiteColor];
    knob.layer.borderColor = [UIColor colorWithWhite:0.4 alpha:1].CGColor;
    knob.layer.borderWidth = 1;
    knob.layer.cornerRadius = 5.5;
    knob.hidden = YES;
    [self addSubview:knob];
    curL = [[UILabel alloc] initWithFrame:CGRectMake(14, 166, 90, 16)];
    curL.font = [UIFont boldSystemFontOfSize:12]; curL.textColor = [UIColor colorWithWhite:0.35 alpha:1];
    remL = [[UILabel alloc] initWithFrame:CGRectMake(216, 166, 90, 16)];
    remL.font = [UIFont boldSystemFontOfSize:12]; remL.textColor = [UIColor colorWithWhite:0.35 alpha:1]; remL.textAlignment = NSTextAlignmentRight;
    [self addSubview:curL]; [self addSubview:remL];
    return self;
}
- (void)setScrub:(BOOL)s { _scrub = s; [self update]; }
- (void)showVolumeFor:(NSTimeInterval)sec {
    showVol = YES;
    [volTimer invalidate];
    volTimer = [NSTimer scheduledTimerWithTimeInterval:sec target:self selector:@selector(hideVol) userInfo:nil repeats:NO];
    [self update];
}
- (void)hideVol { showVol = NO; [self update]; }
- (void)refresh {
    Engine *e = [Engine shared];
    Track *t = [e current];
    titleL.text = t ? t.title : @"No song";
    artistL.text = t ? (t.artist.length ? t.artist : @"Unknown Artist") : @"";
    albumL.text = t ? (t.album.length ? t.album : @"Unknown Album") : @"";
    countL.text = t ? [NSString stringWithFormat:@"%ld of %lu", (long)e.idx + 1, (unsigned long)e.tracks.count] : @"";
    art.image = e.coverImg;
    artPh.hidden = (e.coverImg != nil);
    [self update];
}
- (void)update {
    Engine *e = [Engine shared];
    AVAudioPlayer *p = e.player;
    CGFloat W = barBg.bounds.size.width, H = barBg.bounds.size.height;
    CGFloat frac;
    if (showVol) {
        frac = _volume;
        curL.text = @"\U0001F508"; remL.text = @"\U0001F50A";
        curL.textAlignment = NSTextAlignmentLeft;
        knob.hidden = YES;
    } else {
        NSTimeInterval cur = p.currentTime, dur = p.duration;
        frac = dur > 0 ? cur / dur : 0;
        curL.text = Fmt(cur);
        remL.text = [@"-" stringByAppendingString:Fmt(MAX(0, dur - cur))];
        knob.hidden = !_scrub;
    }
    frac = MAX(0, MIN(1, frac));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    barFill.frame = CGRectMake(0, 0, W * frac, H);
    fillG.frame = barFill.bounds;
    [CATransaction commit];
    knob.center = CGPointMake(CGRectGetMinX(barBg.frame) + W * frac, CGRectGetMidY(barBg.frame));
}
@end

#pragma mark Cover Flow

@interface CFEntry : NSObject
@property (nonatomic, copy) NSString *title, *artist;
@property (nonatomic, strong) NSArray<Track *> *tracks;
@end
@implementation CFEntry
@end

static const CGFloat kCFSize = 122;

@interface CFCover : UIView
@property (nonatomic) NSInteger entryIndex;
@property (nonatomic) BOOL requested;
- (void)setArt:(UIImage *)i;
@end

@implementation CFCover {
    UIImageView *img, *refl;
    UILabel *ph;
}
- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 0, kCFSize, kCFSize * 1.5)];
    _entryIndex = -1;
    UIColor *grey = [UIColor colorWithWhite:0.84 alpha:1];
    img = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, kCFSize, kCFSize)];
    img.contentMode = UIViewContentModeScaleAspectFill;
    img.clipsToBounds = YES;
    img.backgroundColor = grey;
    [self addSubview:img];
    ph = [[UILabel alloc] initWithFrame:img.bounds];
    ph.text = @"\u266A"; ph.font = [UIFont systemFontOfSize:48]; ph.textAlignment = NSTextAlignmentCenter; ph.textColor = [UIColor colorWithWhite:0.62 alpha:1];
    [img addSubview:ph];
    // reflection: flipped copy of the lower half, fading out
    UIView *rb = [[UIView alloc] initWithFrame:CGRectMake(0, kCFSize + 1, kCFSize, kCFSize * 0.5)];
    rb.clipsToBounds = YES;
    refl = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, kCFSize, kCFSize)];
    refl.contentMode = UIViewContentModeScaleAspectFill;
    refl.clipsToBounds = YES;
    refl.backgroundColor = grey;
    refl.transform = CGAffineTransformMakeScale(1, -1);
    [rb addSubview:refl];
    CAGradientLayer *m = [CAGradientLayer layer];
    m.frame = rb.bounds;
    m.colors = @[(id)[UIColor colorWithWhite:1 alpha:0.5].CGColor, (id)[UIColor colorWithWhite:1 alpha:0].CGColor];
    rb.layer.mask = m;
    [self addSubview:rb];
    return self;
}
- (void)setArt:(UIImage *)i {
    img.image = i;
    refl.image = i;
    ph.hidden = (i != nil);
}
@end

// Only about 9 covers exist at any time (the selected one and its neighbours) and they are recycled,
// so the library size does not matter.
@interface CoverFlowView : UIView
@property (nonatomic, strong) NSArray<CFEntry *> *entries;
@property (nonatomic) NSInteger index;
- (void)reload;
- (void)moveBy:(NSInteger)d;
- (CFEntry *)selected;
@end

@implementation CoverFlowView {
    UIView *stage;
    NSMutableDictionary<NSNumber *, CFCover *> *live;
    NSMutableArray<CFCover *> *pool;
    UILabel *titleL, *artistL;
}
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    self.backgroundColor = [UIColor whiteColor];
    self.clipsToBounds = YES;
    live = [NSMutableDictionary new];
    pool = [NSMutableArray new];
    stage = [[UIView alloc] initWithFrame:CGRectMake(0, 0, f.size.width, 150)];
    CATransform3D persp = CATransform3DIdentity;
    persp.m34 = -1.0 / 520.0;
    stage.layer.sublayerTransform = persp;
    [self addSubview:stage];
    titleL = [[UILabel alloc] initWithFrame:CGRectMake(10, 152, f.size.width - 20, 22)];
    titleL.font = [UIFont boldSystemFontOfSize:16]; titleL.textAlignment = NSTextAlignmentCenter; titleL.textColor = [UIColor blackColor];
    artistL = [[UILabel alloc] initWithFrame:CGRectMake(10, 174, f.size.width - 20, 20)];
    artistL.font = [UIFont boldSystemFontOfSize:14]; artistL.textAlignment = NSTextAlignmentCenter; artistL.textColor = [UIColor colorWithWhite:0.38 alpha:1];
    [self addSubview:titleL]; [self addSubview:artistL];
    return self;
}

- (CFEntry *)selected { return (_index >= 0 && _index < (NSInteger)_entries.count) ? _entries[_index] : nil; }

- (void)reload {
    // one entry per album; songs without an album tag are shown on their own
    NSMutableDictionary<NSString *, NSMutableArray<Track *> *> *g = [NSMutableDictionary new];
    NSMutableArray<NSString *> *order = [NSMutableArray new];
    NSMutableArray<CFEntry *> *out = [NSMutableArray new];
    for (Track *t in [Engine shared].tracks) {
        if (t.album.length) {
            NSString *k = t.album.lowercaseString;
            if (!g[k]) { g[k] = [NSMutableArray new]; [order addObject:k]; }
            [g[k] addObject:t];
        } else {
            CFEntry *e = [CFEntry new];
            e.title = t.title; e.artist = t.artist; e.tracks = @[t];
            [out addObject:e];
        }
    }
    for (NSString *k in order) {
        NSArray<Track *> *tr = g[k];
        CFEntry *e = [CFEntry new];
        e.title = tr.firstObject.album;
        NSString *a = tr.firstObject.artist;
        for (Track *t in tr) if (![t.artist isEqualToString:a]) { a = @"Various Artists"; break; }
        e.artist = a;
        e.tracks = tr;
        [out addObject:e];
    }
    [out sortUsingComparator:^NSComparisonResult(CFEntry *x, CFEntry *y) {
        NSComparisonResult r = [x.artist localizedCaseInsensitiveCompare:y.artist];
        return r != NSOrderedSame ? r : [x.title localizedCaseInsensitiveCompare:y.title];
    }];
    _entries = out;
    _index = MAX(0, MIN(_index, (NSInteger)out.count - 1));
    for (NSNumber *k in [live.allKeys copy]) { CFCover *c = live[k]; c.hidden = YES; c.entryIndex = -1; [pool addObject:c]; }
    [live removeAllObjects];
    [self rebuild:NO];
}

- (void)moveBy:(NSInteger)d {
    NSInteger ni = MAX(0, MIN((NSInteger)_entries.count - 1, _index + d));
    if (ni == _index) return;
    _index = ni;
    [self rebuild:YES];
    [Clicker tick];
}

- (void)place:(CFCover *)c offset:(NSInteger)k {
    CATransform3D t = CATransform3DIdentity;
    if (k != 0) {
        CGFloat sign = k > 0 ? 1 : -1;
        t = CATransform3DTranslate(t, sign * (70 + (labs(k) - 1) * 41), 0, 0);
        t = CATransform3DRotate(t, (k < 0 ? 1 : -1) * (62.0 * M_PI / 180.0), 0, 1, 0);
    }
    c.layer.transform = t;
    c.layer.zPosition = -(CGFloat)labs(k) * 2.0;
    c.alpha = labs(k) <= 3 ? 1 : 0;
}

- (void)rebuild:(BOOL)animated {
    NSInteger n = _entries.count;
    CFEntry *cur = [self selected];
    titleL.text = cur ? cur.title : @"No songs";
    artistL.text = cur ? (cur.artist.length ? cur.artist : @"Unknown Artist") : @"";
    NSInteger lo = MAX(0, _index - 4), hi = MIN(n - 1, _index + 4);
    for (NSNumber *k in [live.allKeys copy]) {
        if (k.integerValue < lo || k.integerValue > hi) {
            CFCover *c = live[k];
            [live removeObjectForKey:k];
            c.hidden = YES; c.entryIndex = -1;
            [pool addObject:c];
        }
    }
    for (NSInteger i = lo; i <= hi; i++) {
        if (live[@(i)]) continue;
        CFCover *c = pool.lastObject;
        if (c) [pool removeLastObject];
        else { c = [CFCover new]; [stage addSubview:c]; }
        c.hidden = NO;
        c.entryIndex = i;
        c.requested = NO;
        [c setArt:nil];
        live[@(i)] = c;
        [UIView performWithoutAnimation:^{
            c.center = CGPointMake(stage.bounds.size.width / 2, 14 + kCFSize * 0.75);
            [self place:c offset:i - self->_index];
        }];
    }
    void (^apply)(void) = ^{
        for (NSNumber *k in self->live) [self place:self->live[k] offset:k.integerValue - self->_index];
    };
    if (animated) [UIView animateWithDuration:0.22 delay:0 options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState) animations:apply completion:nil];
    else apply();
    CFCover *mid = live[@(_index)];
    if (mid && !mid.requested) { mid.requested = YES; [self loadArt:mid]; }
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(loadVisible) object:nil];
    [self performSelector:@selector(loadVisible) withObject:nil afterDelay:0.1];
}

// neighbours load a moment after the wheel stops, so spinning fast never queues up work
- (void)loadVisible {
    for (NSNumber *k in live) {
        CFCover *c = live[k];
        if (!c.requested) { c.requested = YES; [self loadArt:c]; }
    }
}

- (void)loadArt:(CFCover *)c {
    NSInteger i = c.entryIndex;
    if (i < 0 || i >= (NSInteger)_entries.count) return;
    [self tryArt:_entries[i].tracks from:0 cover:c index:i];
}

- (void)tryArt:(NSArray<Track *> *)tracks from:(NSInteger)j cover:(CFCover *)c index:(NSInteger)i {
    if (j >= MIN(3, (NSInteger)tracks.count)) return;
    [[Engine shared] artForPath:tracks[j].path maxDim:200 done:^(UIImage *img) {
        if (c.entryIndex != i) return;
        if (img) [c setArt:img];
        else [self tryArt:tracks from:j + 1 cover:c index:i];
    }];
}
@end

#pragma mark iPod screen controller

@interface IPodVC : UIViewController <WheelDelegate, UITableViewDataSource, UITableViewDelegate>
@end

@implementation IPodVC {
    UIView *bodyV, *bezelV, *lcd, *content, *header, *scrollTrack, *scrollThumb;
    CAGradientLayer *bodyGrad, *headGrad;
    UILabel *titleL;
    IconView *playInd;
    BatteryView *battery;
    UITableView *listT;
    IPodNPView *np;
    CoverFlowView *cf;
    WheelView *wheel;
    UIButton *closeB;
    MPVolumeView *volView;
    NSMutableArray<IPodScreen *> *stack;
    NSTimer *seekTimer;
    BOOL scrubMode;
    NSTimeInterval lastRot, lastVolT;
    NSInteger holdN;
    float vol;
}

- (UIStatusBarStyle)preferredStatusBarStyle { return [self darkTheme] ? UIStatusBarStyleLightContent : UIStatusBarStyleDefault; }
- (BOOL)darkTheme { return [[NSUserDefaults standardUserDefaults] integerForKey:@"ipodTheme"] == 1; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    stack = [NSMutableArray new];

    bodyV = [UIView new];
    bodyV.clipsToBounds = YES;
    bodyGrad = [CAGradientLayer layer];
    [bodyV.layer addSublayer:bodyGrad];
    [self.view addSubview:bodyV];
    bezelV = [UIView new];
    bezelV.backgroundColor = [UIColor blackColor];
    [bodyV addSubview:bezelV];

    lcd = [UIView new];
    lcd.backgroundColor = [UIColor whiteColor];
    lcd.clipsToBounds = YES;
    lcd.layer.cornerRadius = 12;
    [bezelV addSubview:lcd];
    content = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 240)];
    content.backgroundColor = [UIColor whiteColor];
    [lcd addSubview:content];

    header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 24)];
    headGrad = [CAGradientLayer layer];
    headGrad.colors = @[(id)[UIColor colorWithWhite:0.97 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.78 alpha:1].CGColor];
    headGrad.frame = header.bounds;
    [header.layer addSublayer:headGrad];
    UIView *hl = [[UIView alloc] initWithFrame:CGRectMake(0, 23, 320, 1)];
    hl.backgroundColor = [UIColor colorWithWhite:0.55 alpha:1];
    [header addSubview:hl];
    titleL = [[UILabel alloc] initWithFrame:CGRectMake(12, 0, 200, 24)];
    titleL.font = [UIFont boldSystemFontOfSize:17]; titleL.textAlignment = NSTextAlignmentLeft; titleL.textColor = [UIColor blackColor];
    [header addSubview:titleL];
    playInd = [IconView icon:IconPlay];
    playInd.color = [UIColor colorWithRed:0.18 green:0.52 blue:0.96 alpha:1];
    playInd.frame = CGRectMake(320 - 8 - 26 - 8 - 14, 5, 14, 14);
    [header addSubview:playInd];
    battery = [[BatteryView alloc] initWithFrame:CGRectMake(320 - 8 - 26, 7, 26, 11)];
    [header addSubview:battery];

    listT = [[UITableView alloc] initWithFrame:CGRectMake(0, 24, 320, 216) style:UITableViewStylePlain];
    listT.dataSource = self; listT.delegate = self;
    listT.rowHeight = 22;
    listT.separatorStyle = UITableViewCellSeparatorStyleNone;
    listT.scrollEnabled = NO;
    listT.userInteractionEnabled = NO;
    listT.showsVerticalScrollIndicator = NO;
    listT.backgroundColor = [UIColor whiteColor];
    listT.estimatedRowHeight = 0;
    [content addSubview:listT];
    np = [[IPodNPView alloc] initWithFrame:CGRectMake(0, 24, 320, 216)];
    np.hidden = YES;
    [content addSubview:np];
    cf = [[CoverFlowView alloc] initWithFrame:CGRectMake(0, 24, 320, 216)];
    cf.hidden = YES;
    [content addSubview:cf];
    scrollTrack = [[UIView alloc] initWithFrame:CGRectMake(311, 29, 5, 206)];
    scrollTrack.backgroundColor = [UIColor colorWithWhite:0 alpha:0.08];
    scrollTrack.layer.cornerRadius = 2.5;
    scrollTrack.userInteractionEnabled = NO;
    scrollThumb = [UIView new];
    scrollThumb.backgroundColor = [UIColor colorWithWhite:0.45 alpha:0.9];
    scrollThumb.layer.cornerRadius = 2.5;
    [scrollTrack addSubview:scrollThumb];
    [content addSubview:header];
    [content addSubview:scrollTrack];

    wheel = [WheelView new];
    wheel.delegate = self;
    [bodyV addSubview:wheel];

    closeB = IconBtn(self.view, IconChevDown, self, @selector(closeTap));
    TintBtn(closeB, WHITEA(0.7));

    volView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-400, -400, 120, 40)];
    volView.alpha = 0.01;
    [self.view addSubview:volView];
    vol = [AVAudioSession sharedInstance].outputVolume;

    [stack addObject:[self rootScreen]];
    if ([Engine shared].current) [stack addObject:[self nowPlayingScreen]];
    [self applyTheme];
    [self showTop];
    for (NSString *n in @[kTrack, kPlay, kLib])
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(engineChanged) name:n object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onTick) name:kTick object:nil];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [seekTimer invalidate]; seekTimer = nil;
}

- (void)applyTheme {
    BOOL dark = [self darkTheme];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    bodyGrad.colors = dark
        ? @[(id)[UIColor colorWithWhite:0.20 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.05 alpha:1].CGColor]
        : @[(id)[UIColor colorWithWhite:0.93 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.68 alpha:1].CGColor];
    [CATransaction commit];
    bezelV.backgroundColor = dark ? [UIColor colorWithWhite:0.02 alpha:1] : [UIColor colorWithWhite:0.52 alpha:1];
    TintBtn(closeB, dark ? WHITEA(0.7) : [UIColor colorWithWhite:0.33 alpha:1]);
    wheel.dark = dark;
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat top = MAX(self.view.safeAreaInsets.top, 20), bot = self.view.safeAreaInsets.bottom;
    bodyV.frame = self.view.bounds;
    bodyGrad.frame = bodyV.bounds;
    PlaceBtn(closeB, CGRectMake(W / 2 - 40, top + 2, 80, 40), 10);
    // screen: nearly full width, 4:3, grey frame
    CGFloat pad = 4;
    CGFloat bezelW = W - 56;
    CGFloat lcdW = bezelW - 2 * pad, lcdH = lcdW * 0.75;
    CGFloat bezelY = top + 50;
    bezelV.frame = CGRectMake(28, bezelY, bezelW, lcdH + 2 * pad);
    bezelV.layer.cornerRadius = 16;
    lcd.transform = CGAffineTransformIdentity;
    lcd.bounds = CGRectMake(0, 0, 320, 240);
    lcd.center = CGPointMake(CGRectGetMidX(bezelV.bounds), CGRectGetMidY(bezelV.bounds));
    lcd.transform = CGAffineTransformMakeScale(lcdW / 320.0, lcdW / 320.0);
    // wheel: large, in the lower part of the screen
    CGFloat rem = H - bot - CGRectGetMaxY(bezelV.frame);
    CGFloat d = MIN(W * 0.70, rem * 0.82);
    CGFloat cy = CGRectGetMaxY(bezelV.frame) + rem * 0.54;
    wheel.frame = CGRectMake((W - d) / 2, cy - d / 2, d, d);
}

#pragma mark screens

- (IPodItem *)item:(NSString *)t chev:(BOOL)c value:(NSString *)v action:(void (^)(IPodVC *))a {
    IPodItem *it = [IPodItem new];
    it.text = t; it.chevron = c; it.value = v;
    __weak IPodVC *ws = self;
    it.action = ^{ IPodVC *s = ws; if (s && a) a(s); };
    return it;
}

- (IPodScreen *)screen:(NSString *)title items:(NSArray<IPodItem *> *)items {
    IPodScreen *s = [IPodScreen new];
    s.title = title; s.items = items;
    return s;
}

- (IPodScreen *)rootScreen {
    IPodScreen *s = [IPodScreen new];
    s.title = @"iPod";
    __weak IPodVC *ws = self;
    s.rebuild = ^NSArray<IPodItem *> *{ return [ws rootItems]; };
    s.items = s.rebuild();
    return s;
}

- (NSArray<IPodItem *> *)rootItems {
    NSMutableArray *a = [NSMutableArray new];
    [a addObject:[self item:@"Music" chev:YES value:nil action:^(IPodVC *v) { [v push:[v musicScreen]]; }]];
    [a addObject:[self item:@"Cover Flow" chev:YES value:nil action:^(IPodVC *v) { [v push:[v coverFlowScreen]]; }]];
    [a addObject:[self item:@"Shuffle Songs" chev:NO value:nil action:^(IPodVC *v) { [v shuffleAll]; }]];
    [a addObject:[self item:@"Settings" chev:YES value:nil action:^(IPodVC *v) { [v push:[v settingsScreen]]; }]];
    if ([Engine shared].current)
        [a addObject:[self item:@"Now Playing" chev:YES value:nil action:^(IPodVC *v) { [v push:[v nowPlayingScreen]]; }]];
    return a;
}

- (IPodScreen *)nowPlayingScreen {
    IPodScreen *s = [IPodScreen new];
    s.title = @"Now Playing"; s.nowPlaying = YES;
    return s;
}

- (IPodScreen *)coverFlowScreen {
    IPodScreen *s = [IPodScreen new];
    s.title = @"Cover Flow"; s.coverFlow = YES;
    return s;
}

- (void)openCoverFlowSelection {
    CFEntry *e = [cf selected];
    if (!e) return;
    if (e.tracks.count == 1) {
        [[Engine shared] playTrack:e.tracks[0]];
        [self push:[self nowPlayingScreen]];
    } else {
        [self push:[self songsScreen:e.title tracks:e.tracks]];
    }
}

- (IPodScreen *)musicScreen {
    NSArray *items = @[
        [self item:@"Recently Played" chev:YES value:nil action:^(IPodVC *v) { [v push:[v songsScreen:@"Recently Played" tracks:[[Engine shared] recentTracks]]]; }],
        [self item:@"Most Played" chev:YES value:nil action:^(IPodVC *v) { [v push:[v songsScreen:@"Most Played" tracks:[[Engine shared] mostPlayed]]]; }],
        [self item:@"Favorites" chev:YES value:nil action:^(IPodVC *v) { [v push:[v songsScreen:@"Favorites" tracks:[[Engine shared] favoriteTracks]]]; }],
        [self item:@"Artists" chev:YES value:nil action:^(IPodVC *v) { [v push:[v groupScreen:@"Artists" byAlbum:NO]]; }],
        [self item:@"Albums" chev:YES value:nil action:^(IPodVC *v) { [v push:[v groupScreen:@"Albums" byAlbum:YES]]; }],
        [self item:@"Songs" chev:YES value:nil action:^(IPodVC *v) {
            NSArray *sorted = [[Engine shared].tracks sortedArrayUsingComparator:^NSComparisonResult(Track *a, Track *b) { return [a.title localizedCaseInsensitiveCompare:b.title]; }];
            [v push:[v songsScreen:@"Songs" tracks:sorted]];
        }]
    ];
    return [self screen:@"Music" items:items];
}

- (IPodScreen *)songsScreen:(NSString *)title tracks:(NSArray<Track *> *)tracks {
    NSMutableArray *items = [NSMutableArray new];
    for (Track *t in tracks) {
        [items addObject:[self item:t.title chev:NO value:nil action:^(IPodVC *v) {
            [[Engine shared] playTrack:t];
            [v push:[v nowPlayingScreen]];
        }]];
    }
    if (!items.count) [items addObject:[self item:@"No songs" chev:NO value:nil action:nil]];
    return [self screen:title items:items];
}

- (IPodScreen *)groupScreen:(NSString *)title byAlbum:(BOOL)album {
    NSMutableDictionary<NSString *, NSMutableArray<Track *> *> *g = [NSMutableDictionary new];
    for (Track *t in [Engine shared].tracks) {
        NSString *k = album ? t.album : t.artist;
        if (!k.length) k = album ? @"Unknown Album" : @"Unknown Artist";
        if (!g[k]) g[k] = [NSMutableArray new];
        [g[k] addObject:t];
    }
    NSArray *keys = [g.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSMutableArray *items = [NSMutableArray new];
    for (NSString *k in keys) {
        NSArray *tr = g[k];
        [items addObject:[self item:k chev:YES value:nil action:^(IPodVC *v) { [v push:[v songsScreen:k tracks:tr]]; }]];
    }
    if (!items.count) [items addObject:[self item:@"Empty" chev:NO value:nil action:nil]];
    return [self screen:title items:items];
}

- (IPodScreen *)settingsScreen {
    IPodScreen *s = [IPodScreen new];
    s.title = @"Settings";
    __weak IPodVC *ws = self;
    s.rebuild = ^NSArray<IPodItem *> *{
        IPodVC *v = ws;
        Engine *e = [Engine shared];
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSString *hap = [Clicker hapticsSupported] ? ([Clicker hapticsOn] ? @"On" : @"Off") : @"Not supported";
        return @[
            [v item:@"Shuffle" chev:NO value:(e.shuffleOn ? @"Songs" : @"Off") action:^(IPodVC *x) { [Engine shared].shuffleOn = ![Engine shared].shuffleOn; [x settingsChanged]; }],
            [v item:@"Repeat" chev:NO value:(e.repeatMode == 0 ? @"Off" : (e.repeatMode == 1 ? @"All" : @"One")) action:^(IPodVC *x) { Engine *g = [Engine shared]; g.repeatMode = (g.repeatMode + 1) % 3; [x settingsChanged]; }],
            [v item:@"Sleep Timer" chev:NO value:(e.sleepMin ? [NSString stringWithFormat:@"%ld min", (long)e.sleepMin] : @"Off") action:^(IPodVC *x) { [[Engine shared] cycleSleep]; [x settingsChanged]; }],
            [v item:@"Clicker Sound" chev:NO value:([Clicker soundOn] ? @"On" : @"Off") action:^(IPodVC *x) { [[NSUserDefaults standardUserDefaults] setBool:![Clicker soundOn] forKey:@"ipodSound"]; [x settingsChanged]; }],
            [v item:@"Haptics" chev:NO value:hap action:^(IPodVC *x) { [[NSUserDefaults standardUserDefaults] setBool:![Clicker hapticsOn] forKey:@"ipodHaptics"]; [x settingsChanged]; }],
            [v item:@"Theme" chev:NO value:([d integerForKey:@"ipodTheme"] == 1 ? @"Black" : @"Silver") action:^(IPodVC *x) {
                NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
                [u setInteger:([u integerForKey:@"ipodTheme"] == 1 ? 0 : 1) forKey:@"ipodTheme"];
                [x applyTheme]; [x settingsChanged];
            }]
        ];
    };
    s.items = s.rebuild();
    return s;
}

- (void)settingsChanged { [self showTop]; }

- (void)shuffleAll {
    Engine *e = [Engine shared];
    if (!e.tracks.count) return;
    e.shuffleOn = YES;
    [e playIndex:arc4random_uniform((uint32_t)e.tracks.count) autoplay:YES];
    [self push:[self nowPlayingScreen]];
}

#pragma mark navigation

- (void)transition:(int)dir change:(void (^)(void))change {
    UIView *snap = [content snapshotViewAfterScreenUpdates:NO];
    snap.frame = content.frame;
    [lcd addSubview:snap];
    change();
    [self showTop];
    content.transform = CGAffineTransformMakeTranslation(dir * 320, 0);
    [UIView animateWithDuration:0.24 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->content.transform = CGAffineTransformIdentity;
        snap.transform = CGAffineTransformMakeTranslation(-dir * 320, 0);
    } completion:^(BOOL f) { [snap removeFromSuperview]; }];
}

- (void)push:(IPodScreen *)s {
    if (s.nowPlaying && stack.lastObject.nowPlaying) return;
    [self transition:1 change:^{ [self->stack addObject:s]; }];
}

- (void)pop {
    if (stack.count <= 1) return;
    [self transition:-1 change:^{ [self->stack removeLastObject]; }];
}

- (void)showTop {
    IPodScreen *s = stack.lastObject;
    if (s.rebuild) s.items = s.rebuild();
    titleL.text = s.title;
    listT.hidden = s.nowPlaying || s.coverFlow;
    np.hidden = !s.nowPlaying;
    cf.hidden = !s.coverFlow;
    scrollTrack.hidden = s.nowPlaying || s.coverFlow;
    if (s.coverFlow) { cf.index = s.sel; [cf reload]; s.sel = cf.index; }
    else if (s.nowPlaying) { scrubMode = NO; np.scrub = NO; [np refresh]; }
    else {
        [listT reloadData];
        if (s.sel < (NSInteger)s.items.count) {
            [listT layoutIfNeeded];
            [listT scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:s.sel inSection:0] atScrollPosition:UITableViewScrollPositionMiddle animated:NO];
        }
        [self updateScrollbar];
    }
    [self updateHeader];
}

- (void)updateHeader {
    Engine *e = [Engine shared];
    playInd.hidden = ([e current] == nil);
    playInd.type = e.isPlaying ? IconPlay : IconPause;
    [battery setNeedsDisplay];
}

- (void)updateScrollbar {
    IPodScreen *s = stack.lastObject;
    NSInteger n = s.items.count;
    CGFloat vis = 9.5;
    if (n <= vis) { scrollTrack.hidden = YES; return; }
    scrollTrack.hidden = s.nowPlaying;
    CGFloat H = scrollTrack.bounds.size.height;
    CGFloat th = MAX(16, H * vis / n);
    CGFloat y = (H - th) * ((CGFloat)s.sel / MAX(1, n - 1));
    scrollThumb.frame = CGRectMake(0, y, 5, th);
}

- (void)engineChanged {
    IPodScreen *s = stack.lastObject;
    if (s.rebuild) { s.items = s.rebuild(); [listT reloadData]; }
    if (s.nowPlaying) [np refresh];
    [self updateHeader];
}

- (void)onTick {
    if (stack.lastObject.nowPlaying && !scrubMode) [np update];
    else if (stack.lastObject.nowPlaying) [np update];
}

#pragma mark table

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return stack.lastObject.items.count; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    IPodCell *c = [tv dequeueReusableCellWithIdentifier:@"i"];
    if (!c) c = [[IPodCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"i"];
    IPodScreen *s = stack.lastObject;
    [c setItem:s.items[ip.row] selected:(ip.row == s.sel)];
    return c;
}

- (void)moveSel:(NSInteger)delta {
    IPodScreen *s = stack.lastObject;
    NSInteger n = s.items.count;
    if (!n || s.nowPlaying) return;
    NSInteger old = s.sel, ns = MAX(0, MIN(n - 1, old + delta));
    if (ns == old) return;
    s.sel = ns;
    NSMutableArray *rows = [NSMutableArray arrayWithObject:[NSIndexPath indexPathForRow:ns inSection:0]];
    [rows addObject:[NSIndexPath indexPathForRow:old inSection:0]];
    [UIView performWithoutAnimation:^{ [self->listT reloadRowsAtIndexPaths:rows withRowAnimation:UITableViewRowAnimationNone]; }];
    [listT scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:ns inSection:0] atScrollPosition:UITableViewScrollPositionNone animated:NO];
    [self updateScrollbar];
    [Clicker tick];
}

#pragma mark wheel

- (void)changeVolume:(CGFloat)d {
    NSTimeInterval now = CACurrentMediaTime();
    if (now - lastVolT > 3) vol = [AVAudioSession sharedInstance].outputVolume;
    lastVolT = now;
    vol = MAX(0, MIN(1, vol + d));
    UISlider *sl = nil;
    for (UIView *v in volView.subviews) if ([v isKindOfClass:[UISlider class]]) { sl = (UISlider *)v; break; }
    if (sl) [sl setValue:vol animated:NO]; else [Engine shared].player.volume = vol;
    np.volume = vol;
    [np showVolumeFor:1.8];
    [Clicker tick];
}

- (void)wheel:(WheelView *)w rotated:(NSInteger)steps {
    IPodScreen *s = stack.lastObject;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval dt = now - lastRot;
    lastRot = now;
    if (s.nowPlaying) {
        if (scrubMode) {
            Engine *e = [Engine shared];
            AVAudioPlayer *p = e.player;
            if (!p) return;
            NSTimeInterval t = MAX(0, MIN(p.duration - 0.5, p.currentTime + steps * 4.0));
            [e seek:t];
            [np update];
            [Clicker tick];
        } else {
            [self changeVolume:steps / 24.0];
        }
        return;
    }
    if (s.coverFlow) {
        NSInteger m = dt < 0.03 ? 3 : (dt < 0.06 ? 2 : 1);
        [cf moveBy:steps * m];
        s.sel = cf.index;
        return;
    }
    NSInteger mult = 1;
    if (s.items.count > 40) mult = dt < 0.03 ? 5 : (dt < 0.06 ? 3 : (dt < 0.1 ? 2 : 1));
    [self moveSel:steps * mult];
}

- (void)wheel:(WheelView *)w pressed:(NSInteger)button {
    Engine *e = [Engine shared];
    [Clicker press];
    switch (button) {
        case 0: [self pop]; break;
        case 1: [e prev]; break;
        case 2: [e next]; break;
        case 3:
            if (!e.player && e.tracks.count) [e playIndex:MAX(0, e.idx) autoplay:YES];
            else [e togglePlay];
            break;
        case 4: {
            IPodScreen *s = stack.lastObject;
            if (s.nowPlaying) { scrubMode = !scrubMode; np.scrub = scrubMode; }
            else if (s.coverFlow) [self openCoverFlowSelection];
            else if (s.sel < (NSInteger)s.items.count) {
                IPodItem *it = s.items[s.sel];
                if (it.action) it.action();
            }
            break;
        }
    }
}

- (void)wheel:(WheelView *)w holdBegan:(NSInteger)button {
    holdN = 0;
    [Clicker press];
    __weak IPodVC *ws = self;
    NSInteger dir = (button == 2) ? 1 : -1;
    seekTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        IPodVC *s = ws;
        if (!s) { [t invalidate]; return; }
        Engine *e = [Engine shared];
        AVAudioPlayer *p = e.player;
        if (!p) return;
        s->holdN++;
        NSTimeInterval step = MIN(6.0, 1.0 + s->holdN * 0.25);
        [e seek:MAX(0, MIN(p.duration - 0.5, p.currentTime + dir * step))];
    }];
}

- (void)wheelHoldEnded:(WheelView *)w { [seekTimer invalidate]; seekTimer = nil; }

- (void)closeTap { [self dismissViewControllerAnimated:YES completion:nil]; }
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

#pragma mark - Settings (own page)

@interface SettingsVC : UIViewController <UITableViewDataSource, UITableViewDelegate>
@end

@implementation SettingsVC {
    UITableView *table;
    UILabel *head;
    UIButton *closeB;
}
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1];
    head = [UILabel new];
    head.text = @"Settings"; head.font = [UIFont boldSystemFontOfSize:34]; head.textColor = [UIColor whiteColor];
    [self.view addSubview:head];
    table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleGrouped];
    table.backgroundColor = [UIColor clearColor];
    table.separatorColor = WHITEA(0.12);
    table.dataSource = self; table.delegate = self;
    [self.view addSubview:table];
    closeB = IconBtn(self.view, IconChevDown, self, @selector(closeTap));
    closeB.backgroundColor = WHITEA(0.14);
    closeB.layer.cornerRadius = 20;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat top = MAX(self.view.safeAreaInsets.top, 20);
    PlaceBtn(closeB, CGRectMake(W - 24 - 40, top + 10, 40, 40), 10);
    head.frame = CGRectMake(24, top + 12, W - 120, 40);
    table.frame = CGRectMake(0, top + 64, W, H - top - 64);
}
- (void)closeTap { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return s == 0 ? 2 : 3; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { return s == 0 ? @"PLAYER STYLE" : @"IPOD STYLE"; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return s == 0 ? @"The player opens in this style when you tap the mini player or Play. Default is the standard media control; iPod replaces it with the click wheel player."
                  : @"Theme, click sound and haptics for the iPod style. Haptics need an iPhone with a Taptic Engine.";
}
- (void)tableView:(UITableView *)tv willDisplayHeaderView:(UIView *)v forSection:(NSInteger)s {
    if ([v isKindOfClass:[UITableViewHeaderFooterView class]]) ((UITableViewHeaderFooterView *)v).textLabel.textColor = WHITEA(0.5);
}
- (void)tableView:(UITableView *)tv willDisplayFooterView:(UIView *)v forSection:(NSInteger)s {
    if ([v isKindOfClass:[UITableViewHeaderFooterView class]]) ((UITableViewHeaderFooterView *)v).textLabel.textColor = WHITEA(0.45);
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    c.backgroundColor = WHITEA(0.09);
    c.textLabel.textColor = [UIColor whiteColor];
    c.textLabel.font = [UIFont systemFontOfSize:17];
    c.detailTextLabel.textColor = WHITEA(0.55);
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (ip.section == 0) {
        c.textLabel.text = ip.row == 0 ? @"Default" : @"iPod";
        BOOL on = ([d integerForKey:@"playerStyle"] == ip.row);
        c.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        c.tintColor = [UIColor whiteColor];
    } else if (ip.row == 0) {
        c.textLabel.text = @"Theme";
        c.detailTextLabel.text = [d integerForKey:@"ipodTheme"] == 1 ? @"Black" : @"Silver";
    } else {
        BOOL sound = (ip.row == 1);
        c.textLabel.text = sound ? @"Click sound" : @"Haptics";
        UISwitch *sw = [UISwitch new];
        sw.on = sound ? [Clicker soundOn] : [Clicker hapticsOn];
        sw.tag = sound ? 1 : 2;
        [sw addTarget:self action:@selector(switched:) forControlEvents:UIControlEventValueChanged];
        if (!sound && ![Clicker hapticsSupported]) { sw.enabled = NO; sw.on = NO; c.detailTextLabel.text = @"Not supported"; }
        c.accessoryView = sw;
    }
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (ip.section == 0) {
        [d setInteger:ip.row forKey:@"playerStyle"];
        [tv reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
    } else if (ip.row == 0) {
        [d setInteger:([d integerForKey:@"ipodTheme"] == 1 ? 0 : 1) forKey:@"ipodTheme"];
        [tv reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
    }
}
- (void)switched:(UISwitch *)sw {
    [[NSUserDefaults standardUserDefaults] setBool:sw.on forKey:(sw.tag == 1 ? @"ipodSound" : @"ipodHaptics")];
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
    BOOL ipod = ([[NSUserDefaults standardUserDefaults] integerForKey:@"playerStyle"] == 1);
    UIViewController *p = ipod ? (UIViewController *)[IPodVC new] : (UIViewController *)[PlayerVC new];
    p.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)showSettings {
    if (self.presentedViewController) return;
    SettingsVC *v = [SettingsVC new];
    v.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:v animated:YES completion:nil];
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
