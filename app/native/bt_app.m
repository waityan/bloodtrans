/* bt_app.m — BloodTrans 集成层：菜单栏 + NSPopover 弹窗 + 三引擎异步执行。
 * Blood 主程序跑事件循环做方向/引擎决策（main.blood），本层只往事件
 * 队列投递翻译请求，决策回来后在本层异步执行（NSURLSession / helper
 * 子进程），完成回主线程刷 UI。全程无 C→Blood 回调，UI 不冻结。
 * 引擎：0 Apple 本地（Swift helper 子进程）/ 1 Bing 云端（Edge translatetext
 * 无鉴权端点，非官方）/ 2 大模型（OpenAI 兼容，key 存 Keychain）。
 * 不申请任何 TCC 权限（无屏幕录制/辅助功能需求）。
 */
#import <AppKit/AppKit.h>
#import <Security/Security.h>
#include <string.h>
#include <unistd.h>

/* ================= 日志 ================= */
static void bt_log_ns(NSString *msg) {
    static NSDateFormatter *f = nil;
    if (!f) { f = [[NSDateFormatter alloc] init]; f.dateFormat = @"yyyy-MM-dd HH:mm:ss"; }
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"BloodTrans.log"];
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
        [f stringFromDate:[NSDate date]], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) { [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
    else { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    fprintf(stderr, "%s", line.UTF8String);
}
void bt_app_log(const uint8_t *utf8, size_t len) {
    NSString *s = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
    bt_log_ns(s ?: @"(bad utf8)");
}

/* ================= 事件队列（ObjC → Blood） ================= */
typedef struct { int code; int32_t a; } BTEvent;
#define BT_EV_CAP 64
static BTEvent g_events[BT_EV_CAP];
static int g_ev_head = 0, g_ev_tail = 0;
static void bt_enqueue(int code, int32_t a) {
    int next = (g_ev_tail + 1) % BT_EV_CAP;
    if (next == g_ev_head) { bt_log_ns(@"dispatch rejected reason=event_queue_full"); return; }
    g_events[g_ev_tail] = (BTEvent){code, a};
    g_ev_tail = next;
}
int bt_app_wait_event(int32_t *a) {
    for (;;) {
        if (g_ev_head != g_ev_tail) {
            BTEvent ev = g_events[g_ev_head];
            g_ev_head = (g_ev_head + 1) % BT_EV_CAP;
            *a = ev.a;
            return ev.code;
        }
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
            untilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]
            inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
    }
}

/* ================= 全局 UI 状态 ================= */
static NSStatusItem *g_status_item = nil;
static NSPopover *g_popover = nil;
static NSTextView *g_input = nil;
static NSTextView *g_output = nil;
static NSTextField *g_status = nil;
static NSTextField *g_hint = nil;
static NSSegmentedControl *g_engine_seg = nil;
static NSSegmentedControl *g_dir_seg = nil;
static NSButton *g_translate_btn = nil;
static NSButton *g_copy_btn = nil;
static NSButton *g_download_btn = nil;
static NSButton *g_cancel_btn = nil;
static NSWindow *g_settings_win = nil;
static NSTextField *g_set_base = nil;
static NSTextField *g_set_model = nil;
static NSSecureTextField *g_set_key = nil;
static NSTextField *g_set_status = nil;
static NSString *g_stash_text = @"";
static int g_flight_token = 0;
static id g_current_task = nil; /* NSURLSessionDataTask 或 NSTask */
static NSString *g_last_result = nil;
static NSString *g_last_error = nil;
static int g_done_count = 0;

static void bt_set_status(NSString *s) {
    if (g_status) g_status.stringValue = s;
    bt_log_ns([NSString stringWithFormat:@"status: %@", s]);
}
void bt_app_show_status(const uint8_t *utf8, size_t len) {
    NSString *s = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
    bt_set_status(s ?: @"");
}
uint64_t bt_app_take_text(uint8_t *buf, size_t cap) {
    NSData *d = [g_stash_text dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger n = MIN(d.length, cap);
    memcpy(buf, d.bytes, n);
    return n;
}

/* ================= 设置 / Keychain ================= */
static NSString *bt_llm_base_url(void) {
    NSString *env = NSProcessInfo.processInfo.environment[@"BT_LLM_BASE_URL"];
    if (env.length) return env;
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:@"bt_llm_base_url"];
    return v.length ? v : @"https://api.openai.com/v1";
}
static NSString *bt_llm_model(void) {
    NSString *env = NSProcessInfo.processInfo.environment[@"BT_LLM_MODEL"];
    if (env.length) return env;
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:@"bt_llm_model"];
    return v.length ? v : @"gpt-4o-mini";
}
static NSString *bt_keychain_get(void) {
    NSString *env = NSProcessInfo.processInfo.environment[@"BT_LLM_KEY"];
    if (env.length) return env;
    NSDictionary *q = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.waityan.bloodtrans",
        (__bridge id)kSecAttrAccount: @"llm-api-key",
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne};
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = CFBridgingRelease(out);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static BOOL bt_keychain_set(NSString *key) {
    NSDictionary *base = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.waityan.bloodtrans",
        (__bridge id)kSecAttrAccount: @"llm-api-key"};
    SecItemDelete((__bridge CFDictionaryRef)base);
    if (!key.length) return YES;
    NSMutableDictionary *add = [base mutableCopy];
    add[(__bridge id)kSecValueData] = [key dataUsingEncoding:NSUTF8StringEncoding];
    return SecItemAdd((__bridge CFDictionaryRef)add, NULL) == errSecSuccess;
}

/* ================= 引擎执行（异步，done 回主线程） ================= */
typedef void (^BTDone)(NSString *result, NSString *error);
static NSString *bt_src_lang(int dir) { return dir == 2 ? @"zh-Hans" : @"en"; }
static NSString *bt_dst_lang(int dir) { return dir == 2 ? @"en" : @"zh-Hans"; }
static NSString *bt_engine_name(int e) {
    return e == 0 ? @"Apple 本地" : (e == 1 ? @"Bing" : @"大模型");
}
static NSString *bt_dir_name(int d) { return d == 2 ? @"中→英" : @"英→中"; }

static NSString *bt_helper_path(void) {
    NSString *env = NSProcessInfo.processInfo.environment[@"BT_HELPER_PATH"];
    if (env.length) return env;
    NSString *exe = NSBundle.mainBundle.executablePath;
    return [exe.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:@"bloodtrans-helper"];
}

static void bt_run_apple(int dir, NSString *text, BTDone done) {
    NSString *helper = bt_helper_path();
    if (![NSFileManager.defaultManager isExecutableFileAtPath:helper]) {
        done(nil, [NSString stringWithFormat:@"Apple helper 不存在：%@", helper]);
        return;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:helper];
    task.arguments = @[bt_src_lang(dir), bt_dst_lang(dir)];
    NSPipe *inPipe = [NSPipe pipe], *outPipe = [NSPipe pipe], *errPipe = [NSPipe pipe];
    task.standardInput = inPipe; task.standardOutput = outPipe; task.standardError = errPipe;
    g_current_task = task;
    __block NSMutableData *outData = [NSMutableData data];
    __block NSMutableData *errData = [NSMutableData data];
    outPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *fh) {
        NSData *d = fh.availableData; if (d.length) [outData appendData:d];
    };
    errPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *fh) {
        NSData *d = fh.availableData; if (d.length) [errData appendData:d];
    };
    task.terminationHandler = ^(NSTask *t) {
        dispatch_async(dispatch_get_main_queue(), ^{
            outPipe.fileHandleForReading.readabilityHandler = nil;
            errPipe.fileHandleForReading.readabilityHandler = nil;
            NSString *out = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
            NSString *err = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
            if (t.terminationStatus == 0 && out.length) {
                done([out stringByTrimmingCharactersInSet:
                    NSCharacterSet.whitespaceAndNewlineCharacterSet], nil);
            } else if (t.terminationStatus == 2) {
                if (g_download_btn) g_download_btn.hidden = NO;
                done(nil, @"Apple 语言包未安装：点「下载语言包」，或在系统设置→通用→语言与地区→翻译语言里下载中文（简体）与英语。");
            } else {
                done(nil, [NSString stringWithFormat:@"Apple 翻译失败（exit %d）：%@",
                    t.terminationStatus, err.length ? err : @"无错误输出"]);
            }
        });
    };
    NSError *e = nil;
    if (![task launchAndReturnError:&e]) {
        done(nil, [NSString stringWithFormat:@"Apple helper 启动失败：%@", e.localizedDescription]);
        return;
    }
    [inPipe.fileHandleForWriting writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
    [inPipe.fileHandleForWriting closeFile];
}

static void bt_http_json(NSURLRequest *req, void (^cb)(id json, NSInteger status, NSString *err)) {
    NSURLSessionDataTask *t = [NSURLSession.sharedSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSInteger status = [(NSHTTPURLResponse *)resp statusCode];
                if (error) { cb(nil, status, error.localizedDescription); return; }
                id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                if (!json && data.length) {
                    NSString *body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                    cb(nil, status, [NSString stringWithFormat:@"HTTP %ld：%@",
                        (long)status, [body substringToIndex:MIN((NSUInteger)200, body.length)]]);
                    return;
                }
                cb(json, status, nil);
            });
        }];
    g_current_task = t;
    [t resume];
}

/* Bing：Edge translatetext 无鉴权端点（沉浸式翻译同款路线）。
 * 原 edge.microsoft.com/translate/auth 取 JWT 通道已被微软下线
 * （2026-12-31 实测 404），新端点 POST 裸字符串数组、无需 token。
 * 非官方接口、无 SLA，微软可能再改；失败如实报错不静默。
 * 该端点有 always-on tag aligner：纯文本里的 < > & 先转义再送，
 * 输出做 HTML entity decode，避免标签对齐把符号吞掉或留下 &amp;。 */
static NSString *bt_html_escape(NSString *text) {
    NSString *s = [text stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    s = [s stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    s = [s stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return s;
}
/* 单遍 decode：&amp;lt; 只还原成 &lt; 字面，不二次解码。 */
static NSString *bt_html_unescape(NSString *text) {
    if (![text containsString:@"&"]) return text;
    NSMutableString *out = [NSMutableString stringWithCapacity:text.length];
    NSUInteger i = 0, n = text.length;
    while (i < n) {
        unichar c = [text characterAtIndex:i];
        if (c != '&') { [out appendFormat:@"%C", c]; i++; continue; }
        NSUInteger semi = NSNotFound;
        for (NSUInteger j = i + 1; j < MIN(n, i + 12); j++) {
            unichar d = [text characterAtIndex:j];
            if (d == ';') { semi = j; break; }
            if (!(isalnum(d) || d == '#')) break;
        }
        if (semi == NSNotFound) { [out appendString:@"&"]; i++; continue; }
        NSString *ent = [text substringWithRange:NSMakeRange(i + 1, semi - i - 1)];
        NSString *rep = nil;
        if ([ent isEqualToString:@"amp"]) rep = @"&";
        else if ([ent isEqualToString:@"lt"]) rep = @"<";
        else if ([ent isEqualToString:@"gt"]) rep = @">";
        else if ([ent isEqualToString:@"quot"]) rep = @"\"";
        else if ([ent isEqualToString:@"apos"]) rep = @"'";
        else if ([ent hasPrefix:@"#x"] || [ent hasPrefix:@"#X"]) {
            unsigned v = 0;
            if ([[NSScanner scannerWithString:[ent substringFromIndex:2]]
                    scanHexInt:&v] && v > 0 && v < 0x10000)
                rep = [NSString stringWithFormat:@"%C", (unichar)v];
        } else if ([ent hasPrefix:@"#"]) {
            int v = [ent substringFromIndex:1].intValue;
            if (v > 0 && v < 0x10000)
                rep = [NSString stringWithFormat:@"%C", (unichar)v];
        }
        if (rep) { [out appendString:rep]; i = semi + 1; }
        else { [out appendString:@"&"]; i++; }
    }
    return out;
}
static void bt_run_bing(int dir, NSString *text, BTDone done) {
    NSString *url = [NSString stringWithFormat:
        @"https://edge.microsoft.com/translate/translatetext?from=%@&to=%@",
        bt_src_lang(dir), bt_dst_lang(dir)];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 20;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@[bt_html_escape(text)]
        options:0 error:nil];
    bt_http_json(req, ^(id json, NSInteger status, NSString *err) {
        if (err) { done(nil, [NSString stringWithFormat:@"Bing 请求失败：%@", err]); return; }
        NSString *out = nil;
        if ([json isKindOfClass:NSArray.class] && [json count]) {
            NSArray *trs = json[0][@"translations"];
            if ([trs isKindOfClass:NSArray.class] && trs.count) out = trs[0][@"text"];
        }
        if (status == 200 && out.length) done(bt_html_unescape(out), nil);
        else done(nil, [NSString stringWithFormat:
            @"Bing 返回异常（HTTP %ld，非官方端点可能已变更）", (long)status]);
    });
}

static void bt_run_llm(int dir, NSString *text, BTDone done) {
    NSString *key = bt_keychain_get();
    if (!key.length) {
        done(nil, @"大模型未配置：点「设置」填 base URL / model / API key（key 存钥匙串）。");
        return;
    }
    NSString *base = bt_llm_base_url();
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSString *url = [base stringByAppendingString:@"/chat/completions"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 60;
    [req setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSString *sys = dir == 2
        ? @"You are a translator. Translate the user's Chinese text into natural English. Output only the translation, no explanations."
        : @"You are a translator. Translate the user's English text into natural Simplified Chinese. Output only the translation, no explanations.";
    NSDictionary *body = @{@"model": bt_llm_model(), @"temperature": @0.2,
        @"messages": @[@{@"role": @"system", @"content": sys},
                       @{@"role": @"user", @"content": text}]};
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    bt_http_json(req, ^(id json, NSInteger status, NSString *err) {
        if (err) { done(nil, [NSString stringWithFormat:@"大模型请求失败：%@", err]); return; }
        NSString *out = nil;
        if ([json isKindOfClass:NSDictionary.class]) {
            NSArray *choices = json[@"choices"];
            if ([choices isKindOfClass:NSArray.class] && choices.count)
                out = choices[0][@"message"][@"content"];
            if (!out.length && json[@"error"]) {
                id e = json[@"error"];
                NSString *msg = [e isKindOfClass:NSDictionary.class] ? e[@"message"] : [e description];
                done(nil, [NSString stringWithFormat:@"大模型接口错误（HTTP %ld）：%@",
                    (long)status, msg ?: @"未知"]);
                return;
            }
        }
        if (out.length) done([out stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet], nil);
        else done(nil, [NSString stringWithFormat:@"大模型返回异常（HTTP %ld）", (long)status]);
    });
}

static void bt_run_engine(int engine, int dir, NSString *text, BTDone done) {
    if (engine == 0) bt_run_apple(dir, text, done);
    else if (engine == 1) bt_run_bing(dir, text, done);
    else bt_run_llm(dir, text, done);
}

/* Blood 决策回来后调用：异步执行，UI 状态行显示翻译中，可取消。 */
void bt_app_execute(int32_t engine, int32_t direction) {
    NSString *text = [g_stash_text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    int token = ++g_flight_token;
    bt_set_status([NSString stringWithFormat:@"翻译中…（%@ · %@）",
        bt_engine_name(engine), bt_dir_name(direction)]);
    if (g_cancel_btn) g_cancel_btn.hidden = NO;
    NSDate *start = [NSDate date];
    bt_run_engine(engine, direction, text, ^(NSString *result, NSString *error) {
        if (token != g_flight_token) return; /* 已取消/被新请求取代 */
        g_current_task = nil;
        if (g_cancel_btn) g_cancel_btn.hidden = YES;
        g_last_result = result; g_last_error = error; g_done_count++;
        double ms = -start.timeIntervalSinceNow * 1000;
        if (result.length) {
            if (g_output) g_output.string = result;
            bt_set_status([NSString stringWithFormat:@"%@ · %@ · %.0f ms",
                bt_engine_name(engine), bt_dir_name(direction), ms]);
        } else {
            bt_set_status(error ?: @"翻译失败");
        }
    });
}

/* ================= 弹窗 UI ================= */
@interface BTTarget : NSObject
- (void)settingsClicked:(id)sender;
- (void)statusClicked:(id)sender;
- (void)menuAction:(NSMenuItem *)sender;
- (void)copyClicked:(id)sender;
@end
static BTTarget *g_target = nil;
@implementation BTTarget
- (void)translateClicked:(id)sender {
    (void)sender;
    g_stash_text = g_input.string ?: @"";
    int engine = (int)g_engine_seg.selectedSegment;
    int mode = (int)g_dir_seg.selectedSegment;
    [[NSUserDefaults standardUserDefaults] setInteger:engine forKey:@"bt_engine"];
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:@"bt_dir_mode"];
    bt_enqueue(1, engine * 16 + mode);
}
- (void)copyClicked:(id)sender {
    (void)sender;
    NSString *s = g_output.string;
    if (!s.length) { bt_set_status(@"没有可复制的译文"); return; }
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
    bt_set_status(@"译文已复制");
}
- (void)cancelClicked:(id)sender {
    (void)sender;
    g_flight_token++;
    if ([g_current_task isKindOfClass:NSURLSessionDataTask.class])
        [(NSURLSessionDataTask *)g_current_task cancel];
    else if ([g_current_task isKindOfClass:NSTask.class])
        [(NSTask *)g_current_task terminate];
    g_current_task = nil;
    g_cancel_btn.hidden = YES;
    bt_set_status(@"已取消");
}
- (void)downloadClicked:(id)sender {
    (void)sender;
    NSString *helper = bt_helper_path();
    if (![NSFileManager.defaultManager isExecutableFileAtPath:helper]) {
        bt_set_status(@"helper 不存在，无法打开下载窗口"); return;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:helper];
    task.arguments = @[@"--download", @"zh-Hans", @"en"];
    task.terminationHandler = ^(NSTask *t) {
        dispatch_async(dispatch_get_main_queue(), ^{
            bt_log_ns([NSString stringWithFormat:@"download helper exit=%d", t.terminationStatus]);
            if (t.terminationStatus == 0) {
                g_download_btn.hidden = YES;
                bt_set_status(@"Apple 语言包已就绪，可用 Apple 本地引擎翻译");
            } else {
                bt_set_status(@"语言包下载未完成：也可在系统设置→通用→语言与地区→翻译语言里手动下载中文（简体）与英语");
            }
        });
    };
    NSError *e = nil;
    if ([task launchAndReturnError:&e])
        bt_set_status(@"已打开语言包下载窗口，按系统提示确认下载…");
    else
        bt_set_status([NSString stringWithFormat:@"下载窗口打开失败：%@", e.localizedDescription]);
}
@end

static NSTextField *bt_label(NSString *s, NSRect r, CGFloat size, BOOL bold, NSColor *color) {
    NSTextField *f = [[NSTextField alloc] initWithFrame:r];
    f.stringValue = s;
    f.font = bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    f.textColor = color ?: NSColor.labelColor;
    f.editable = NO; f.selectable = NO; f.bordered = NO; f.drawsBackground = NO;
    return f;
}
static NSScrollView *bt_text_scroll(NSRect r, BOOL editable, NSTextView * __strong *out) {
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:r];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    NSTextView *tv = [[NSTextView alloc] initWithFrame:sv.bounds];
    tv.font = [NSFont systemFontOfSize:14];
    tv.richText = NO;
    tv.editable = editable;
    tv.selectable = YES;
    tv.allowsUndo = editable;
    tv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    tv.textContainerInset = NSMakeSize(6, 6);
    sv.documentView = tv;
    *out = tv;
    return sv;
}
static NSButton *bt_button(NSString *title, NSRect r, SEL action) {
    NSButton *b = [[NSButton alloc] initWithFrame:r];
    b.title = title;
    b.bezelStyle = NSBezelStyleRounded;
    b.target = g_target;
    b.action = action;
    return b;
}

static NSView *bt_build_popover_view(void) {
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 492)];
    [v addSubview:bt_label(@"BloodTrans 翻译", NSMakeRect(16, 456, 180, 22), 15, YES, nil)];
    g_dir_seg = [[NSSegmentedControl alloc] initWithFrame:NSMakeRect(212, 454, 192, 24)];
    g_dir_seg.segmentCount = 3;
    [g_dir_seg setLabel:@"自动" forSegment:0];
    [g_dir_seg setLabel:@"中→英" forSegment:1];
    [g_dir_seg setLabel:@"英→中" forSegment:2];
    g_dir_seg.selectedSegment =
        [[NSUserDefaults standardUserDefaults] integerForKey:@"bt_dir_mode"];
    [v addSubview:g_dir_seg];

    [v addSubview:bt_label(@"输入（查词 / 查句）", NSMakeRect(16, 432, 200, 18), 11, NO,
        NSColor.secondaryLabelColor)];
    [v addSubview:bt_text_scroll(NSMakeRect(16, 324, 388, 104), YES, &g_input)];
    g_hint = bt_label(@"粘贴或输入中文 / 英文…", NSMakeRect(24, 396, 300, 20), 14, NO,
        NSColor.placeholderTextColor);
    [v addSubview:g_hint];
    [[NSNotificationCenter defaultCenter] addObserverForName:NSTextDidChangeNotification
        object:g_input queue:nil usingBlock:^(NSNotification *n) {
            (void)n; g_hint.hidden = g_input.string.length > 0;
        }];

    g_engine_seg = [[NSSegmentedControl alloc] initWithFrame:NSMakeRect(16, 288, 268, 26)];
    g_engine_seg.segmentCount = 3;
    [g_engine_seg setLabel:@"Apple 本地" forSegment:0];
    [g_engine_seg setLabel:@"Bing" forSegment:1];
    [g_engine_seg setLabel:@"大模型" forSegment:2];
    g_engine_seg.selectedSegment =
        [[NSUserDefaults standardUserDefaults] integerForKey:@"bt_engine"];
    [v addSubview:g_engine_seg];
    g_translate_btn = bt_button(@"翻译 ⌘⏎", NSMakeRect(292, 286, 112, 28),
        @selector(translateClicked:));
    g_translate_btn.keyEquivalent = @"\r";
    g_translate_btn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [v addSubview:g_translate_btn];

    [v addSubview:bt_label(@"译文", NSMakeRect(16, 264, 200, 18), 11, NO,
        NSColor.secondaryLabelColor)];
    [v addSubview:bt_text_scroll(NSMakeRect(16, 156, 388, 104), NO, &g_output)];

    g_copy_btn = bt_button(@"复制译文", NSMakeRect(16, 120, 92, 26), @selector(copyClicked:));
    [v addSubview:g_copy_btn];
    [v addSubview:bt_button(@"设置", NSMakeRect(116, 120, 64, 26), @selector(settingsClicked:))];
    g_download_btn = bt_button(@"下载语言包", NSMakeRect(188, 120, 112, 26),
        @selector(downloadClicked:));
    g_download_btn.hidden = YES;
    [v addSubview:g_download_btn];
    g_cancel_btn = bt_button(@"取消", NSMakeRect(340, 120, 64, 26), @selector(cancelClicked:));
    g_cancel_btn.hidden = YES;
    [v addSubview:g_cancel_btn];

    g_status = bt_label(@"选引擎后点翻译（⌘⏎）。Apple 本地需先下载语言包。",
        NSMakeRect(16, 12, 388, 100), 12, NO, NSColor.secondaryLabelColor);
    g_status.cell.wraps = YES;
    g_status.cell.lineBreakMode = NSLineBreakByWordWrapping;
    [v addSubview:g_status];
    return v;
}

static void bt_check_apple_status(void) {
    NSString *helper = bt_helper_path();
    if (![NSFileManager.defaultManager isExecutableFileAtPath:helper]) return;
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:helper];
    task.arguments = @[@"zh-Hans", @"en", @"--status-only"];
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];
    task.terminationHandler = ^(NSTask *t) {
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL installed = t.terminationStatus == 0;
            bt_log_ns([NSString stringWithFormat:@"apple pack status exit=%d installed=%d",
                t.terminationStatus, installed]);
            if (g_download_btn) g_download_btn.hidden = installed;
            if (!installed && g_engine_seg.selectedSegment == 0)
                bt_set_status(@"Apple 语言包未安装：点「下载语言包」一次，之后可离线翻译。");
        });
    };
    [task launchAndReturnError:nil];
}

static void bt_show_popover(void) {
    if (!g_popover) {
        g_popover = [[NSPopover alloc] init];
        g_popover.behavior = NSPopoverBehaviorTransient;
        g_popover.contentSize = NSMakeSize(420, 492);
        NSViewController *vc = [[NSViewController alloc] init];
        vc.view = bt_build_popover_view();
        g_popover.contentViewController = vc;
    }
    if (g_popover.shown) { [g_popover close]; return; }
    [NSApp activateIgnoringOtherApps:YES];
    NSButton *btn = g_status_item.button;
    [g_popover showRelativeToRect:btn.bounds ofView:btn preferredEdge:NSRectEdgeMinY];
    [g_popover.contentViewController.view.window makeFirstResponder:g_input];
    bt_log_ns(@"popover shown");
    bt_check_apple_status();
}

/* ================= 设置窗 ================= */
static void bt_show_settings(void) {
    if (!g_settings_win) {
        g_settings_win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 440, 280)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
            backing:NSBackingStoreBuffered defer:NO];
        g_settings_win.title = @"BloodTrans 设置";
        g_settings_win.releasedWhenClosed = NO;
        NSView *v = g_settings_win.contentView;
        [v addSubview:bt_label(@"大模型（OpenAI 兼容接口）", NSMakeRect(20, 238, 300, 20), 14, YES, nil)];
        [v addSubview:bt_label(@"Base URL", NSMakeRect(20, 206, 90, 20), 12, NO, nil)];
        g_set_base = [[NSTextField alloc] initWithFrame:NSMakeRect(116, 204, 304, 24)];
        [v addSubview:g_set_base];
        [v addSubview:bt_label(@"Model", NSMakeRect(20, 172, 90, 20), 12, NO, nil)];
        g_set_model = [[NSTextField alloc] initWithFrame:NSMakeRect(116, 170, 304, 24)];
        [v addSubview:g_set_model];
        [v addSubview:bt_label(@"API Key", NSMakeRect(20, 138, 90, 20), 12, NO, nil)];
        g_set_key = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(116, 136, 304, 24)];
        [v addSubview:g_set_key];
        [v addSubview:bt_label(@"Key 只存 macOS 钥匙串，不落文件。留空保存 = 不改已存 Key。",
            NSMakeRect(116, 112, 304, 18), 11, NO, NSColor.secondaryLabelColor)];
        NSButton *save = bt_button(@"保存", NSMakeRect(340, 72, 80, 28), @selector(saveSettings:));
        [v addSubview:save];
        NSButton *clear = bt_button(@"清除 Key", NSMakeRect(244, 72, 88, 28), @selector(clearKey:));
        [v addSubview:clear];
        g_set_status = bt_label(@"", NSMakeRect(20, 20, 400, 40), 12, NO,
            NSColor.secondaryLabelColor);
        g_set_status.cell.wraps = YES;
        [v addSubview:g_set_status];
        [g_settings_win center];
    }
    g_set_base.stringValue = bt_llm_base_url();
    g_set_model.stringValue = bt_llm_model();
    g_set_key.stringValue = @"";
    g_set_key.placeholderString = bt_keychain_get().length ? @"已保存（留空不改）" : @"sk-…";
    g_set_status.stringValue = @"";
    [NSApp activateIgnoringOtherApps:YES];
    [g_settings_win makeKeyAndOrderFront:nil];
}

@implementation BTTarget (Settings)
- (void)settingsClicked:(id)sender {
    (void)sender;
    if (g_popover.shown) [g_popover close];
    bt_show_settings();
}
- (void)saveSettings:(id)sender {
    (void)sender;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (g_set_base.stringValue.length) [d setObject:g_set_base.stringValue forKey:@"bt_llm_base_url"];
    if (g_set_model.stringValue.length) [d setObject:g_set_model.stringValue forKey:@"bt_llm_model"];
    if (g_set_key.stringValue.length) {
        if (!bt_keychain_set(g_set_key.stringValue)) {
            g_set_status.stringValue = @"Key 存入钥匙串失败";
            return;
        }
        g_set_key.stringValue = @"";
        g_set_key.placeholderString = @"已保存（留空不改）";
    }
    g_set_status.stringValue = @"已保存。回菜单栏弹窗选「大模型」引擎翻译。";
    bt_log_ns(@"settings saved");
}
- (void)clearKey:(id)sender {
    (void)sender;
    bt_keychain_set(nil);
    g_set_key.placeholderString = @"sk-…";
    g_set_status.stringValue = @"已清除钥匙串里的 Key。";
}
- (void)statusClicked:(id)sender {
    (void)sender;
    NSEvent *e = NSApp.currentEvent;
    BOOL right = e.type == NSEventTypeRightMouseUp ||
        (e.modifierFlags & NSEventModifierFlagControl) != 0;
    bt_log_ns([NSString stringWithFormat:@"status item clicked right=%d", right]);
    if (!right) { bt_show_popover(); return; }
    NSMenu *menu = [[NSMenu alloc] init];
    NSMenuItem *open = [[NSMenuItem alloc] initWithTitle:@"打开翻译"
        action:@selector(menuAction:) keyEquivalent:@""];
    open.tag = 1; open.target = self; [menu addItem:open];
    NSMenuItem *set = [[NSMenuItem alloc] initWithTitle:@"设置…"
        action:@selector(menuAction:) keyEquivalent:@""];
    set.tag = 2; set.target = self; [menu addItem:set];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"退出 BloodTrans"
        action:@selector(menuAction:) keyEquivalent:@""];
    quit.tag = 6; quit.target = self; [menu addItem:quit];
    NSButton *btn = g_status_item.button;
    [menu popUpMenuPositioningItem:nil
        atLocation:NSMakePoint(0, btn.bounds.size.height + 2) inView:btn];
}
- (void)menuAction:(NSMenuItem *)sender {
    if (sender.tag == 1) bt_show_popover();
    else if (sender.tag == 2) bt_show_settings();
    else if (sender.tag == 6) bt_enqueue(5, 6);
}
@end

/* ================= 自验（--selftest-*，不弹窗） ================= */
static void bt_pump_until_done(int target, double timeoutSec) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSec];
    while (g_done_count < target && deadline.timeIntervalSinceNow > 0) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
            untilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]
            inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}
static int bt_selftest(NSArray<NSString *> *args) {
    NSString *mode = args[0];
    if ([mode isEqualToString:@"--selftest-translate"] && args.count >= 4) {
        int engine = args[1].intValue, dir = args[2].intValue;
        NSString *text = args[3];
        int target = g_done_count + 1;
        NSDate *start = [NSDate date];
        bt_run_engine(engine, dir, text, ^(NSString *result, NSString *error) {
            g_last_result = result; g_last_error = error; g_done_count++;
        });
        bt_pump_until_done(target, 30);
        double ms = -start.timeIntervalSinceNow * 1000;
        if (g_last_result.length) {
            printf("RESULT engine=%d dir=%d ms=%.0f text=%s\n",
                engine, dir, ms, g_last_result.UTF8String);
            return 0;
        }
        printf("ERROR engine=%d dir=%d ms=%.0f text=%s\n",
            engine, dir, ms, (g_last_error ?: @"timeout").UTF8String);
        return 1;
    }
    if ([mode isEqualToString:@"--selftest-async"]) {
        /* 慢 mock 下 UI runloop 是否继续跑：定时器计数为证 */
        NSView *v = bt_build_popover_view();
        (void)v;
        __block int ticks = 0;
        NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES
            block:^(NSTimer *t) { (void)t; ticks++; }];
        int target = g_done_count + 1;
        NSDate *start = [NSDate date];
        g_stash_text = @"hello world";
        bt_app_execute(2, 1);
        /* bt_app_execute 的 done 回调自增 g_done_count */
        bt_pump_until_done(target, 30);
        [timer invalidate];
        double sec = -start.timeIntervalSinceNow;
        printf("ASYNC sec=%.2f timer_ticks=%d result=%s error=%s\n",
            sec, ticks, (g_last_result ?: @"").UTF8String,
            (g_last_error ?: @"").UTF8String);
        return (ticks >= 4 && g_last_result.length) ? 0 : 1;
    }
    if ([mode isEqualToString:@"--selftest-ui"] && args.count >= 2) {
        NSView *v = bt_build_popover_view();
        /* IME 预编辑注入：marked text + 上屏 */
        [g_input setMarkedText:@"nihao" selectedRange:NSMakeRange(5, 0)
            replacementRange:NSMakeRange(NSNotFound, 0)];
        BOOL marked = g_input.hasMarkedText;
        [g_input insertText:@"你好，世界" replacementRange:NSMakeRange(NSNotFound, 0)];
        BOOL ime_ok = marked && [g_input.string isEqualToString:@"你好，世界"];
        printf("IME marked=%d committed=%s ok=%d\n", marked,
            g_input.string.UTF8String, ime_ok);
        g_input.string = @"今天天气很好，我们去公园散步。";
        g_hint.hidden = YES;
        g_output.string = @"The weather is nice today; let's take a walk in the park.";
        g_status.stringValue = @"Apple 本地 · 中→英 · 42 ms";
        /* 复制按钮路径 */
        [g_target copyClicked:nil];
        NSString *pb = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        BOOL copy_ok = [pb isEqualToString:g_output.string];
        printf("COPY ok=%d\n", copy_ok);
        /* 离屏渲染 PNG */
        NSRect r = v.bounds;
        NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:r];
        [v cacheDisplayInRect:r toBitmapImageRep:rep];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        BOOL wrote = [png writeToFile:args[1] atomically:YES];
        printf("RENDER path=%s bytes=%lu ok=%d\n", args[1].UTF8String,
            (unsigned long)png.length, wrote);
        return (ime_ok && copy_ok && wrote) ? 0 : 1;
    }
    return 64;
}

/* ================= init ================= */
int bt_app_init(void) {
    @autoreleasepool {
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
        BOOL selftest = args.count > 1 && [args[1] hasPrefix:@"--selftest"];
        if (!selftest) {
            /* 单实例：已有同 bundle id 进程则唤起它并退出 */
            NSString *bid = NSBundle.mainBundle.bundleIdentifier;
            for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
                if ([app.bundleIdentifier isEqualToString:bid] &&
                    app.processIdentifier != NSProcessInfo.processInfo.processIdentifier) {
                    [[NSWorkspace sharedWorkspace] openURL:
                        [NSURL URLWithString:@"bloodtrans://open"]];
                    bt_log_ns(@"another instance running, exiting");
                    exit(0);
                }
            }
        }
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_target = [[BTTarget alloc] init];
        if (selftest) {
            [app finishLaunching];
            int rc = bt_selftest([args subarrayWithRange:NSMakeRange(1, args.count - 1)]);
            fflush(stdout);
            exit(rc);
        }
        g_status_item = [[NSStatusBar systemStatusBar]
            statusItemWithLength:NSSquareStatusItemLength];
        NSImage *icon = nil;
        NSString *iconPath = [NSBundle.mainBundle pathForResource:@"MenuBarTemplate" ofType:@"png"];
        if (iconPath) {
            icon = [[NSImage alloc] initWithContentsOfFile:iconPath];
            icon.size = NSMakeSize(18, 18);
            icon.template = YES;
        }
        if (icon) g_status_item.button.image = icon;
        else g_status_item.button.title = @"译";
        g_status_item.button.target = g_target;
        g_status_item.button.action = @selector(statusClicked:);
        [g_status_item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
        [[NSAppleEventManager sharedAppleEventManager]
            setEventHandler:g_target andSelector:@selector(handleURL:withReply:)
            forEventClass:kInternetEventClass andEventID:kAEGetURL];
        [app finishLaunching];
        bt_log_ns([NSString stringWithFormat:
            @"started status_item=1 icon=%d bundle=%@",
            icon != nil, NSBundle.mainBundle.bundleIdentifier]);
        if ([args containsObject:@"--open"]) bt_show_popover();
        return 0;
    }
}

@implementation BTTarget (URL)
- (void)handleURL:(NSAppleEventDescriptor *)event withReply:(NSAppleEventDescriptor *)reply {
    (void)reply;
    NSString *url = [event paramDescriptorForKeyword:keyDirectObject].stringValue;
    bt_log_ns([NSString stringWithFormat:@"url %@", url]);
    if ([url hasPrefix:@"bloodtrans://open"]) bt_show_popover();
    else if ([url hasPrefix:@"bloodtrans://settings"]) bt_show_settings();
}
@end
