// FeigeFloat.m — 提词器 13.2.3 悬浮提词扩展（画中画实现）
// 1) App 内加一个可拖动的「浮」按钮
// 2) 点它 → 选稿子 → 系统画中画把稿子浮在任意 App / 桌面上
// 3) 直接读 App 自己的稿子库（Core Data 的 sqlite），超长稿子也能读
// 依赖：iOS 15+；Info.plist 需带 UIBackgroundModes = audio（打包时补上）

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <Speech/Speech.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <sqlite3.h>
#import <objc/runtime.h>

static const CGFloat kVideoW = 1280.0;
static const CGFloat kVideoH = 720.0;
static const CGFloat kMargin = 36.0;

static void FFUpdateFloatSwitch(BOOL on);
static void FFShowMenu(void);

#pragma mark - 基础工具

static UIWindow *FFKeyWindow(void) {
    UIApplication *app = UIApplication.sharedApplication;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow && !w.hidden && w.alpha > 0.01) return w;
        }
    }
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (!w.hidden && w.alpha > 0.01) return w;
        }
    }
    return app.windows.firstObject;
}

static UIViewController *FFTopVC(void) {
    UIViewController *vc = FFKeyWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void FFAlert(NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [FFTopVC() presentViewController:a animated:YES completion:nil];
}

#pragma mark - 读稿子

static NSString *FFFindStore(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *root = dirs.firstObject ?: NSTemporaryDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *best = nil;
    unsigned long long bestSize = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
    for (NSString *rel in en) {
        if (![rel.pathExtension.lowercaseString isEqualToString:@"sqlite"]) continue;
        NSString *full = [root stringByAppendingPathComponent:rel];
        unsigned long long sz = [[fm attributesOfItemAtPath:full error:nil] fileSize];
        if (sz > bestSize) { bestSize = sz; best = full; }
    }
    return best;
}

static NSArray<NSDictionary *> *FFLoadScripts(void) {
    NSString *src = FFFindStore();
    if (!src) return @[];

    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ffp_db"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dst = [dir stringByAppendingPathComponent:src.lastPathComponent];
    [fm removeItemAtPath:dst error:nil];
    [fm removeItemAtPath:[dst stringByAppendingString:@"-wal"] error:nil];
    [fm removeItemAtPath:[dst stringByAppendingString:@"-shm"] error:nil];
    [fm copyItemAtPath:src toPath:dst error:nil];
    for (NSString *sfx in @[@"-wal", @"-shm"]) {
        NSString *s = [src stringByAppendingString:sfx];
        if ([fm fileExistsAtPath:s]) [fm copyItemAtPath:s toPath:[dst stringByAppendingString:sfx] error:nil];
    }

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dst.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return @[];
    }

    NSMutableArray<NSString *> *tables = [NSMutableArray array];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const char *n = (const char *)sqlite3_column_text(st, 0);
            if (n) [tables addObject:[NSString stringWithUTF8String:n]];
        }
    }
    sqlite3_finalize(st);

    NSString *table = nil;
    for (NSString *t in tables) {
        if ([t.uppercaseString containsString:@"SCRIPT"]) { table = t; break; }
    }
    if (!table) { sqlite3_close(db); return @[]; }

    NSString *colText = nil, *colTitle = nil, *colOpen = nil;
    NSString *q0 = [NSString stringWithFormat:@"PRAGMA table_info(%@)", table];
    if (sqlite3_prepare_v2(db, q0.UTF8String, -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const char *n = (const char *)sqlite3_column_text(st, 1);
            if (!n) continue;
            NSString *c = [NSString stringWithUTF8String:n];
            NSString *u = c.uppercaseString;
            if ([u isEqualToString:@"ZTEXT"]) colText = c;
            else if ([u isEqualToString:@"ZTITLE"]) colTitle = c;
            else if ([u containsString:@"OPENED"]) colOpen = c;
        }
    }
    sqlite3_finalize(st);
    if (!colText) { sqlite3_close(db); return @[]; }

    NSMutableString *q = [NSMutableString stringWithFormat:@"SELECT %@", colText];
    if (colTitle) [q appendFormat:@", %@", colTitle];
    [q appendFormat:@" FROM %@ WHERE %@ IS NOT NULL", table, colText];
    if (colOpen) [q appendFormat:@" ORDER BY %@ DESC", colOpen];

    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    if (sqlite3_prepare_v2(db, q.UTF8String, -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *txt = sqlite3_column_text(st, 0);
            if (!txt) continue;
            NSString *text = [NSString stringWithUTF8String:(const char *)txt];
            if (!text.length) continue;
            NSString *title = @"未命名";
            if (colTitle) {
                const unsigned char *tt = sqlite3_column_text(st, 1);
                if (tt) title = [NSString stringWithUTF8String:(const char *)tt];
            }
            [out addObject:@{@"title": title ?: @"未命名", @"text": text}];
            if (out.count >= 100) break;
        }
    }
    sqlite3_finalize(st);
    sqlite3_close(db);
    return out;
}

#pragma mark - 自带稿库（导入的 Word/TXT，带颜色）

extern void FFPresentImportFlow(void);

static NSString *FFDocDir(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *dir = [docs stringByAppendingPathComponent:@"FeigeFloat"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static void FFSaveDoc(NSAttributedString *attr, NSString *name) {
    NSString *safe = [name stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSString *path = [FFDocDir() stringByAppendingPathComponent:[safe stringByAppendingPathExtension:@"arch"]];
    NSError *e = nil;
    NSData *d = [NSKeyedArchiver archivedDataWithRootObject:attr requiringSecureCoding:NO error:&e];
    if (d) [d writeToFile:path atomically:YES];
}

static NSArray<NSDictionary *> *FFLoadStoredDocs(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSString *dir = FFDocDir();
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    NSArray *sorted = [files sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [a compare:b];
    }];
    for (NSString *f in sorted) {
        if (![f.pathExtension.lowercaseString isEqualToString:@"arch"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:f];
        NSData *d = [NSData dataWithContentsOfFile:full];
        if (!d) continue;
        id obj = nil;
        @try {
            obj = [NSKeyedUnarchiver unarchiveObjectWithData:d];
        } @catch (__unused NSException *ex) {
            obj = nil;
        }
        if (![obj isKindOfClass:[NSAttributedString class]]) continue;
        NSAttributedString *a = obj;
        if (!a.length) continue;
        [out addObject:@{ @"title": f.stringByDeletingPathExtension ?: @"导入稿", @"text": a.string ?: @"", @"attr": a, @"mine": @YES }];
    }
    return out;
}

static NSArray<NSDictionary *> *FFLoadAllDocs(void) {
    NSMutableArray *all = [NSMutableArray arrayWithArray:FFLoadStoredDocs()];
    [all addObjectsFromArray:FFLoadScripts()];
    return all;
}

#pragma mark - 悬浮提词（画中画）

@interface FFPrompter : NSObject <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate>
@property (nonatomic, strong) AVSampleBufferDisplayLayer *layer;
@property (nonatomic, strong) AVPictureInPictureController *pip;
@property (nonatomic, strong) UIView *host;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, strong) NSAttributedString *content;
@property (nonatomic, strong) NSArray<NSAttributedString *> *paragraphs;
@property (nonatomic, strong) NSArray<NSNumber *> *paraStarts;
@property (nonatomic, strong) NSArray<NSNumber *> *paraHeights;
@property (nonatomic, strong) NSArray<NSNumber *> *paraTops;
@property (nonatomic, strong) NSArray<NSNumber *> *paraNormStarts;
@property (nonatomic, assign) BOOL voicePaused;
@property (nonatomic, copy) NSString *plainNorm;
@property (nonatomic, assign) NSUInteger *normMap;
@property (nonatomic, assign) NSUInteger normCount;
@property (nonatomic, assign) NSUInteger voiceCursor;
@property (nonatomic, assign) CGFloat targetOffset;
@property (nonatomic, assign) CGFloat velocity;
@property (nonatomic, assign) CVPixelBufferRef pb;
@property (nonatomic, assign) CMVideoFormatDescriptionRef fdesc;
@property (nonatomic, assign) CGContextRef bctx;
@property (nonatomic, assign) BOOL voiceMode;
@property (nonatomic, strong) id voice;
@property (nonatomic, assign) CGFloat totalHeight;
@property (nonatomic, assign) CGFloat offset;
@property (nonatomic, assign) CGFloat speed;
@property (nonatomic, assign) CGFloat fontSize;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, copy) NSString *title;
+ (instancetype)shared;
- (BOOL)startWithText:(NSString *)text title:(NSString *)title error:(NSError **)err;
- (BOOL)startWithAttributedText:(NSAttributedString *)attr title:(NSString *)title error:(NSError **)err;
- (void)stop;
- (BOOL)isActive;
- (void)applyVoiceMode:(BOOL)on;
- (BOOL)isVoiceMode;
@end

#pragma mark - 语音识别（跟读）

@interface FFVoice : NSObject
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) SFSpeechAudioBufferRecognitionRequest *request;
@property (nonatomic, strong) SFSpeechRecognitionTask *task;
@property (nonatomic, strong) SFSpeechRecognizer *recognizer;
@property (nonatomic, copy) void (^onText)(NSString *text);
@property (nonatomic, assign) BOOL running;
- (void)startWithHandler:(void (^)(NSString *text))handler;
- (void)stop;
@end

@implementation FFVoice

- (void)startWithHandler:(void (^)(NSString *))handler {
    self.onText = handler;
    if (!self.recognizer) {
        self.recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"zh-CN"]];
    }
    __weak typeof(self) ws = self;
    [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus st) {
        if (st != SFSpeechRecognizerAuthorizationStatusAuthorized) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSLog(@"[FeigeFloat] 语音识别未授权: %ld", (long)st);
            });
            return;
        }
        [AVAudioSession.sharedInstance requestRecordPermission:^(BOOL granted) {
            if (!granted) {
                NSLog(@"[FeigeFloat] 麦克风未授权");
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{ [ws begin]; });
        }];
    }];
}

- (void)begin {
    if (self.running) return;
    NSError *err = nil;
    AVAudioSession *s = AVAudioSession.sharedInstance;
    [s setCategory:AVAudioSessionCategoryPlayAndRecord
       withOptions:AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionAllowBluetooth
             error:&err];
    [s setActive:YES error:&err];

    self.engine = [AVAudioEngine new];
    AVAudioInputNode *input = self.engine.inputNode;
    AVAudioFormat *fmt = [input outputFormatForBus:0];
    if (!fmt) { NSLog(@"[FeigeFloat] 没有可用的麦克风输入格式"); return; }
    __weak typeof(self) ws = self;
    [input installTapOnBus:0 bufferSize:2048 format:fmt block:^(AVAudioPCMBuffer *buf, AVAudioTime *when) {
        FFVoice *me = ws;
        if (me.request) [me.request appendAudioPCMBuffer:buf];
    }];
    [self.engine prepare];
    if (![self.engine startAndReturnError:&err]) {
        NSLog(@"[FeigeFloat] 麦克风启动失败: %@", err);
        return;
    }
    self.running = YES;
    [self newTask];
}

- (void)newTask {
    if (!self.running) return;
    self.request = [[SFSpeechAudioBufferRecognitionRequest alloc] init];
    self.request.shouldReportPartialResults = YES;
    self.request.taskHint = SFSpeechRecognitionTaskHintDictation;
    if (self.recognizer.supportsOnDeviceRecognition && !self.recognizer.isAvailable) {
        self.request.requiresOnDeviceRecognition = YES;
    }

    __weak typeof(self) ws = self;
    self.task = [self.recognizer recognitionTaskWithRequest:self.request resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
        FFVoice *me = ws;
        if (!me.running) return;
        NSString *t = result.bestTranscription.formattedString;
        if (t.length) {
            void (^cb)(NSString *) = me.onText;
            dispatch_async(dispatch_get_main_queue(), ^{ if (cb) cb(t); });
        }
        if (error || result.isFinal) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (me.running) [me newTask];
            });
        }
    }];
}

- (void)stop {
    self.running = NO;
    [self.task cancel];
    self.task = nil;
    self.request = nil;
    if (self.engine) {
        [self.engine.inputNode removeTapOnBus:0];
        [self.engine stop];
        self.engine = nil;
    }
}

@end

static FFPrompter *gPrompter = nil;

@implementation FFPrompter
+ (instancetype)shared {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gPrompter = [FFPrompter new]; });
    return gPrompter;
}

- (void)dealloc {
    [self teardownBuffers];
    if (self.normMap) { free(self.normMap); self.normMap = NULL; }
}

- (instancetype)init {
    if ((self = [super init])) {
        _speed = 50.0;
        _fontSize = 62.0;
        _playing = YES;
        _running = NO;
        _voiceMode = YES;
    }
    return self;
}

#pragma mark 排版

- (NSAttributedString *)normalized:(NSAttributedString *)src {
    NSMutableAttributedString *m = [src mutableCopy];
    NSRange all = NSMakeRange(0, m.length);
    UIFont *base = [UIFont systemFontOfSize:self.fontSize weight:UIFontWeightSemibold];

    NSMutableArray<NSValue *> *toWhite = [NSMutableArray array];
    [m enumerateAttribute:NSForegroundColorAttributeName inRange:all options:0 usingBlock:^(UIColor *c, NSRange r, BOOL *stop) {
        if (!c) { [toWhite addObject:[NSValue valueWithRange:r]]; return; }
        CGFloat R = 0, G = 0, B = 0, A = 1;
        if (![c getRed:&R green:&G blue:&B alpha:&A]) {
            CGFloat W = 0;
            if ([c getWhite:&W alpha:&A]) { R = G = B = W; } else { R = G = B = 1; }
        }
        CGFloat lum = 0.299 * R + 0.587 * G + 0.114 * B;
        // 黑底上深色字看不见：太暗的统一提亮成白色，亮色（红/黄/蓝等）保留
        if (lum < 0.42) [toWhite addObject:[NSValue valueWithRange:r]];
    }];
    for (NSValue *v in toWhite) {
        [m addAttribute:NSForegroundColorAttributeName value:UIColor.whiteColor range:v.rangeValue];
    }

    NSMutableArray<NSValue *> *fontRanges = [NSMutableArray array];
    [m enumerateAttribute:NSFontAttributeName inRange:all options:0 usingBlock:^(UIFont *f, NSRange r, BOOL *stop) {
        UIFontDescriptorSymbolicTraits tr = f ? f.fontDescriptor.symbolicTraits : 0;
        UIFont *nf = [UIFont systemFontOfSize:self.fontSize
                                       weight:(tr & UIFontDescriptorTraitBold) ? UIFontWeightBold : UIFontWeightSemibold];
        [m addAttribute:NSFontAttributeName value:nf range:r];
        [fontRanges addObject:[NSValue valueWithRange:r]];
    }];
    if (!fontRanges.count) [m addAttribute:NSFontAttributeName value:base range:all];

    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.lineSpacing = self.fontSize * 0.26;
    ps.paragraphSpacing = self.fontSize * 0.36;
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    [m addAttribute:NSParagraphStyleAttributeName value:ps range:all];
    return m;
}

static BOOL FFKeepChar(unichar c) {
    if (c >= 0x4E00 && c <= 0x9FFF) return YES;   // 汉字
    if (c >= 0x3400 && c <= 0x4DBF) return YES;
    if (c >= 0xFF01 && c <= 0xFF5E) return NO;    // 全角标点
    if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) return YES;
    return NO;
}

// 归一字：数字统一转成中文数字（“2026” 会被念成“二零二六”），近音近形字合并
static NSString *FFNormUnit(unichar c) {
    static NSString *digits[10] = {@"零", @"一", @"二", @"三", @"四", @"五", @"六", @"七", @"八", @"九"};
    if (c >= '0' && c <= '9') return digits[c - '0'];
    if (c < 128) return [NSString stringWithFormat:@"%c", (char)tolower((int)c)];
    switch (c) {
        case 0x5730: return @"的";   // 地
        case 0x5F97: return @"的";   // 得
        case 0x518D: return @"在";   // 再
        case 0x5979: return @"他";   // 她
        case 0x5B83: return @"他";   // 它
        case 0x54EA: return @"那";   // 哪
        case 0x4F5C: return @"做";   // 作
        case 0x5E10: return @"账";   // 帐
        default: break;
    }
    return [[NSString alloc] initWithCharacters:&c length:1];
}

- (void)layoutContent {
    CGFloat textW = kVideoW - kMargin * 2;
    NSString *plain = self.content.string ?: @"";

    NSMutableArray<NSAttributedString *> *paras = [NSMutableArray array];
    NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
    NSUInteger start = 0;
    for (NSUInteger i = 0; i <= plain.length; i++) {
        BOOL atEnd = (i == plain.length);
        if (!atEnd && [plain characterAtIndex:i] != '\n') continue;
        NSRange r = NSMakeRange(start, i - start);
        NSUInteger paraStart = start;
        start = i + 1;
        if (r.length == 0) {
            [paras addObject:[[NSAttributedString alloc] initWithString:@" "]];
            [starts addObject:@(paraStart)];
            continue;
        }
        NSAttributedString *sub = [self.content attributedSubstringFromRange:r];
        if (!sub) continue;
        if (sub.length <= 600) {
            [paras addObject:sub];
            [starts addObject:@(paraStart)];
        } else {
            NSUInteger k = 0;
            while (k < sub.length) {
                NSUInteger len = MIN((NSUInteger)600, sub.length - k);
                [paras addObject:[sub attributedSubstringFromRange:NSMakeRange(k, len)]];
                [starts addObject:@(paraStart + k)];
                k += len;
            }
        }
    }

    NSMutableArray<NSNumber *> *heights = [NSMutableArray arrayWithCapacity:paras.count];
    NSMutableArray<NSNumber *> *tops = [NSMutableArray arrayWithCapacity:paras.count];
    CGFloat y = 0;
    for (NSAttributedString *a in paras) {
        CGRect rc = [a boundingRectWithSize:CGSizeMake(textW, 100000)
                                    options:NSStringDrawingUsesLineFragmentOrigin
                                    context:nil];
        CGFloat h = ceil(rc.size.height) + self.fontSize * 0.36;
        [heights addObject:@(h)];
        [tops addObject:@(y)];
        y += h;
    }
    self.paragraphs = paras;
    self.paraStarts = starts;
    self.paraHeights = heights;
    self.paraTops = tops;
    self.totalHeight = y;

    // 归一化字符串 + 索引表（语音跟读匹配用）
    if (self.normMap) { free(self.normMap); self.normMap = NULL; self.normCount = 0; }
    NSUInteger n = plain.length;
    NSMutableData *norm = [NSMutableData dataWithCapacity:n];
    self.normMap = malloc(sizeof(NSUInteger) * MAX(n, (NSUInteger)1));
    NSUInteger cnt = 0;
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [plain characterAtIndex:i];
        if (!FFKeepChar(c)) continue;
        NSString *u = FFNormUnit(c);
        [norm appendData:[u dataUsingEncoding:NSUTF8StringEncoding]];
        (void)u;
        self.normMap[cnt++] = i;
    }
    self.normCount = cnt;
    self.plainNorm = [[NSString alloc] initWithData:norm encoding:NSUTF8StringEncoding] ?: @"";
    NSMutableArray *pns = [NSMutableArray arrayWithCapacity:self.paraStarts.count];
    for (NSNumber *s in self.paraStarts) {
        [pns addObject:@([self normIndexForOrig:s.unsignedIntegerValue])];
    }
    self.paraNormStarts = pns;
    self.voiceCursor = 0;
    self.targetOffset = 0;
}

- (NSUInteger)origIndexForNorm:(NSUInteger)ni {
    if (!self.normMap || !self.normCount) return 0;
    if (ni >= self.normCount) ni = self.normCount - 1;
    return self.normMap[ni];
}

- (NSUInteger)normIndexForOrig:(NSUInteger)oi {
    if (!self.normMap || !self.normCount) return 0;
    NSUInteger lo = 0, hi = self.normCount;
    while (lo < hi) {
        NSUInteger mid = (lo + hi) / 2;
        if (self.normMap[mid] < oi) lo = mid + 1;
        else hi = mid;
    }
    return (lo >= self.normCount) ? self.normCount - 1 : lo;
}

- (NSUInteger)paraIndexForOrig:(NSUInteger)oi {
    if (!self.paraStarts.count) return 0;
    NSUInteger lo = 0, hi = self.paraStarts.count - 1, ans = 0;
    while (lo <= hi) {
        NSUInteger mid = (lo + hi) / 2;
        if (self.paraStarts[mid].unsignedIntegerValue <= oi) { ans = mid; lo = mid + 1; }
        else { if (mid == 0) break; hi = mid - 1; }
    }
    return ans;
}

#pragma mark 渲染

- (void)renderFrame {
    if (!self.running || !self.layer) return;
    CGFloat textW = kVideoW - kMargin * 2;
    __block CGFloat top = kMargin - self.offset;
    __block NSArray *paras = self.paragraphs;
    __block NSArray *heights = self.paraHeights;
    __block NSArray *tops = self.paraTops;
    __block CGFloat viewH = kVideoH;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(kVideoW, kVideoH) format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor blackColor] setFill];
        UIRectFill(CGRectMake(0, 0, kVideoW, kVideoH));
        [UIColor.whiteColor setFill];
        for (NSUInteger i = 0; i < paras.count; i++) {
            CGFloat py = top + [tops[i] doubleValue];
            CGFloat ph = [heights[i] doubleValue];
            if (py + ph < -8) continue;
            if (py > viewH + 8) break;
            NSAttributedString *a = paras[i];
            [a drawWithRect:CGRectMake(kMargin, py, textW, ph)
                    options:NSStringDrawingUsesLineFragmentOrigin
                    context:nil];
        }
    }];

    if (!self.pb) {
        NSDictionary *attrs = @{ (id)kCVPixelBufferIOSurfacePropertiesKey : @{} };
        CVPixelBufferRef p = NULL;
        if (CVPixelBufferCreate(kCFAllocatorDefault, (size_t)kVideoW, (size_t)kVideoH,
                                kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &p) != kCVReturnSuccess) return;
        if (!p) return;
        self.pb = p;
        CVPixelBufferLockBaseAddress(p, 0);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        self.bctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(p), (size_t)kVideoW, (size_t)kVideoH,
                                          8, CVPixelBufferGetBytesPerRow(p), cs,
                                          kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(cs);
        CMVideoFormatDescriptionRef fd = NULL;
        CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, p, &fd);
        self.fdesc = fd;
    }

    if (self.bctx) {
        CGContextSetBlendMode(self.bctx, kCGBlendModeCopy);
        CGContextDrawImage(self.bctx, CGRectMake(0, 0, kVideoW, kVideoH), img.CGImage);
    }

    if (self.fdesc) {
        CMSampleTimingInfo timing;
        timing.duration = CMTimeMake(1, 60);
        timing.presentationTimeStamp = CMTimeMake((int64_t)(CACurrentMediaTime() * 600.0), 600);
        timing.decodeTimeStamp = kCMTimeInvalid;
        CMSampleBufferRef sb = NULL;
        CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, self.pb, self.fdesc, &timing, &sb);
        if (sb) {
            CFArrayRef attach = CMSampleBufferGetSampleAttachmentsArray(sb, YES);
            if (attach && CFArrayGetCount(attach) > 0) {
                CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attach, 0);
                CFDictionarySetValue(d, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
            }
            if (self.layer.readyForMoreMediaData) [self.layer enqueueSampleBuffer:sb];
            CFRelease(sb);
        }
    }
}

- (void)teardownBuffers {
    if (self.bctx) { CGContextRelease(self.bctx); self.bctx = NULL; }
    if (self.fdesc) { CFRelease(self.fdesc); self.fdesc = NULL; }
    if (self.pb) {
        CVPixelBufferUnlockBaseAddress(self.pb, 0);
        CVPixelBufferRelease(self.pb);
        self.pb = NULL;
    }
}

- (void)tick {
    if (self.voiceMode) {
        if (self.voicePaused) { [self renderFrame]; return; }
        CGFloat diff = self.targetOffset - self.offset;
        CGFloat want = diff * 0.10;
        CGFloat maxV = 26.0;
        if (want > maxV) want = maxV;
        if (want < -maxV) want = -maxV;
        self.velocity += (want - self.velocity) * 0.12;
        if (fabs(diff) < 0.6 && fabs(self.velocity) < 0.05) {
            self.offset = self.targetOffset;
            self.velocity = 0;
        } else {
            self.offset += self.velocity;
        }
    } else if (self.playing) {
        self.offset += self.speed / 12.0;
        CGFloat maxOffset = self.totalHeight - (kVideoH - kMargin * 2);
        if (maxOffset > 0 && self.offset > maxOffset) {
            self.offset = maxOffset;
            self.playing = NO;
        }
    }
    [self renderFrame];
}

#pragma mark 启停

- (BOOL)startWithText:(NSString *)text title:(NSString *)title error:(NSError **)err {
    NSAttributedString *attr = [[NSAttributedString alloc] initWithString:text ?: @""];
    return [self startWithAttributedText:attr title:title error:err];
}

- (BOOL)startWithAttributedText:(NSAttributedString *)attr title:(NSString *)title error:(NSError **)err {
    [self stop];
    if (!attr.length) {
        if (err) *err = [NSError errorWithDomain:@"ffp" code:1 userInfo:@{NSLocalizedDescriptionKey : @"稿子是空的"}];
        return NO;
    }
    if (!AVPictureInPictureController.isPictureInPictureSupported) {
        if (err) *err = [NSError errorWithDomain:@"ffp" code:2 userInfo:@{NSLocalizedDescriptionKey : @"这台设备/系统不支持画中画"}];
        return NO;
    }

    self.title = title;
    self.content = [self normalized:attr];
    self.offset = 0;
    self.playing = YES;
    [self layoutContent];

    AVAudioSession *s = AVAudioSession.sharedInstance;
    [s setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [s setActive:YES error:nil];

    UIWindow *win = FFKeyWindow();
    if (!win) return NO;

    self.host = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 16, 9)];
    self.host.backgroundColor = UIColor.clearColor;
    self.host.userInteractionEnabled = NO;
    self.host.alpha = 0.01;
    [win addSubview:self.host];

    self.layer = [AVSampleBufferDisplayLayer new];
    self.layer.frame = CGRectMake(0, 0, 16, 9);
    self.layer.videoGravity = AVLayerVideoGravityResizeAspect;
    [self.host.layer addSublayer:self.layer];

    AVPictureInPictureControllerContentSource *csrc =
        [[AVPictureInPictureControllerContentSource alloc] initWithSampleBufferDisplayLayer:self.layer
                                                                         playbackDelegate:self];
    self.pip = [[AVPictureInPictureController alloc] initWithContentSource:csrc];
    self.pip.delegate = self;
    self.pip.canStartPictureInPictureAutomaticallyFromInline = YES;

    self.running = YES;
    [self renderFrame];
    if (self.voiceMode) [self startVoiceEngine];

    __weak typeof(self) weakSelf = self;
    self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(1.0 / 60.0 * NSEC_PER_SEC), (uint64_t)(0.002 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(self.timer, ^{
        FFPrompter *me = weakSelf;
        if (me) [me tick];
    });
    dispatch_resume(self.timer);

    [self.pip startPictureInPicture];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        FFPrompter *me = weakSelf;
        if (!me) return;
        if (!me.pip.isPictureInPictureActive && me.running) {
            FFAlert(@"画中画没起来", @"系统没有允许开始画中画。可能原因：iOS 版本过低、系统设置里限制了画中画，或当前 App 正在占用摄像头/麦克风。");
        }
    });
    return YES;
}

- (void)stop {
    [(FFVoice *)self.voice stop];
    self.voice = nil;
    [self teardownBuffers];
    if (self.timer) {
        dispatch_source_cancel(self.timer);
        self.timer = nil;
    }
    if (self.pip.isPictureInPictureActive) [self.pip stopPictureInPicture];
    self.pip.delegate = nil;
    self.pip = nil;
    self.running = NO;
    self.playing = NO;
    [self.layer removeFromSuperlayer];
    self.layer = nil;
    [self.host removeFromSuperview];
    self.host = nil;
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{ FFUpdateFloatSwitch(NO); });
}

- (BOOL)isActive { return self.running; }

#pragma mark 语音跟读

- (BOOL)isVoiceMode { return self.voiceMode; }

- (void)applyVoiceMode:(BOOL)on {
    self.voiceMode = on;
    if (!on) {
        [(FFVoice *)self.voice stop];
        self.voice = nil;
    } else if (self.running) {
        [self startVoiceEngine];
    }
}

- (void)startVoiceEngine {
    if (!self.voice) self.voice = [FFVoice new];
    __weak typeof(self) ws = self;
    [(FFVoice *)self.voice startWithHandler:^(NSString *t) {
        FFPrompter *me = ws;
        if (me) [me handleRecognized:t];
    }];
}

- (void)handleRecognized:(NSString *)text {
    if (!self.running || !text.length) return;

    NSMutableString *n = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (!FFKeepChar(c)) continue;
        [n appendString:FFNormUnit(c)];
    }
    if (n.length < 1) return;

    if ([self handleVoiceCommand:n]) return;

    if (!self.plainNorm.length) return;
    NSUInteger total = self.plainNorm.length;
    NSUInteger cursor = self.voiceCursor;
    if (cursor >= total) return;

    NSUInteger hayLen = 0;
    unichar *hay = NULL;
    {
        hayLen = self.plainNorm.length;
        hay = malloc(sizeof(unichar) * MAX(hayLen, (NSUInteger)1));
        [self.plainNorm getCharacters:hay range:NSMakeRange(0, hayLen)];
    }
    NSUInteger nLen = n.length;
    unichar *ndl = malloc(sizeof(unichar) * MAX(nLen, (NSUInteger)1));
    [n getCharacters:ndl range:NSMakeRange(0, nLen)];

    // 窗口：往回 30 字容忍重复，往前 190 字（约一屏），绝不跳页
    NSUInteger wStart = (cursor > 30) ? cursor - 30 : 0;
    NSUInteger wEnd = MIN(total, cursor + 190);

    NSUInteger bestEnd = 0;
    NSArray *lens = @[@16, @14, @12, @10, @8, @6];
    for (NSNumber *ln in lens) {
        NSUInteger L = MIN(ln.unsignedIntegerValue, nLen);
        if (L < 6) continue;
        if (wEnd <= wStart + L) continue;
        // 容忍错字：长句容 2 个，短句容 1 个
        NSUInteger maxErr = (L >= 10) ? 2 : 1;
        NSUInteger need = L - maxErr;
        NSUInteger bestHit = 0, bestStart = NSNotFound;
        for (NSUInteger s = wStart; s + L <= wEnd; s++) {
            NSUInteger hit = 0;
            for (NSUInteger k = 0; k < L; k++) {
                if (hay[s + k] == ndl[nLen - L + k]) hit++;
            }
            if (hit > bestHit) {
                bestHit = hit;
                bestStart = s;
                if (hit == L) break;
            }
        }
        if (bestStart != NSNotFound && bestHit >= need) {
            bestEnd = bestStart + L;
            break;
        }
    }
    free(hay);
    free(ndl);
    if (bestEnd == 0 || bestEnd <= cursor) return;

    self.voiceCursor = bestEnd;

    NSUInteger oi = [self origIndexForNorm:bestEnd];
    NSUInteger pi = [self paraIndexForOrig:oi];
    if (pi >= self.paraTops.count) return;
    CGFloat target = [self.paraTops[pi] doubleValue] - kVideoH * 0.30;
    self.targetOffset = MAX(0, target);
}

// 语音口令：只保留暂停/继续（不做翻页）
- (BOOL)handleVoiceCommand:(NSString *)n {
    if (n.length > 6) return NO;
    NSSet *pauseSet = [NSSet setWithArray:@[@"暂停", @"停一下", @"停下来", @"停", @"等一下", @"等一等", @"等等"]];
    NSSet *resumeSet = [NSSet setWithArray:@[@"继续", @"接着", @"继续吧", @"接着念", @"播放", @"开始"]];
    if ([pauseSet containsObject:n]) { [self setVoicePaused:YES]; return YES; }
    if ([resumeSet containsObject:n]) { [self setVoicePaused:NO]; return YES; }
    return NO;
}

- (void)setVoicePaused:(BOOL)paused {
    if (paused == self.voicePaused) return;
    self.voicePaused = paused;
    self.playing = !paused;
    if (!paused) {
        // 恢复时把光标重新锚到当前看到的段落，避免久停之后一下跳走
        [self syncCursorToOffset];
        self.velocity = 0;
    }
}

- (void)scrollByFraction:(CGFloat)f {
    CGFloat visible = kVideoH - kMargin * 2;
    CGFloat maxOffset = MAX(0, self.totalHeight - visible);
    CGFloat next = self.offset + visible * f;
    if (next < 0) next = 0;
    if (next > maxOffset) next = maxOffset;
    self.offset = next;
    self.targetOffset = next;
    self.velocity = 0;
    [self syncCursorToOffset];
    [self renderFrame];
}

- (void)syncCursorToOffset {
    if (!self.paraTops.count || !self.paraNormStarts.count) return;
    CGFloat probe = self.offset + kVideoH * 0.30;
    NSUInteger lo = 0, hi = self.paraTops.count - 1, ans = 0;
    while (lo <= hi) {
        NSUInteger mid = (lo + hi) / 2;
        if ([self.paraTops[mid] doubleValue] <= probe) { ans = mid; lo = mid + 1; }
        else { if (mid == 0) break; hi = mid - 1; }
    }
    if (ans < self.paraNormStarts.count) {
        self.voiceCursor = [self.paraNormStarts[ans] unsignedIntegerValue];
    }
}

#pragma mark PiP 代理

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)c {}
- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)c { [self stop]; }

- (void)pictureInPictureController:(AVPictureInPictureController *)c failedToStartPictureInPictureWithError:(NSError *)error {
    NSLog(@"[FeigeFloat] PiP failed: %@", error);
    NSString *desc = [NSString stringWithFormat:@"%@ (%@ %ld)", error.localizedDescription ?: @"未知", error.domain, (long)error.code];
    dispatch_async(dispatch_get_main_queue(), ^{
        FFAlert(@"画中画启动失败", desc);
    });
    [self stop];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)c
restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))handler {
    handler(YES);
}

#pragma mark 播放代理

- (void)pictureInPictureController:(AVPictureInPictureController *)c setPlaying:(BOOL)playing {
    if (self.voiceMode) [self setVoicePaused:!playing];
    else self.playing = playing;
}

- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)c {
    return self.voiceMode ? self.voicePaused : !self.playing;
}

- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)c {
    return CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(3600, 1));
}

- (void)pictureInPictureController:(AVPictureInPictureController *)c didTransitionToRenderSize:(CMVideoDimensions)size {}

- (void)pictureInPictureController:(AVPictureInPictureController *)c skipByInterval:(CMTime)interval completionHandler:(void (^)(void))handler {
    double d = CMTimeGetSeconds(interval);
    self.offset = MAX(0, self.offset - d * 220.0);
    handler();
}

@end

#pragma mark - 导入完成后的选择

void FFImportFinished(NSAttributedString *attr, NSString *name) {
    NSString *msg = [NSString stringWithFormat:@"%@（%lu 字）", name ?: @"导入稿", (unsigned long)attr.length];
    UIAlertController *sh = [UIAlertController alertControllerWithTitle:@"导入成功" message:msg preferredStyle:UIAlertControllerStyleActionSheet];

    [sh addAction:[UIAlertAction actionWithTitle:@"立即悬浮提词" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSError *e = nil;
        if (![[FFPrompter shared] startWithAttributedText:attr title:name error:&e]) {
            FFAlert(@"启动失败", e.localizedDescription ?: @"未知原因");
        }
    }]];

    [sh addAction:[UIAlertAction actionWithTitle:@"存进悬浮稿库" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        FFSaveDoc(attr, name ?: @"导入稿");
        FFAlert(@"已保存", @"以后点「浮」→ 选一篇稿子，就能看到它。");
    }]];

    [sh addAction:[UIAlertAction actionWithTitle:@"复制纯文本" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIPasteboard.generalPasteboard.string = attr.string;
        FFAlert(@"已复制全文", @"可以直接粘到 App 的稿子里。");
    }]];

    [sh addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [FFTopVC() presentViewController:sh animated:YES completion:nil];
}

#pragma mark - 悬浮按钮

@interface FFButton : UIButton
@property (nonatomic, assign) BOOL moved;
- (void)ff_handlePan:(UIPanGestureRecognizer *)g;
- (void)ff_handleTap:(UITapGestureRecognizer *)g;
@end

@implementation FFButton

- (void)ff_handlePan:(UIPanGestureRecognizer *)g {
    UIView *sv = self.superview;
    CGPoint t = [g translationInView:sv];
    if (fabs(t.x) + fabs(t.y) > 4) self.moved = YES;
    self.center = CGPointMake(self.center.x + t.x, self.center.y + t.y);
    [g setTranslation:CGPointZero inView:sv];
    if (g.state == UIGestureRecognizerStateEnded) {
        NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
        [u setDouble:self.center.x forKey:@"ff_btn_x"];
        [u setDouble:self.center.y forKey:@"ff_btn_y"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self.moved = NO;
        });
    }
}

- (void)ff_handleTap:(UITapGestureRecognizer *)g {
    if (self.moved) return;
    FFShowMenu();
}

@end

static void FFShowMenu(void);

static FFButton *gButton = nil;
static UIWindow *gButtonWindow = nil;

@interface FFWindow : UIWindow
@end

@implementation FFWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    if (v == self || v == self.rootViewController.view) return nil;
    return v;
}
@end

static void FFStartDoc(NSDictionary *d) {
    NSError *err = nil;
    BOOL ok = NO;
    if (d[@"attr"]) {
        ok = [[FFPrompter shared] startWithAttributedText:d[@"attr"] title:d[@"title"] error:&err];
    } else {
        ok = [[FFPrompter shared] startWithText:d[@"text"] ?: @"" title:d[@"title"] error:&err];
    }
    if (!ok) FFAlert(@"启动失败", err.localizedDescription ?: @"未知原因");
}

static void FFPickScriptAndStart(void) {
    NSArray<NSDictionary *> *scripts = FFLoadAllDocs();
    if (!scripts.count) {
        FFAlert(@"没读到稿子", @"先去 App 里新建或打开一次稿子，或者导入一份 Word，再回来点「浮」。");
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选一篇稿子悬浮" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSUInteger n = MIN(scripts.count, (NSUInteger)14);
    for (NSUInteger i = 0; i < n; i++) {
        NSDictionary *d = scripts[i];
        NSString *t = d[@"title"] ?: @"未命名";
        if (t.length > 14) t = [[t substringToIndex:14] stringByAppendingString:@"…"];
        NSString *prefix = d[@"mine"] ? @"★ " : @"";
        NSString *line = [NSString stringWithFormat:@"%@%@（%lu 字）", prefix, t, (unsigned long)[(d[@"text"] ?: @"") length]];
        [sheet addAction:[UIAlertAction actionWithTitle:line style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            FFStartDoc(d);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        UIView *src = gButton ?: FFKeyWindow().rootViewController.view;
        sheet.popoverPresentationController.sourceView = src;
        sheet.popoverPresentationController.sourceRect = gButton ? gButton.bounds : CGRectMake(src.bounds.size.width / 2, src.bounds.size.height / 2, 1, 1);
    }
    [FFTopVC() presentViewController:sheet animated:YES completion:nil];
}

static void FFShowMenu(void) {
    FFPrompter *p = [FFPrompter shared];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"悬浮提词" message:nil preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"悬浮最近一篇稿子" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSArray<NSDictionary *> *scripts = FFLoadAllDocs();
        if (!scripts.count) { FFAlert(@"没读到稿子", @"先去 App 里新建或打开一次稿子。"); return; }
        FFStartDoc(scripts.firstObject);
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"选一篇稿子…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        FFPickScriptAndStart();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"导入 Word / TXT（保留颜色）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        FFPresentImportFlow();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(p.isVoiceMode ? @"跟读：语音跟随（改成匀速）" : @"跟读：匀速（改成语音跟随）")
                                             style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [p applyVoiceMode:!p.isVoiceMode];
        FFAlert(p.isVoiceMode ? @"已切到语音跟读" : @"已切到匀速滚动", p.isVoiceMode ? @"对着手机念，窗口会跟着你的语速走。下次悬浮生效，正在悬浮的话会自动接上。" : @"按设定速度匀速滚动。");
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"滚动速度：%d", (int)p.speed] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSArray *presets = @[@30, @45, @60, @80];
        NSUInteger idx = [presets indexOfObject:@((int)p.speed)];
        p.speed = [presets[(idx == NSNotFound) ? 0 : ((idx + 1) % presets.count)] doubleValue];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"字号：%d", (int)p.fontSize] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSArray *presets = @[@46, @56, @62, @74];
        NSUInteger idx = [presets indexOfObject:@((int)p.fontSize)];
        p.fontSize = [presets[(idx == NSNotFound) ? 0 : ((idx + 1) % presets.count)] doubleValue];
    }]];

    if (p.isActive) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"停止悬浮" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [p stop];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        UIView *src = gButton ?: FFKeyWindow().rootViewController.view;
        sheet.popoverPresentationController.sourceView = src;
        sheet.popoverPresentationController.sourceRect = gButton ? gButton.bounds : CGRectMake(src.bounds.size.width / 2, src.bounds.size.height / 2, 1, 1);
    }
    [FFTopVC() presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - 快速设置页里的「悬浮提词」开关

static UISwitch *gFloatingSwitch = nil;
static id gToggleTarget = nil;

@interface FFToggleTarget : NSObject
- (void)ff_toggle:(UISwitch *)sw;
- (void)ff_openMenu:(UITapGestureRecognizer *)g;
@end

@implementation FFToggleTarget

- (void)ff_toggle:(UISwitch *)sw {
    FFPrompter *p = [FFPrompter shared];
    if (sw.isOn) {
        NSArray<NSDictionary *> *scripts = FFLoadAllDocs();
        if (!scripts.count) {
            sw.on = NO;
            FFAlert(@"没读到稿子", @"先在 App 里打开一篇稿子，或导入一份 Word，再来开悬浮。");
            return;
        }
        FFStartDoc(scripts.firstObject);
        if (!p.isActive) sw.on = NO;
    } else {
        [p stop];
    }
}

- (void)ff_openMenu:(UITapGestureRecognizer *)g {
    FFShowMenu();
}

@end

static UIScrollView *FFFirstScrollView(UIView *v) {
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:[UIScrollView class]]) return (UIScrollView *)s;
        UIScrollView *f = FFFirstScrollView(s);
        if (f) return f;
    }
    return nil;
}

static void FFAttachFloatingRow(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return;
    UIView *host = vc.view;
    if ([host viewWithTag:0x7F10]) {
        gFloatingSwitch.on = [[FFPrompter shared] isActive];
        return;
    }

    UIView *bar = [[UIView alloc] init];
    bar.tag = 0x7F10;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.07];
    bar.layer.cornerRadius = 18;
    bar.layer.masksToBounds = YES;

    UILabel *t = [[UILabel alloc] init];
    t.text = @"悬浮提词";
    t.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    t.textColor = UIColor.whiteColor;
    t.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *s = [[UILabel alloc] init];
    s.text = @"在任意 App 上方显示提词窗";
    s.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    s.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    s.translatesAutoresizingMaskIntoConstraints = NO;

    UISwitch *sw = [[UISwitch alloc] init];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    sw.onTintColor = [UIColor colorWithRed:1.0 green:0.44 blue:0.13 alpha:1.0];
    sw.on = [[FFPrompter shared] isActive];
    if (!gToggleTarget) gToggleTarget = [FFToggleTarget new];
    [sw addTarget:gToggleTarget action:@selector(ff_toggle:) forControlEvents:UIControlEventValueChanged];
    gFloatingSwitch = sw;

    [bar addSubview:t];
    [bar addSubview:s];
    [bar addSubview:sw];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gToggleTarget action:@selector(ff_openMenu:)];
    [bar addGestureRecognizer:tap];

    [host addSubview:bar];
    [NSLayoutConstraint activateConstraints:@[
        [bar.leadingAnchor constraintEqualToAnchor:host.leadingAnchor constant:16],
        [bar.trailingAnchor constraintEqualToAnchor:host.trailingAnchor constant:-16],
        [bar.bottomAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.bottomAnchor constant:-10],
        [bar.heightAnchor constraintEqualToConstant:66],
        [t.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16],
        [t.topAnchor constraintEqualToAnchor:bar.topAnchor constant:12],
        [s.leadingAnchor constraintEqualToAnchor:t.leadingAnchor],
        [s.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:1],
        [sw.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16],
    ]];
    [host bringSubviewToFront:bar];

    UIScrollView *sv = FFFirstScrollView(host);
    if (sv) {
        UIEdgeInsets in = sv.contentInset;
        in.bottom += 88;
        sv.contentInset = in;
    }
}

#pragma mark 挂钩快速设置页

static void (*gOrigQSAppear)(id, SEL, BOOL) = NULL;

static void FFQSViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrigQSAppear) gOrigQSAppear(self, _cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) FFAttachFloatingRow((UIViewController *)self);
}

static void FFHookQuickSettings(void) {
    static BOOL done = NO;
    if (done) return;
    Class cls = NSClassFromString(@"Teleprompter.QuickSettingsViewController");
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, @selector(viewDidAppear:));
    if (!m) return;
    done = YES;
    gOrigQSAppear = (void *)method_setImplementation(m, (IMP)FFQSViewDidAppear);
}

static void FFUpdateFloatSwitch(BOOL on) {
    if (!gFloatingSwitch) return;
    [gFloatingSwitch setOn:on animated:YES];
}

__attribute__((unused)) static void FFInstallButton(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        if (s.activationState == UISceneActivationStateForegroundActive) { scene = (UIWindowScene *)s; break; }
    }
    if (!scene) {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
        }
    }
    if (!scene) return;

    if (gButtonWindow && gButtonWindow.windowScene == scene && gButton) {
        [gButtonWindow bringSubviewToFront:gButton];
        return;
    }

    gButtonWindow = [[FFWindow alloc] initWithWindowScene:scene];
    gButtonWindow.frame = scene.coordinateSpace.bounds;
    gButtonWindow.windowLevel = UIWindowLevelAlert + 5;
    gButtonWindow.backgroundColor = UIColor.clearColor;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    gButtonWindow.rootViewController = root;
    gButtonWindow.hidden = NO;

    CGFloat size = 46;
    FFButton *b = [FFButton buttonWithType:UIButtonTypeCustom];
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    CGFloat x = [u doubleForKey:@"ff_btn_x"];
    CGFloat y = [u doubleForKey:@"ff_btn_y"];
    if (x <= 0 || y <= 0) {
        x = gButtonWindow.bounds.size.width - size - 12;
        y = gButtonWindow.bounds.size.height * 0.55;
    }
    b.frame = CGRectMake(x - size / 2, y - size / 2, size, size);
    b.backgroundColor = [UIColor colorWithRed:1.0 green:0.44 blue:0.13 alpha:0.92];
    b.layer.cornerRadius = size / 2;
    b.layer.shadowColor = UIColor.blackColor.CGColor;
    b.layer.shadowOpacity = 0.28;
    b.layer.shadowRadius = 4;
    b.layer.shadowOffset = CGSizeMake(0, 2);
    b.titleLabel.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    [b setTitle:@"浮" forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:b action:@selector(ff_handlePan:)];
    [b addGestureRecognizer:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:b action:@selector(ff_handleTap:)];
    [b addGestureRecognizer:tap];

    [gButtonWindow addSubview:b];
    gButton = b;
}

#pragma mark - 入口

__attribute__((constructor))
static void FeigeFloatInit(void) {
    for (int i = 0; i < 40; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.5 + i * 1.0) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            FFHookQuickSettings();
        });
    }
}
