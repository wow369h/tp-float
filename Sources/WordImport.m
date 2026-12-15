// WordImport.m — 自带 Word(docx) / TXT 导入，保留文字颜色
// 绕开 App 自带的 docx 解析器（它读不了很多 docx，会报 FileProcessorError 0）

#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <zlib.h>

static uint16_t rd16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

#pragma mark - 解压

static NSData *FFInflateRaw(NSData *in) {
    if (!in.length) return nil;
    z_stream s;
    memset(&s, 0, sizeof(s));
    if (inflateInit2(&s, -15) != Z_OK) return nil;

    NSUInteger cap = MAX((NSUInteger)in.length * 4, (NSUInteger)65536);
    NSMutableData *out = [NSMutableData dataWithLength:cap];
    s.next_in = (Bytef *)in.bytes;
    s.avail_in = (uInt)in.length;
    s.next_out = (Bytef *)out.mutableBytes;
    s.avail_out = (uInt)out.length;

    int ret = Z_OK;
    while (ret == Z_OK) {
        ret = inflate(&s, Z_NO_FLUSH);
        if (s.avail_out == 0) {
            NSUInteger used = out.length;
            [out setLength:used * 2];
            s.next_out = (Bytef *)out.mutableBytes + used;
            s.avail_out = (uInt)(out.length - used);
        }
    }
    inflateEnd(&s);
    if (ret != Z_STREAM_END) return nil;
    NSUInteger written = out.length - s.avail_out;
    [out setLength:written];
    return out;
}

static NSData *FFZipEntry(NSData *zip, NSString *suffix) {
    const uint8_t *p = (const uint8_t *)zip.bytes;
    NSUInteger n = zip.length;
    if (n < 22) return nil;

    NSInteger eocd = -1;
    NSInteger low = MAX((NSInteger)0, (NSInteger)n - 66000);
    for (NSInteger i = (NSInteger)n - 22; i >= low; i--) {
        if (p[i] == 0x50 && p[i + 1] == 0x4b && p[i + 2] == 0x05 && p[i + 3] == 0x06) { eocd = i; break; }
    }
    if (eocd < 0) return nil;

    uint16_t count = rd16(p + eocd + 10);
    uint32_t cdOff = rd32(p + eocd + 16);
    NSUInteger off = cdOff;

    for (uint16_t i = 0; i < count; i++) {
        if (off + 46 > n) break;
        if (!(p[off] == 0x50 && p[off + 1] == 0x4b && p[off + 2] == 0x01 && p[off + 3] == 0x02)) break;
        uint16_t method = rd16(p + off + 10);
        uint32_t csize = rd32(p + off + 20);
        uint16_t nameLen = rd16(p + off + 28);
        uint16_t extraLen = rd16(p + off + 30);
        uint16_t cmtLen = rd16(p + off + 32);
        uint32_t lho = rd32(p + off + 42);

        NSString *name = [[NSString alloc] initWithBytes:p + off + 46 length:nameLen encoding:NSUTF8StringEncoding];
        if (name && [name.lowercaseString hasSuffix:suffix.lowercaseString]) {
            if (lho + 30 > n) return nil;
            uint16_t lNameLen = rd16(p + lho + 26);
            uint16_t lExtraLen = rd16(p + lho + 28);
            NSUInteger dataOff = lho + 30 + lNameLen + lExtraLen;
            if (dataOff + csize > n) return nil;
            NSData *raw = [zip subdataWithRange:NSMakeRange(dataOff, csize)];
            if (method == 0) return raw;
            if (method == 8) return FFInflateRaw(raw);
            return nil;
        }
        off += 46 + nameLen + extraLen + cmtLen;
    }
    return nil;
}

#pragma mark - docx 解析

static UIColor *FFColorFromHex(NSString *hex) {
    if (!hex.length) return nil;
    NSString *s = [hex stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if ([s.lowercaseString isEqualToString:@"auto"]) return nil;
    if (s.length == 3) {
        s = [NSString stringWithFormat:@"%c%c%c%c%c%c",
             [s characterAtIndex:0], [s characterAtIndex:0],
             [s characterAtIndex:1], [s characterAtIndex:1],
             [s characterAtIndex:2], [s characterAtIndex:2]];
    }
    if (s.length != 6) return nil;
    unsigned int v = 0;
    NSScanner *sc = [NSScanner scannerWithString:s];
    if (![sc scanHexInt:&v]) return nil;
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0
                           alpha:1.0];
}

static UIColor *FFHighlightColor(NSString *name) {
    static NSDictionary *map = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{ @"yellow": UIColor.yellowColor, @"green": UIColor.greenColor,
                 @"cyan": UIColor.cyanColor, @"magenta": UIColor.magentaColor,
                 @"blue": UIColor.blueColor, @"red": UIColor.redColor,
                 @"darkBlue": UIColor.blueColor, @"darkRed": UIColor.redColor,
                 @"darkGreen": UIColor.greenColor, @"lightGray": UIColor.lightGrayColor };
    });
    return map[name] ?: nil;
}

@interface FFDocxParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) NSMutableAttributedString *out;
@property (nonatomic, strong) NSMutableString *buffer;
@property (nonatomic, strong) UIColor *color;
@property (nonatomic, strong) UIColor *bg;
@property (nonatomic, assign) BOOL bold;
@property (nonatomic, assign) BOOL italic;
@property (nonatomic, assign) BOOL inText;
@end

@implementation FFDocxParser

- (instancetype)init {
    if ((self = [super init])) {
        _out = [NSMutableAttributedString new];
        _buffer = [NSMutableString new];
    }
    return self;
}

- (NSString *)local:(NSString *)name {
    NSRange r = [name rangeOfString:@":"];
    return r.location == NSNotFound ? name : [name substringFromIndex:r.location + 1];
}

- (void)flushBuffer {
    if (!self.buffer.length) return;
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    if (self.color) attrs[NSForegroundColorAttributeName] = self.color;
    if (self.bg) attrs[NSBackgroundColorAttributeName] = self.bg;
    UIFont *f = nil;
    if (self.bold || self.italic) {
        UIFontDescriptor *d = [UIFont systemFontOfSize:17 weight:self.bold ? UIFontWeightBold : UIFontWeightRegular].fontDescriptor;
        if (self.italic) {
            d = [d fontDescriptorWithSymbolicTraits:(self.bold ? (UIFontDescriptorTraitBold | UIFontDescriptorTraitItalic) : UIFontDescriptorTraitItalic)] ?: d;
        }
        f = [UIFont fontWithDescriptor:d size:17];
    }
    if (f) attrs[NSFontAttributeName] = f;
    [self.out appendAttributedString:[[NSAttributedString alloc] initWithString:self.buffer attributes:attrs]];
    [self.buffer setString:@""];
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName
  namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName attributes:(NSDictionary *)attributeDict {
    NSString *e = [self local:elementName];

    if ([e isEqualToString:@"p"]) {
        [self flushBuffer];
        if (self.out.length) [self.out appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
        self.color = nil; self.bg = nil; self.bold = NO; self.italic = NO;
    } else if ([e isEqualToString:@"r"]) {
        [self flushBuffer];
        self.color = nil; self.bg = nil; self.bold = NO; self.italic = NO;
    } else if ([e isEqualToString:@"t"]) {
        self.inText = YES;
    } else if ([e isEqualToString:@"br"]) {
        [self.out appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
    } else if ([e isEqualToString:@"tab"]) {
        [self.buffer appendString:@"\t"];
    } else if ([e isEqualToString:@"color"]) {
        UIColor *c = FFColorFromHex(attributeDict[@"w:val"] ?: attributeDict[@"val"]);
        if (c) self.color = c;
    } else if ([e isEqualToString:@"b"]) {
        NSString *v = attributeDict[@"w:val"] ?: attributeDict[@"val"];
        self.bold = !(v && ([v isEqualToString:@"0"] || [v isEqualToString:@"false"]));
    } else if ([e isEqualToString:@"i"]) {
        NSString *v = attributeDict[@"w:val"] ?: attributeDict[@"val"];
        self.italic = !(v && ([v isEqualToString:@"0"] || [v isEqualToString:@"false"]));
    } else if ([e isEqualToString:@"highlight"]) {
        UIColor *c = FFHighlightColor(attributeDict[@"w:val"] ?: attributeDict[@"val"] ?: @"");
        if (c) self.bg = c;
    } else if ([e isEqualToString:@"shd"]) {
        NSString *fill = attributeDict[@"w:fill"] ?: attributeDict[@"fill"];
        UIColor *c = FFColorFromHex(fill);
        if (c && ![[fill lowercaseString] isEqualToString:@"auto"]) self.bg = c;
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (self.inText) [self.buffer appendString:string];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)elementName
  namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName {
    NSString *e = [self local:elementName];
    if ([e isEqualToString:@"t"]) {
        self.inText = NO;
        [self flushBuffer];
    }
}

- (void)parser:(NSXMLParser *)parser parseErrorOccurred:(NSError *)parseError {
    // 忽略局部错误，能读多少算多少
}

@end

static NSAttributedString *FFParseDocxData(NSData *data, NSString **err) {
    NSData *xml = FFZipEntry(data, @"word/document.xml");
    if (!xml) {
        // 有些 docx 主文档路径不同
        xml = FFZipEntry(data, @"document.xml");
    }
    if (!xml) {
        if (err) *err = @"这个文件不是标准 docx（或已损坏）";
        return nil;
    }
    FFDocxParser *p = [FFDocxParser new];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:xml];
    parser.delegate = p;
    parser.shouldProcessNamespaces = NO;
    parser.shouldResolveExternalEntities = NO;
    [parser parse];
    if (!p.out.length) {
        if (err) *err = @"docx 里没有读到文字";
        return nil;
    }
    return p.out;
}

static NSAttributedString *FFParsePlainText(NSData *data, NSString **err) {
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s) {
        NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
        s = [[NSString alloc] initWithData:data encoding:gb];
    }
    if (!s) {
        if (err) *err = @"文本编码识别失败（试试另存为 UTF-8）";
        return nil;
    }
    return [[NSAttributedString alloc] initWithString:s];
}

#pragma mark - 导入流程

// 由 FeigeFloat.m 提供
extern void FFImportFinished(NSAttributedString *attr, NSString *name);

static NSData *FFReadURL(NSURL *url) {
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *d = [NSData dataWithContentsOfURL:url options:0 error:nil];
    if (scoped) [url stopAccessingSecurityScopedResource];
    return d;
}

@interface FFImportPicker : NSObject <UIDocumentPickerDelegate>
@end

@implementation FFImportPicker

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSData *data = FFReadURL(url);
    if (!data.length) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"读不到文件" message:@"换一种方式再选一次。" preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [UIApplication.sharedApplication.keyWindow.rootViewController presentViewController:a animated:YES completion:nil];
        return;
    }

    NSString *ext = url.pathExtension.lowercaseString;
    NSString *err = nil;
    NSAttributedString *attr = nil;
    if ([ext isEqualToString:@"docx"]) {
        attr = FFParseDocxData(data, &err);
    } else if ([ext isEqualToString:@"doc"]) {
        err = @"老式 .doc 解析不了，请在 Word 里另存为 .docx";
    } else {
        attr = FFParsePlainText(data, &err);
    }

    NSString *name = url.lastPathComponent.stringByDeletingPathExtension ?: @"导入稿";

    if (!attr.length) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"导入失败" message:err ?: @"未知原因" preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [UIApplication.sharedApplication.keyWindow.rootViewController presentViewController:a animated:YES completion:nil];
        return;
    }
    FFImportFinished(attr, name);
}

@end

static FFImportPicker *gPickerDelegate = nil;

void FFPresentImportFlow(void) {
    UTType *docx = [UTType typeWithIdentifier:@"org.openxmlformats.wordprocessingml.document"];
    UTType *txt = UTTypePlainText;
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    if (docx) [types addObject:docx];
    if (txt) [types addObject:txt];

    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    if (!gPickerDelegate) gPickerDelegate = [FFImportPicker new];
    picker.delegate = gPickerDelegate;
    picker.allowsMultipleSelection = NO;
    [UIApplication.sharedApplication.keyWindow.rootViewController presentViewController:picker animated:YES completion:nil];
}
