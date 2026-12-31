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
#import <ServiceManagement/ServiceManagement.h>
#import <Carbon/Carbon.h>
#import <AVFoundation/AVFoundation.h>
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
static NSTextField *g_title_label = nil;
static NSButton *g_settings_btn = nil;
static NSButton *g_history_btn = nil;
static NSView *g_main_view = nil;
static NSView *g_history_view = nil;
static NSView *g_current_popover_view = nil;
static NSButton *g_history_back_btn = nil;
static NSButton *g_history_clear_btn = nil;
static NSTextField *g_history_count_label = nil;
static NSTextField *g_history_empty_label = nil;
static NSButton *g_download_btn = nil;
static NSButton *g_cancel_btn = nil;
static NSWindow *g_settings_win = nil;
static NSTextField *g_set_base = nil;
static NSTextField *g_set_model = nil;
static NSSecureTextField *g_set_key = nil;
static NSTextField *g_set_status = nil;
static NSButton *g_login_check = nil;
static NSButton *g_autoclip_check = nil;
static NSButton *g_hotkey_btn = nil;
static NSView *g_dict_card = nil;
static NSTextField *g_dict_word_label = nil;
static NSTextField *g_dict_phonetic_label = nil;
static NSTextField *g_dict_body = nil;
static NSButton *g_dict_speak_btn = nil;
static NSString *g_dict_word = nil;
static CGFloat g_dict_shift = 0; /* 相对 464 基准高的位移：无卡 -38，有卡 卡高-38 */
static AVSpeechSynthesizer *g_tts = nil;
static NSTableView *g_history_table = nil;
static NSMutableArray<NSDictionary *> *g_history = nil;
static EventHotKeyRef g_hotkey_ref = NULL;
static BOOL g_hotkey_recording = NO;
static id g_hotkey_monitor = nil;
static void bt_show_popover(void);
static void bt_show_main_view(void);
static void bt_show_history_view(void);
static void bt_history_reload_table(void);
static void bt_history_add(NSString *text, int engine);
static void bt_history_load(void);
static void bt_history_clear(void);
static BOOL bt_is_single_english_word(NSString *text);
static void bt_fetch_dictionary(NSString *word, void (^done)(NSDictionary *card));
static void bt_dict_hide_card(void);
static void bt_dict_show_card(NSDictionary *card);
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
/* UI 只暴露 Bing/大模型两档（2026-12-31 用户定：Apple 语言包占硬盘不用）。
 * 内部引擎 id 不变：0 Apple（休眠）/1 Bing/2 大模型；seg 0=Bing、1=大模型。
 * 旧默认存的 Apple(0) 迁移为 Bing。 */
static int bt_seg_to_engine(NSInteger seg) { return seg == 1 ? 2 : 1; }
static NSInteger bt_engine_to_seg(int engine) { return engine == 2 ? 1 : 0; }
static int bt_saved_engine(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![d objectForKey:@"bt_engine"]) return 1; /* 默认 Bing */
    NSInteger e = [d integerForKey:@"bt_engine"];
    if (e != 1 && e != 2) { /* Apple 旧值迁移 */
        [d setInteger:1 forKey:@"bt_engine"];
        return 1;
    }
    return (int)e;
}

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
            bt_history_add(text, engine);
            bt_dict_hide_card();
            if (bt_is_single_english_word(text)) {
                bt_fetch_dictionary(text, ^(NSDictionary *card) {
                    if (token != g_flight_token || !card) return;
                    bt_dict_show_card(card);
                });
            }
        } else {
            bt_set_status(error ?: @"翻译失败");
        }
    });
}

/* ================= 历史记录 ================= */
static NSString *bt_history_path(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/BloodTrans"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"history.json"];
}
static void bt_history_load(void) {
    if (g_history) return;
    g_history = [NSMutableArray array];
    NSData *d = [NSData dataWithContentsOfFile:bt_history_path()];
    if (!d) return;
    id json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if ([json isKindOfClass:NSArray.class]) {
        for (id e in json)
            if ([e isKindOfClass:NSDictionary.class] && e[@"text"])
                [g_history addObject:e];
    }
    while (g_history.count > 20) [g_history removeLastObject];
}
static void bt_history_save(void) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:g_history ?: @[]
        options:NSJSONWritingPrettyPrinted error:nil];
    [d writeToFile:bt_history_path() atomically:YES];
}
static void bt_history_add(NSString *text, int engine) {
    bt_history_load();
    NSString *t = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!t.length) return;
    for (NSInteger i = (NSInteger)g_history.count - 1; i >= 0; i--)
        if ([g_history[i][@"text"] isEqualToString:t])
            [g_history removeObjectAtIndex:i];
    [g_history insertObject:@{@"text": t, @"engine": @(engine),
        @"ts": @([NSDate date].timeIntervalSince1970)} atIndex:0];
    while (g_history.count > 20) [g_history removeLastObject];
    bt_history_save();
    bt_history_reload_table();
}
static void bt_history_clear(void) {
    bt_history_load();
    [g_history removeAllObjects];
    bt_history_save();
    bt_history_reload_table();
}
static void bt_history_reload_table(void) {
    bt_history_load();
    if (g_history_table) [g_history_table reloadData];
    if (g_history_count_label)
        g_history_count_label.stringValue =
            [NSString stringWithFormat:@"%lu 条", (unsigned long)g_history.count];
    if (g_history_empty_label)
        g_history_empty_label.hidden = g_history.count > 0;
}

/* ================= 单词词典（dictionaryapi.dev 免费无 key） ================= */
static BOOL bt_is_single_english_word(NSString *text) {
    NSString *t = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (t.length < 1 || t.length > 40) return NO;
    for (NSUInteger i = 0; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        BOOL letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        if (!letter && c != '-' && c != '\'') return NO;
        if (i == 0 && !letter) return NO;
    }
    return YES;
}
static NSString *bt_pos_abbrev(NSString *pos) {
    static NSDictionary *map = nil;
    if (!map) map = @{@"noun": @"n.", @"verb": @"v.", @"adjective": @"adj.",
        @"adverb": @"adv.", @"pronoun": @"pron.", @"preposition": @"prep.",
        @"conjunction": @"conj.", @"interjection": @"interj.",
        @"determiner": @"det.", @"exclamation": @"excl."};
    return map[pos.lowercaseString] ?: (pos.length ? pos : @"");
}
static NSString *bt_truncate_def(NSString *def, NSUInteger maxLen) {
    NSString *t = [def stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (t.length <= maxLen) return t;
    return [[t substringToIndex:maxLen] stringByAppendingString:@"…"];
}
/* 释义批量译中文（Bing 数组端点一次请求）；失败回英文原文，不连带主译文。
 * 独立 task，不走 bt_http_json 以免覆盖 g_current_task 的取消目标。 */
static void bt_bing_translate_defs(NSArray<NSString *> *defs,
                                   void (^done)(NSArray<NSString *> *out)) {
    if (!defs.count) { done(defs); return; }
    NSMutableArray *escaped = [NSMutableArray array];
    for (NSString *d in defs) [escaped addObject:bt_html_escape(d)];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:
        @"https://edge.microsoft.com/translate/translatetext?from=en&to=zh-Hans"]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 8;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:escaped options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error || [(NSHTTPURLResponse *)resp statusCode] != 200 || !data) {
                    done(defs); return;
                }
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if (![json isKindOfClass:NSArray.class] || [json count] != defs.count) {
                    done(defs); return;
                }
                NSMutableArray *out = [NSMutableArray array];
                for (NSUInteger i = 0; i < defs.count; i++) {
                    NSString *t = nil;
                    NSArray *trs = json[i][@"translations"];
                    if ([trs isKindOfClass:NSArray.class] && trs.count)
                        t = trs[0][@"text"];
                    [out addObject:t.length ? bt_html_unescape(t) : defs[i]];
                }
                done(out);
            });
        }] resume];
}
/* 返回卡片数据 @{word, phonetic, meanings:[@{pos, defs:[中文释义]}]}，失败 nil */
static void bt_fetch_dictionary(NSString *word, void (^done)(NSDictionary *card)) {
    NSString *enc = [word.lowercaseString
        stringByAddingPercentEncodingWithAllowedCharacters:
            NSCharacterSet.URLPathAllowedCharacterSet];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://api.dictionaryapi.dev/api/v2/entries/en/%@", enc]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 10;
    [[NSURLSession.sharedSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error || [(NSHTTPURLResponse *)resp statusCode] != 200 || !data) {
                    done(nil); return;
                }
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if (![json isKindOfClass:NSArray.class] || ![json count]) { done(nil); return; }
                NSDictionary *entry = json[0];
                NSString *phonetic = entry[@"phonetic"];
                if (![phonetic isKindOfClass:NSString.class] || !phonetic.length) {
                    for (NSDictionary *ph in entry[@"phonetics"] ?: @[]) {
                        if ([ph[@"text"] isKindOfClass:NSString.class] &&
                            [ph[@"text"] length]) { phonetic = ph[@"text"]; break; }
                    }
                }
                if (![phonetic isKindOfClass:NSString.class]) phonetic = @"";
                NSMutableArray *meanings = [NSMutableArray array];
                NSMutableArray<NSString *> *allDefs = [NSMutableArray array];
                for (NSDictionary *m in entry[@"meanings"] ?: @[]) {
                    if (meanings.count >= 3) break;
                    NSMutableArray<NSString *> *defs = [NSMutableArray array];
                    for (NSDictionary *d in m[@"definitions"] ?: @[]) {
                        if (defs.count >= 2) break;
                        if ([d[@"definition"] isKindOfClass:NSString.class] &&
                            [d[@"definition"] length]) {
                            [defs addObject:bt_truncate_def(d[@"definition"], 140)];
                            [allDefs addObject:defs.lastObject];
                        }
                    }
                    if (defs.count)
                        [meanings addObject:@{@"pos": bt_pos_abbrev(m[@"partOfSpeech"] ?: @""),
                                              @"defs": defs}];
                }
                if (!meanings.count && !phonetic.length) { done(nil); return; }
                bt_bing_translate_defs(allDefs, ^(NSArray<NSString *> *zh) {
                    NSUInteger idx = 0;
                    NSMutableArray *outMeanings = [NSMutableArray array];
                    for (NSDictionary *m in meanings) {
                        NSMutableArray *defs = [NSMutableArray array];
                        for (NSUInteger i = 0; i < [m[@"defs"] count]; i++)
                            [defs addObject:bt_truncate_def(zh[idx++], 60)];
                        [outMeanings addObject:@{@"pos": m[@"pos"], @"defs": defs}];
                    }
                    done(@{@"word": word, @"phonetic": phonetic,
                           @"meanings": outMeanings});
                });
            });
        }] resume];
}
static void bt_speak_word(NSString *word) {
    if (!word.length) return;
    if (!g_tts) g_tts = [[AVSpeechSynthesizer alloc] init];
    [g_tts stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    AVSpeechUtterance *u = [AVSpeechUtterance speechUtteranceWithString:word];
    u.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
    [g_tts speakUtterance:u];
    bt_log_ns([NSString stringWithFormat:@"tts speak word=%@", word]);
}
/* ================= 全局热键（Carbon，不申请 TCC） ================= */
static NSString *bt_hotkey_display(UInt32 code, UInt32 mods) {
    static NSDictionary *names = nil;
    if (!names) names = @{@0:@"A",@1:@"S",@2:@"D",@3:@"F",@4:@"H",@5:@"G",@6:@"Z",
        @7:@"X",@8:@"C",@9:@"V",@11:@"B",@12:@"Q",@13:@"W",@14:@"E",@15:@"R",
        @16:@"Y",@17:@"T",@18:@"1",@19:@"2",@20:@"3",@21:@"4",@22:@"6",@23:@"5",
        @24:@"=",@25:@"9",@26:@"7",@27:@"-",@28:@"8",@29:@"0",@31:@"O",@32:@"U",
        @34:@"I",@35:@"P",@37:@"L",@38:@"J",@40:@"K",@45:@"N",@46:@"M",@49:@"Space",
        @36:@"↩",@48:@"⇥",@51:@"⌫",@122:@"F1",@120:@"F2",@99:@"F3",@118:@"F4",
        @96:@"F5",@97:@"F6",@98:@"F7",@100:@"F8",@101:@"F9",@109:@"F10",
        @103:@"F11",@111:@"F12"};
    NSMutableString *s = [NSMutableString string];
    if (mods & controlKey) [s appendString:@"⌃"];
    if (mods & optionKey) [s appendString:@"⌥"];
    if (mods & shiftKey) [s appendString:@"⇧"];
    if (mods & cmdKey) [s appendString:@"⌘"];
    [s appendString:names[@(code)] ?: [NSString stringWithFormat:@"Key%u", code]];
    return s;
}
static UInt32 bt_saved_hotkey_code(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:@"bt_hotkey_code"]
        ? (UInt32)[d integerForKey:@"bt_hotkey_code"] : 2; /* D */
}
static UInt32 bt_saved_hotkey_mods(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:@"bt_hotkey_mods"]
        ? (UInt32)[d integerForKey:@"bt_hotkey_mods"]
        : (controlKey | optionKey); /* ⌃⌥D，避开 BloodSnap OCR ⌃⌥T */
}
static OSStatus bt_hotkey_handler(EventHandlerCallRef next, EventRef event, void *ud) {
    (void)next; (void)event; (void)ud;
    dispatch_async(dispatch_get_main_queue(), ^{ bt_show_popover(); });
    return noErr;
}
static OSStatus bt_register_hotkey(UInt32 code, UInt32 mods) {
    static BOOL handlerInstalled = NO;
    if (!handlerInstalled) {
        EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
        InstallEventHandler(GetApplicationEventTarget(), bt_hotkey_handler,
            1, &spec, NULL, NULL);
        handlerInstalled = YES;
    }
    if (g_hotkey_ref) { UnregisterEventHotKey(g_hotkey_ref); g_hotkey_ref = NULL; }
    EventHotKeyID hid = {'BTRN', 1};
    OSStatus st = RegisterEventHotKey(code, mods, hid,
        GetApplicationEventTarget(), 0, &g_hotkey_ref);
    bt_log_ns([NSString stringWithFormat:@"hotkey register %@ code=%u mods=%u status=%d",
        bt_hotkey_display(code, mods), code, mods, (int)st]);
    return st;
}

/* ================= 弹窗 UI ================= */
@interface BTTarget : NSObject
- (void)translateClicked:(id)sender;
- (void)historyClicked:(id)sender;
- (void)historyPageClicked:(id)sender;
- (void)historyBackClicked:(id)sender;
- (void)clearHistory:(id)sender;
- (void)settingsClicked:(id)sender;
- (void)statusClicked:(id)sender;
- (void)menuAction:(NSMenuItem *)sender;
- (void)copyClicked:(id)sender;
- (void)speakClicked:(id)sender;
@end
static BTTarget *g_target = nil;
@implementation BTTarget
- (void)segChanged:(id)sender {
    (void)sender;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setInteger:bt_seg_to_engine(g_engine_seg.selectedSegment) forKey:@"bt_engine"];
    [d setInteger:g_dir_seg.selectedSegment forKey:@"bt_dir_mode"];
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    bt_history_load();
    return g_history.count;
}
- (id)tableView:(NSTableView *)tableView
    objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    (void)tableView; (void)column;
    bt_history_load();
    if (row < 0 || row >= (NSInteger)g_history.count) return @"";
    NSDictionary *e = g_history[row];
    NSString *text = [e[@"text"] stringByReplacingOccurrencesOfString:@"\n"
        withString:@" "];
    if (text.length > 26) text = [[text substringToIndex:26]
        stringByAppendingString:@"…"];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"MM-dd HH:mm";
    NSString *when = [f stringFromDate:
        [NSDate dateWithTimeIntervalSince1970:[e[@"ts"] doubleValue]]];
    return [NSString stringWithFormat:@"%@  ·  %@  ·  %@", text,
        bt_engine_name([e[@"engine"] intValue]), when];
}
- (void)historyClicked:(id)sender {
    (void)sender;
    NSInteger row = g_history_table.clickedRow;
    if (row < 0) row = g_history_table.selectedRow;
    bt_history_load();
    if (row < 0 || row >= (NSInteger)g_history.count) return;
    NSDictionary *e = g_history[row];
    bt_show_main_view();
    g_input.string = e[@"text"] ?: @"";
    g_hint.hidden = g_input.string.length > 0;
    g_engine_seg.selectedSegment = bt_engine_to_seg([e[@"engine"] intValue]);
    [self translateClicked:nil];
}
- (void)historyPageClicked:(id)sender {
    (void)sender;
    bt_show_history_view();
}
- (void)historyBackClicked:(id)sender {
    (void)sender;
    bt_show_main_view();
}
- (void)translateClicked:(id)sender {
    (void)sender;
    g_stash_text = g_input.string ?: @"";
    int engine = bt_seg_to_engine(g_engine_seg.selectedSegment);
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
- (void)speakClicked:(id)sender {
    (void)sender;
    bt_speak_word(g_dict_word);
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


/* 词典卡：译文区下方独立小卡；无卡时弹窗收短 38，不留空白。
 * 布局法：卡片底边固定 y=50，状态行不动，其余子视图按 shift 整体上下移，
 * 主视图高 = 464 + shift（无卡 426）。 */
static void bt_dict_layout(CGFloat cardHeight) {
    if (!g_main_view || !g_dict_card) return;
    CGFloat newShift = cardHeight > 0 ? cardHeight - 38 : -38;
    CGFloat delta = newShift - g_dict_shift;
    if (delta != 0) {
        for (NSView *sub in g_main_view.subviews) {
            if (sub == g_dict_card || sub == g_status) continue;
            NSRect f = sub.frame;
            f.origin.y += delta;
            sub.frame = f;
        }
        g_dict_shift = newShift;
    }
    NSRect vf = g_main_view.frame;
    vf.size.height = 464 + g_dict_shift;
    g_main_view.frame = vf;
    g_dict_card.frame = NSMakeRect(16, 50, 388, cardHeight);
    g_dict_card.hidden = cardHeight <= 0;
    if (g_popover && g_current_popover_view == g_main_view)
        g_popover.contentSize = vf.size;
}
static void bt_dict_hide_card(void) {
    g_dict_word = nil;
    bt_dict_layout(0);
}
static void bt_dict_show_card(NSDictionary *card) {
    if (!g_dict_card) return;
    g_dict_word = card[@"word"];
    g_dict_word_label.stringValue = card[@"word"] ?: @"";
    g_dict_phonetic_label.stringValue = card[@"phonetic"] ?: @"";
    /* 词性标签加粗着色 + 编号释义分行，字号 12（译文 14 小一档） */
    NSMutableAttributedString *body = [[NSMutableAttributedString alloc] init];
    NSFont *bodyFont = [NSFont systemFontOfSize:12];
    NSFont *posFont = [NSFont boldSystemFontOfSize:12];
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.lineSpacing = 2;
    ps.paragraphSpacing = 5;
    ps.headIndent = 30;
    NSArray *meanings = card[@"meanings"] ?: @[];
    for (NSUInteger i = 0; i < meanings.count; i++) {
        NSDictionary *m = meanings[i];
        NSArray *defs = m[@"defs"];
        for (NSUInteger j = 0; j < defs.count; j++) {
            if (body.length) [body appendAttributedString:
                [[NSAttributedString alloc] initWithString:@"\n"]];
            if (j == 0) {
                [body appendAttributedString:[[NSAttributedString alloc]
                    initWithString:[NSString stringWithFormat:@"%@  ", m[@"pos"]]
                    attributes:@{NSFontAttributeName: posFont,
                                 NSForegroundColorAttributeName: NSColor.controlAccentColor,
                                 NSParagraphStyleAttributeName: ps}]];
            } else {
                [body appendAttributedString:[[NSAttributedString alloc]
                    initWithString:@"      "
                    attributes:@{NSFontAttributeName: bodyFont,
                                 NSParagraphStyleAttributeName: ps}]];
            }
            NSString *line = defs.count > 1
                ? [NSString stringWithFormat:@"%lu. %@", (unsigned long)(j + 1), defs[j]]
                : defs[j];
            [body appendAttributedString:[[NSAttributedString alloc]
                initWithString:line
                attributes:@{NSFontAttributeName: bodyFont,
                             NSForegroundColorAttributeName: NSColor.labelColor,
                             NSParagraphStyleAttributeName: ps}]];
        }
    }
    g_dict_body.attributedStringValue = body;
    CGFloat bodyH = ceil([body boundingRectWithSize:NSMakeSize(364, 10000)
        options:NSStringDrawingUsesLineFragmentOrigin].size.height);
    CGFloat cardH = 34 + bodyH + 14; /* 头行 + 正文 + 上下内边距 */
    cardH = MIN(MAX(cardH, 64), 220);
    /* 先定卡高再排内部（头行贴顶、正文在其下） */
    bt_dict_layout(cardH);
    CGFloat w = g_dict_card.frame.size.width;
    g_dict_word_label.frame = NSMakeRect(12, cardH - 30, 200, 20);
    NSSize wordSize = [g_dict_word_label.stringValue sizeWithAttributes:
        @{NSFontAttributeName: [NSFont boldSystemFontOfSize:14]}];
    g_dict_phonetic_label.frame = NSMakeRect(12 + ceil(wordSize.width) + 8,
        cardH - 28, w - ceil(wordSize.width) - 70, 18);
    g_dict_speak_btn.frame = NSMakeRect(w - 38, cardH - 32, 26, 26);
    g_dict_body.frame = NSMakeRect(12, 8, w - 24, cardH - 42);
    bt_log_ns([NSString stringWithFormat:@"dict card word=%@ height=%.0f meanings=%lu",
        g_dict_word, cardH, (unsigned long)meanings.count]);
}

static NSView *bt_build_popover_view(void) {
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 464)];
    NSString *title = @"BloodTrans 翻译";
    NSSize titleSize = [title sizeWithAttributes:
        @{NSFontAttributeName: [NSFont boldSystemFontOfSize:15]}];
    CGFloat titleWidth = ceil(titleSize.width) + 10; /* NSTextField cell 内边距 */
    g_title_label = bt_label(title, NSMakeRect(16, 428, titleWidth, 22), 15, YES, nil);
    [v addSubview:g_title_label];
    g_settings_btn = [[NSButton alloc] initWithFrame:
        NSMakeRect(16 + titleWidth + 6, 425, 26, 26)];
    g_settings_btn.image = [NSImage imageWithSystemSymbolName:@"gearshape"
        accessibilityDescription:@"设置"];
    g_settings_btn.imagePosition = NSImageOnly;
    g_settings_btn.bordered = NO;
    g_settings_btn.toolTip = @"设置";
    g_settings_btn.target = g_target;
    g_settings_btn.action = @selector(settingsClicked:);
    [v addSubview:g_settings_btn];
    g_history_btn = [[NSButton alloc] initWithFrame:
        NSMakeRect(16 + titleWidth + 34, 425, 26, 26)];
    g_history_btn.image = [NSImage imageWithSystemSymbolName:@"clock.arrow.circlepath"
        accessibilityDescription:@"历史记录"];
    g_history_btn.imagePosition = NSImageOnly;
    g_history_btn.bordered = NO;
    g_history_btn.toolTip = @"历史记录";
    g_history_btn.target = g_target;
    g_history_btn.action = @selector(historyPageClicked:);
    [v addSubview:g_history_btn];
    g_dir_seg = [[NSSegmentedControl alloc] initWithFrame:NSMakeRect(212, 426, 192, 24)];
    g_dir_seg.segmentCount = 3;
    [g_dir_seg setLabel:@"自动" forSegment:0];
    [g_dir_seg setLabel:@"中→英" forSegment:1];
    [g_dir_seg setLabel:@"英→中" forSegment:2];
    g_dir_seg.selectedSegment =
        [[NSUserDefaults standardUserDefaults] integerForKey:@"bt_dir_mode"];
    [v addSubview:g_dir_seg];

    [v addSubview:bt_label(@"输入（查词 / 查句）", NSMakeRect(16, 404, 200, 18), 11, NO,
        NSColor.secondaryLabelColor)];
    [v addSubview:bt_text_scroll(NSMakeRect(16, 296, 388, 104), YES, &g_input)];
    g_hint = bt_label(@"粘贴或输入中文 / 英文…", NSMakeRect(24, 368, 300, 20), 14, NO,
        NSColor.placeholderTextColor);
    [v addSubview:g_hint];
    [[NSNotificationCenter defaultCenter] addObserverForName:NSTextDidChangeNotification
        object:g_input queue:nil usingBlock:^(NSNotification *n) {
            (void)n; g_hint.hidden = g_input.string.length > 0;
        }];

    g_engine_seg = [[NSSegmentedControl alloc] initWithFrame:NSMakeRect(16, 260, 180, 26)];
    g_engine_seg.segmentCount = 2;
    [g_engine_seg setLabel:@"Bing" forSegment:0];
    [g_engine_seg setLabel:@"大模型" forSegment:1];
    g_engine_seg.selectedSegment = bt_engine_to_seg(bt_saved_engine());
    [v addSubview:g_engine_seg];
    g_translate_btn = bt_button(@"翻译 ⌘⏎", NSMakeRect(292, 258, 112, 28),
        @selector(translateClicked:));
    g_translate_btn.keyEquivalent = @"\r";
    g_translate_btn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [v addSubview:g_translate_btn];

    [v addSubview:bt_label(@"译文", NSMakeRect(16, 236, 200, 18), 11, NO,
        NSColor.secondaryLabelColor)];
    [v addSubview:bt_text_scroll(NSMakeRect(16, 128, 388, 104), NO, &g_output)];

    g_copy_btn = bt_button(@"复制译文", NSMakeRect(16, 92, 92, 26), @selector(copyClicked:));
    [v addSubview:g_copy_btn];
    g_cancel_btn = bt_button(@"取消", NSMakeRect(340, 92, 64, 26), @selector(cancelClicked:));
    g_cancel_btn.hidden = YES;
    [v addSubview:g_cancel_btn];

    g_dict_card = [[NSView alloc] initWithFrame:NSMakeRect(16, 50, 388, 0)];
    g_dict_card.wantsLayer = YES;
    g_dict_card.layer.backgroundColor = NSColor.controlBackgroundColor.CGColor;
    g_dict_card.layer.borderColor = NSColor.separatorColor.CGColor;
    g_dict_card.layer.borderWidth = 1;
    g_dict_card.layer.cornerRadius = 8;
    g_dict_word_label = bt_label(@"", NSMakeRect(12, 0, 200, 20), 14, YES, nil);
    [g_dict_card addSubview:g_dict_word_label];
    g_dict_phonetic_label = bt_label(@"", NSMakeRect(120, 0, 200, 18), 12, NO,
        NSColor.secondaryLabelColor);
    [g_dict_card addSubview:g_dict_phonetic_label];
    g_dict_speak_btn = [[NSButton alloc] initWithFrame:NSMakeRect(350, 0, 26, 26)];
    g_dict_speak_btn.image = [NSImage imageWithSystemSymbolName:@"speaker.wave.2"
        accessibilityDescription:@"发音"];
    g_dict_speak_btn.imagePosition = NSImageOnly;
    g_dict_speak_btn.bordered = NO;
    g_dict_speak_btn.toolTip = @"发音";
    g_dict_speak_btn.target = g_target;
    g_dict_speak_btn.action = @selector(speakClicked:);
    [g_dict_card addSubview:g_dict_speak_btn];
    g_dict_body = bt_label(@"", NSMakeRect(12, 8, 364, 40), 12, NO, nil);
    g_dict_body.cell.wraps = YES;
    g_dict_body.cell.lineBreakMode = NSLineBreakByWordWrapping;
    g_dict_body.selectable = YES;
    [g_dict_card addSubview:g_dict_body];
    g_dict_card.hidden = YES;
    [v addSubview:g_dict_card];

    g_status = bt_label(@"选引擎后点翻译（⌘⏎），或复制文本后按热键打开自动翻译。",
        NSMakeRect(16, 14, 388, 32), 12, NO, NSColor.secondaryLabelColor);
    g_status.cell.wraps = YES;
    g_status.cell.lineBreakMode = NSLineBreakByWordWrapping;
    [v addSubview:g_status];

    g_main_view = v;
    g_dict_shift = 0;
    bt_dict_layout(0); /* 无卡基准高 426，不留空白 */
    g_engine_seg.target = g_target;
    g_engine_seg.action = @selector(segChanged:);
    g_dir_seg.target = g_target;
    g_dir_seg.action = @selector(segChanged:);
    g_current_popover_view = v;
    return v;
}

static NSView *bt_build_history_view(void) {
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 464)];
    g_history_back_btn = bt_button(@"返回", NSMakeRect(16, 424, 72, 28),
        @selector(historyBackClicked:));
    g_history_back_btn.image = [NSImage imageWithSystemSymbolName:@"chevron.left"
        accessibilityDescription:@"返回"];
    g_history_back_btn.imagePosition = NSImageLeft;
    [v addSubview:g_history_back_btn];
    [v addSubview:bt_label(@"历史记录", NSMakeRect(98, 428, 180, 22), 15, YES, nil)];
    g_history_count_label = bt_label(@"", NSMakeRect(304, 430, 100, 18), 11, NO,
        NSColor.secondaryLabelColor);
    g_history_count_label.alignment = NSTextAlignmentRight;
    [v addSubview:g_history_count_label];
    [v addSubview:bt_label(@"点一条回主页面回填并翻译",
        NSMakeRect(16, 404, 260, 18), 11, NO, NSColor.secondaryLabelColor)];

    NSScrollView *hsv = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 56, 388, 340)];
    hsv.hasVerticalScroller = YES;
    hsv.borderType = NSBezelBorder;
    g_history_table = [[NSTableView alloc] initWithFrame:hsv.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"history"];
    col.width = 380;
    col.title = @"";
    [g_history_table addTableColumn:col];
    g_history_table.headerView = nil;
    g_history_table.rowHeight = 17;
    g_history_table.intercellSpacing = NSMakeSize(3, 0);
    g_history_table.dataSource = (id<NSTableViewDataSource>)g_target;
    g_history_table.delegate = (id<NSTableViewDelegate>)g_target;
    g_history_table.target = g_target;
    g_history_table.action = @selector(historyClicked:);
    hsv.documentView = g_history_table;
    [v addSubview:hsv];
    g_history_empty_label = bt_label(@"暂无历史记录",
        NSMakeRect(16, 210, 388, 22), 13, NO, NSColor.secondaryLabelColor);
    g_history_empty_label.alignment = NSTextAlignmentCenter;
    [v addSubview:g_history_empty_label];

    g_history_clear_btn = bt_button(@"清空历史", NSMakeRect(16, 16, 92, 28),
        @selector(clearHistory:));
    [v addSubview:g_history_clear_btn];
    g_history_view = v;
    bt_history_reload_table();
    return v;
}

static void bt_set_popover_view(NSView *v) {
    g_current_popover_view = v;
    if (g_popover) {
        g_popover.contentViewController.view = v;
        g_popover.contentSize = v.frame.size;
    }
}
static void bt_show_main_view(void) {
    if (!g_main_view) bt_build_popover_view();
    bt_set_popover_view(g_main_view);
    if (g_popover.shown) {
        NSWindow *win = g_main_view.window;
        [win makeKeyAndOrderFront:nil];
        [win makeFirstResponder:g_input];
    }
}
static void bt_show_history_view(void) {
    if (!g_history_view) bt_build_history_view();
    bt_history_reload_table();
    bt_set_popover_view(g_history_view);
    if (g_popover.shown) {
        NSWindow *win = g_history_view.window;
        [win makeKeyAndOrderFront:nil];
        [win makeFirstResponder:g_history_table];
    }
}

__attribute__((unused)) static void bt_check_apple_status(void) {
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
        g_popover.contentSize = NSMakeSize(420, 426);
        NSViewController *vc = [[NSViewController alloc] init];
        vc.view = bt_build_popover_view();
        g_popover.contentViewController = vc;
    }
    if (g_popover.shown) { [g_popover close]; return; }
    bt_show_main_view(); /* 每次打开都回主页面 */
    [NSApp activateIgnoringOtherApps:YES];
    NSButton *btn = g_status_item.button;
    [g_popover showRelativeToRect:btn.bounds ofView:btn preferredEdge:NSRectEdgeMinY];
    NSWindow *win = g_popover.contentViewController.view.window;
    [win makeKeyAndOrderFront:nil];
    [win makeFirstResponder:g_input];
    /* popover 窗口刚 show 时可能还没成为 key，下一轮 runloop 再补一次焦点 */
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_popover.shown) {
            [win makeKeyAndOrderFront:nil];
            [win makeFirstResponder:g_input];
        }
    });
    bt_log_ns(@"popover shown");
    /* 打开时自动填剪贴板并翻译（设置开关，默认开）：
     * 与输入框现有内容相同不重复请求。 */
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL autoClip = [d objectForKey:@"bt_auto_clipboard"]
        ? [d boolForKey:@"bt_auto_clipboard"] : YES;
    if (autoClip) {
        NSString *clip = [[NSPasteboard.generalPasteboard
            stringForType:NSPasteboardTypeString]
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *cur = [g_input.string stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (clip.length && ![clip isEqualToString:cur]) {
            g_input.string = clip;
            g_hint.hidden = YES;
            bt_log_ns(@"autofill clipboard and translate");
            [g_target translateClicked:nil];
        }
    }
}

/* ================= 设置窗 ================= */
static void bt_show_settings(void) {
    if (!g_settings_win) {
        g_settings_win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 440, 360)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
            backing:NSBackingStoreBuffered defer:NO];
        g_settings_win.title = @"BloodTrans 设置";
        g_settings_win.releasedWhenClosed = NO;
        NSView *v = g_settings_win.contentView;
        [v addSubview:bt_label(@"大模型（OpenAI 兼容接口）", NSMakeRect(20, 318, 300, 20), 14, YES, nil)];
        [v addSubview:bt_label(@"Base URL", NSMakeRect(20, 286, 90, 20), 12, NO, nil)];
        g_set_base = [[NSTextField alloc] initWithFrame:NSMakeRect(116, 284, 304, 24)];
        [v addSubview:g_set_base];
        [v addSubview:bt_label(@"Model", NSMakeRect(20, 252, 90, 20), 12, NO, nil)];
        g_set_model = [[NSTextField alloc] initWithFrame:NSMakeRect(116, 250, 304, 24)];
        [v addSubview:g_set_model];
        [v addSubview:bt_label(@"API Key", NSMakeRect(20, 218, 90, 20), 12, NO, nil)];
        g_set_key = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(116, 216, 304, 24)];
        [v addSubview:g_set_key];
        [v addSubview:bt_label(@"Key 只存钥匙串，不落文件。留空保存 = 不改已存。",
            NSMakeRect(116, 192, 304, 18), 11, NO, NSColor.secondaryLabelColor)];
        NSButton *save = bt_button(@"保存", NSMakeRect(340, 152, 80, 28), @selector(saveSettings:));
        [v addSubview:save];
        NSButton *clear = bt_button(@"清除 Key", NSMakeRect(244, 152, 88, 28), @selector(clearKey:));
        [v addSubview:clear];
        g_login_check = [[NSButton alloc] initWithFrame:NSMakeRect(20, 124, 140, 22)];
        g_login_check.buttonType = NSButtonTypeSwitch;
        g_login_check.title = @"开机启动";
        g_login_check.target = g_target;
        g_login_check.action = @selector(toggleLoginItem:);
        [v addSubview:g_login_check];
        g_autoclip_check = [[NSButton alloc] initWithFrame:NSMakeRect(20, 96, 320, 22)];
        g_autoclip_check.buttonType = NSButtonTypeSwitch;
        g_autoclip_check.title = @"打开时自动填入剪贴板并翻译";
        g_autoclip_check.target = g_target;
        g_autoclip_check.action = @selector(toggleAutoClip:);
        [v addSubview:g_autoclip_check];
        [v addSubview:bt_label(@"全局热键", NSMakeRect(20, 64, 90, 20), 12, NO, nil)];
        g_hotkey_btn = bt_button(@"⌃⌥D", NSMakeRect(116, 60, 150, 26),
            @selector(recordHotkey:));
        [v addSubview:g_hotkey_btn];
        [v addSubview:bt_button(@"清空历史", NSMakeRect(332, 60, 88, 26),
            @selector(clearHistory:))];
        g_set_status = bt_label(@"", NSMakeRect(20, 10, 400, 44), 12, NO,
            NSColor.secondaryLabelColor);
        g_set_status.cell.wraps = YES;
        [v addSubview:g_set_status];
        [g_settings_win center];
    }
    g_set_base.stringValue = bt_llm_base_url();
    g_set_model.stringValue = bt_llm_model();
    g_set_key.stringValue = @"";
    g_set_key.placeholderString = bt_keychain_get().length ? @"已保存（留空不改）" : @"sk-…";
    NSUserDefaults *defs = NSUserDefaults.standardUserDefaults;
    g_autoclip_check.state = (![defs objectForKey:@"bt_auto_clipboard"] ||
        [defs boolForKey:@"bt_auto_clipboard"])
        ? NSControlStateValueOn : NSControlStateValueOff;
    if (!g_hotkey_recording)
        g_hotkey_btn.title = [NSString stringWithFormat:@"%@（点击录制）",
            bt_hotkey_display(bt_saved_hotkey_code(), bt_saved_hotkey_mods())];
    SMAppServiceStatus loginStatus = SMAppService.mainAppService.status;
    g_login_check.state = loginStatus == SMAppServiceStatusEnabled
        ? NSControlStateValueOn : NSControlStateValueOff;
    g_set_status.stringValue = loginStatus == SMAppServiceStatusRequiresApproval
        ? @"开机启动待批准：系统设置→通用→登录项里允许 BloodTrans。"
        : @"";
    [NSApp activateIgnoringOtherApps:YES];
    [g_settings_win makeKeyAndOrderFront:nil];
    [g_settings_win makeFirstResponder:g_set_base];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_settings_win.isVisible) {
            [g_settings_win makeKeyAndOrderFront:nil];
            if (![g_settings_win.firstResponder isKindOfClass:NSTextView.class])
                [g_settings_win makeFirstResponder:g_set_base];
        }
    });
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
- (void)toggleLoginItem:(id)sender {
    (void)sender;
    BOOL wantOn = g_login_check.state == NSControlStateValueOn;
    NSError *err = nil;
    BOOL ok = wantOn
        ? [SMAppService.mainAppService registerAndReturnError:&err]
        : [SMAppService.mainAppService unregisterAndReturnError:&err];
    SMAppServiceStatus status = SMAppService.mainAppService.status;
    /* 按系统真实状态回显，失败不假装成功 */
    g_login_check.state = status == SMAppServiceStatusEnabled
        ? NSControlStateValueOn : NSControlStateValueOff;
    if (ok && ((wantOn && status == SMAppServiceStatusEnabled) ||
               (!wantOn && status != SMAppServiceStatusEnabled))) {
        g_set_status.stringValue = wantOn ? @"开机启动已打开。" : @"开机启动已关闭。";
    } else if (status == SMAppServiceStatusRequiresApproval) {
        g_set_status.stringValue =
            @"开机启动待批准：系统设置→通用→登录项里允许 BloodTrans。";
    } else {
        g_set_status.stringValue = [NSString stringWithFormat:
            @"开机启动%@失败：%@", wantOn ? @"打开" : @"关闭",
            err.localizedDescription ?: @"未知错误"];
    }
    bt_log_ns([NSString stringWithFormat:@"login item wantOn=%d ok=%d status=%ld err=%@",
        wantOn, ok, (long)status, err.localizedDescription ?: @"-"]);
}
- (void)toggleAutoClip:(id)sender {
    (void)sender;
    BOOL on = g_autoclip_check.state == NSControlStateValueOn;
    [NSUserDefaults.standardUserDefaults setBool:on forKey:@"bt_auto_clipboard"];
    g_set_status.stringValue = on
        ? @"已打开：打开弹窗时自动填入剪贴板并翻译。"
        : @"已关闭：打开弹窗不再自动填剪贴板。";
}
- (void)clearHistory:(id)sender {
    (void)sender;
    bt_history_clear();
    g_set_status.stringValue = @"历史记录已清空。";
    bt_log_ns(@"history cleared");
}
- (void)recordHotkey:(id)sender {
    (void)sender;
    if (g_hotkey_recording) return;
    g_hotkey_recording = YES;
    g_hotkey_btn.title = @"按组合键…（Esc 取消）";
    g_set_status.stringValue = @"录制中：按带 ⌃/⌥/⌘ 的组合键，Esc 取消。";
    g_hotkey_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
        handler:^NSEvent *(NSEvent *e) {
            UInt32 code = e.keyCode;
            if (code == 53) { /* Esc */
                g_hotkey_recording = NO;
                [NSEvent removeMonitor:g_hotkey_monitor];
                g_hotkey_monitor = nil;
                g_hotkey_btn.title = [NSString stringWithFormat:@"%@（点击录制）",
                    bt_hotkey_display(bt_saved_hotkey_code(), bt_saved_hotkey_mods())];
                g_set_status.stringValue = @"已取消录制，热键不变。";
                return nil;
            }
            UInt32 mods = 0;
            if (e.modifierFlags & NSEventModifierFlagCommand) mods |= cmdKey;
            if (e.modifierFlags & NSEventModifierFlagControl) mods |= controlKey;
            if (e.modifierFlags & NSEventModifierFlagOption) mods |= optionKey;
            if (e.modifierFlags & NSEventModifierFlagShift) mods |= shiftKey;
            if (!(mods & (cmdKey | controlKey | optionKey))) {
                g_set_status.stringValue = @"组合键至少带 ⌃/⌥/⌘ 之一，继续录制…";
                return nil;
            }
            g_hotkey_recording = NO;
            [NSEvent removeMonitor:g_hotkey_monitor];
            g_hotkey_monitor = nil;
            UInt32 oldCode = bt_saved_hotkey_code();
            UInt32 oldMods = bt_saved_hotkey_mods();
            OSStatus st = bt_register_hotkey(code, mods);
            if (st == noErr) {
                NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
                [d setInteger:code forKey:@"bt_hotkey_code"];
                [d setInteger:mods forKey:@"bt_hotkey_mods"];
                g_hotkey_btn.title = [NSString stringWithFormat:@"%@（点击录制）",
                    bt_hotkey_display(code, mods)];
                g_set_status.stringValue = [NSString stringWithFormat:
                    @"全局热键已设为 %@，立即生效。", bt_hotkey_display(code, mods)];
            } else {
                bt_register_hotkey(oldCode, oldMods);
                g_hotkey_btn.title = [NSString stringWithFormat:@"%@（点击录制）",
                    bt_hotkey_display(oldCode, oldMods)];
                g_set_status.stringValue = [NSString stringWithFormat:
                    @"热键 %@ 注册失败（可能已被占用，status %d），已恢复 %@。",
                    bt_hotkey_display(code, mods), (int)st,
                    bt_hotkey_display(oldCode, oldMods)];
            }
            return nil;
        }];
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

/* ================= 主菜单 =================
 * LSUIElement 菜单栏 app 没有 nib 建的菜单时，⌘V/⌘C/⌘X/⌘A/⌘Z 没有
 * 菜单项承接 key equivalent，文本框收不到 paste: 等动作（2026-12-31
 * 用户实测键盘粘贴失败）。启动时建标准 mainMenu：App + Edit，
 * 动作 target=nil 走响应链到当前 firstResponder（输入框/字段编辑器）。 */
static NSMenuItem *bt_menu_item(NSString *title, SEL action, NSString *key,
                                NSEventModifierFlags mask) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
        action:action keyEquivalent:key];
    item.keyEquivalentModifierMask = mask;
    item.target = nil;
    return item;
}
static void bt_install_main_menu(void) {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"BloodTrans"];
    [appMenu addItem:bt_menu_item(@"退出 BloodTrans", @selector(terminate:), @"q",
        NSEventModifierFlagCommand)];
    appItem.submenu = appMenu;
    [mainMenu addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editMenu addItem:bt_menu_item(@"撤销", @selector(undo:), @"z",
        NSEventModifierFlagCommand)];
    [editMenu addItem:bt_menu_item(@"重做", @selector(redo:), @"Z",
        NSEventModifierFlagCommand | NSEventModifierFlagShift)];
    [editMenu addItem:NSMenuItem.separatorItem];
    [editMenu addItem:bt_menu_item(@"剪切", @selector(cut:), @"x",
        NSEventModifierFlagCommand)];
    [editMenu addItem:bt_menu_item(@"复制", @selector(copy:), @"c",
        NSEventModifierFlagCommand)];
    [editMenu addItem:bt_menu_item(@"粘贴", @selector(paste:), @"v",
        NSEventModifierFlagCommand)];
    [editMenu addItem:NSMenuItem.separatorItem];
    [editMenu addItem:bt_menu_item(@"全选", @selector(selectAll:), @"a",
        NSEventModifierFlagCommand)];
    editItem.submenu = editMenu;
    [mainMenu addItem:editItem];

    NSApp.mainMenu = mainMenu;
}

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
static void bt_pump_brief(void) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.15];
    while (deadline.timeIntervalSinceNow > 0) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
            untilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]
            inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
}
/* 合成 ⌘<char> keyDown 经 NSApp 分发，验 mainMenu key equivalent 路由 */
static void bt_send_cmd_key(NSWindow *win, NSString *ch, unsigned short keyCode,
                            NSView *focus) {
    for (int i = 0; i < 20 && !win.isKeyWindow; i++) {
        [NSApp activateIgnoringOtherApps:YES];
        [win makeKeyAndOrderFront:nil];
        if (focus) [win makeFirstResponder:focus];
        bt_pump_brief();
    }
    if (focus) [win makeFirstResponder:focus];
    [NSApp.mainMenu update];
    NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown
        location:NSMakePoint(10, 10) modifierFlags:NSEventModifierFlagCommand
        timestamp:NSProcessInfo.processInfo.systemUptime
        windowNumber:win.windowNumber context:nil
        characters:ch charactersIgnoringModifiers:ch
        isARepeat:NO keyCode:keyCode];
    [NSApp sendEvent:e];
    bt_pump_brief();
}
static void bt_set_pb(NSString *s) {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
}
/* 自测无 Blood 事件循环：排空队列并按 main.blood 同口径决策后执行 */
static void bt_selftest_drain(void) {
    while (g_ev_head != g_ev_tail) {
        BTEvent ev = g_events[g_ev_head];
        g_ev_head = (g_ev_head + 1) % BT_EV_CAP;
        if (ev.code != 1) continue;
        int engine = ev.a / 16, mode = ev.a % 16;
        int dir;
        if (mode == 1) dir = 2;
        else if (mode == 2) dir = 1;
        else {
            dir = 1;
            for (NSUInteger i = 0; i < g_stash_text.length; i++) {
                unichar c = [g_stash_text characterAtIndex:i];
                if (c >= 0x4E00 && c <= 0x9FFF) { dir = 2; break; }
            }
        }
        bt_app_execute(engine, dir);
    }
}
static BOOL bt_render_png(NSView *v, NSString *path) {
    NSRect r = v.bounds;
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:r];
    [v cacheDisplayInRect:r toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    BOOL wrote = [png writeToFile:path atomically:YES];
    printf("RENDER path=%s bytes=%lu ok=%d\n", path.UTF8String,
        (unsigned long)png.length, wrote);
    return wrote;
}
static BOOL bt_view_contains_class(NSView *v, Class cls) {
    if ([v isKindOfClass:cls]) return YES;
    for (NSView *sub in v.subviews)
        if (bt_view_contains_class(sub, cls)) return YES;
    return NO;
}
static int bt_selftest_history_ui(NSString *mainPath, NSString *historyPath) {
    int fails = 0;
    NSData *backup = [NSData dataWithContentsOfFile:bt_history_path()];
    /* 种子 20 条（测后恢复用户历史） */
    g_history = [NSMutableArray array];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    for (int i = 0; i < 20; i++) {
        NSString *text = i == 0 ? @"Knowledge is power."
            : [NSString stringWithFormat:@"History sample %02d for the secondary page.", i + 1];
        [g_history addObject:@{@"text": text, @"engine": @(i % 2 ? 2 : 1),
            @"ts": @(now - i * 3600)}];
    }
    bt_history_save();

    NSView *main = bt_build_popover_view();
    g_input.string = @"今天天气很好，我们去公园散步。";
    g_hint.hidden = YES;
    g_engine_seg.selectedSegment = 0;
    g_output.string = @"The weather is nice today; let's take a walk in the park.";
    g_status.stringValue = @"Bing · 中→英 · 42 ms";
    BOOL main_ok = main.frame.size.height == 426 &&
        !bt_view_contains_class(main, NSTableView.class) &&
        g_history_btn.image != nil &&
        [g_history_btn.toolTip isEqualToString:@"历史记录"] &&
        g_history_btn.frame.origin.x > NSMaxX(g_settings_btn.frame) &&
        fabs(NSMidY(g_history_btn.frame) - NSMidY(g_title_label.frame)) <= 2;
    printf("HISTORY-UI main-no-list-clock %s height=%.0f clock_x=%.0f gear_max_x=%.0f\n",
        main_ok ? "PASS" : "FAIL", main.frame.size.height,
        g_history_btn.frame.origin.x, NSMaxX(g_settings_btn.frame));
    if (!main_ok) fails++;
    if (!bt_render_png(main, mainPath)) fails++;

    [g_history_btn performClick:nil];
    bt_pump_brief();
    BOOL page_ok = g_current_popover_view == g_history_view &&
        g_history_table.numberOfRows == 20 &&
        [g_history_count_label.stringValue isEqualToString:@"20 条"];
    printf("HISTORY-UI open-secondary-20-rows %s rows=%ld count=%s\n",
        page_ok ? "PASS" : "FAIL", (long)g_history_table.numberOfRows,
        g_history_count_label.stringValue.UTF8String);
    if (!page_ok) fails++;
    if (!bt_render_png(g_history_view, historyPath)) fails++;

    [g_history_back_btn performClick:nil];
    bt_pump_brief();
    BOOL back_ok = g_current_popover_view == g_main_view;
    printf("HISTORY-UI back-to-main %s\n", back_ok ? "PASS" : "FAIL");
    if (!back_ok) fails++;

    [g_history_btn performClick:nil];
    [g_history_table selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
        byExtendingSelection:NO];
    int target = g_done_count + 1;
    [g_target historyClicked:nil];
    bt_selftest_drain();
    bt_pump_until_done(target, 25);
    BOOL refill_ok = g_current_popover_view == g_main_view &&
        [g_input.string isEqualToString:@"Knowledge is power."] &&
        g_output.string.length > 0 &&
        ![g_output.string isEqualToString:g_input.string];
    printf("HISTORY-UI click-refill-translate %s input=%s output=%s\n",
        refill_ok ? "PASS" : "FAIL", g_input.string.UTF8String,
        g_output.string.UTF8String);
    if (!refill_ok) fails++;

    [g_history_btn performClick:nil];
    [g_history_clear_btn performClick:nil];
    bt_pump_brief();
    NSData *cleared = [NSData dataWithContentsOfFile:bt_history_path()];
    id clearedJson = cleared ? [NSJSONSerialization JSONObjectWithData:cleared
        options:0 error:nil] : nil;
    BOOL clear_ok = g_history.count == 0 &&
        g_history_table.numberOfRows == 0 &&
        [clearedJson isKindOfClass:NSArray.class] && [clearedJson count] == 0 &&
        !g_history_empty_label.hidden;
    printf("HISTORY-UI clear-button %s count=%lu\n",
        clear_ok ? "PASS" : "FAIL", (unsigned long)g_history.count);
    if (!clear_ok) fails++;

    if (backup) [backup writeToFile:bt_history_path() atomically:YES];
    else [[NSFileManager defaultManager] removeItemAtPath:bt_history_path() error:nil];
    g_history = nil;
    bt_history_reload_table();
    bt_show_main_view();
    printf("HISTORY-UI done fails=%d\n", fails);
    return fails ? 1 : 0;
}
static int bt_selftest_paste(void) {
    int fails = 0;
    NSString *savedPB = [NSPasteboard.generalPasteboard
        stringForType:NSPasteboardTypeString];
    /* 主菜单结构 */
    NSMenu *edit = NSApp.mainMenu.itemArray.count > 1
        ? NSApp.mainMenu.itemArray[1].submenu : nil;
    BOOL menu_ok = edit != nil;
    for (NSString *k in @[@"z", @"Z", @"x", @"c", @"v", @"a"]) {
        BOOL found = NO;
        for (NSMenuItem *it in edit.itemArray)
            if ([it.keyEquivalent isEqualToString:k]) found = YES;
        menu_ok = menu_ok && found;
    }
    printf("PASTE-TEST mainmenu-edit %s\n", menu_ok ? "PASS" : "FAIL");
    if (!menu_ok) fails++;

    /* 弹窗输入框 ⌘V / ⌘X / ⌘Z，译文区 ⌘A+⌘C */
    NSView *v = bt_build_popover_view();
    NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(-3000, -3000, 420, 464)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    win.contentView = v;
    win.releasedWhenClosed = NO;
    [NSApp activateIgnoringOtherApps:YES];
    [win makeKeyAndOrderFront:nil];
    [win makeFirstResponder:g_input];
    bt_pump_brief();
    g_input.string = @"";
    bt_set_pb(@"粘贴测试 paste-ok");
    bt_send_cmd_key(win, @"v", 9, g_input);
    BOOL paste_ok = [g_input.string isEqualToString:@"粘贴测试 paste-ok"];
    printf("PASTE-TEST input-cmd-v %s text=%s\n", paste_ok ? "PASS" : "FAIL",
        g_input.string.UTF8String);
    if (!paste_ok) fails++;

    [g_input setSelectedRange:NSMakeRange(0, g_input.string.length)];
    bt_send_cmd_key(win, @"x", 7, g_input);
    NSString *pbAfterCut = [NSPasteboard.generalPasteboard
        stringForType:NSPasteboardTypeString];
    BOOL cut_ok = g_input.string.length == 0 &&
        [pbAfterCut isEqualToString:@"粘贴测试 paste-ok"];
    printf("PASTE-TEST input-cmd-x %s text=%s pb=%s\n", cut_ok ? "PASS" : "FAIL",
        g_input.string.UTF8String, (pbAfterCut ?: @"").UTF8String);
    if (!cut_ok) fails++;

    bt_send_cmd_key(win, @"z", 6, g_input);
    BOOL undo_ok = [g_input.string isEqualToString:@"粘贴测试 paste-ok"];
    printf("PASTE-TEST input-cmd-z-undo %s text=%s\n", undo_ok ? "PASS" : "FAIL",
        g_input.string.UTF8String);
    if (!undo_ok) fails++;

    g_output.string = @"output copy test 译文";
    [win makeFirstResponder:g_output];
    bt_pump_brief();
    bt_send_cmd_key(win, @"a", 0, g_output);
    BOOL sel_ok = g_output.selectedRange.length == g_output.string.length;
    bt_send_cmd_key(win, @"c", 8, g_output);
    NSString *pbAfterCopy = [NSPasteboard.generalPasteboard
        stringForType:NSPasteboardTypeString];
    BOOL copy_ok = sel_ok && [pbAfterCopy isEqualToString:g_output.string];
    printf("PASTE-TEST output-cmd-a-cmd-c %s sel=%lu pb=%s\n",
        copy_ok ? "PASS" : "FAIL", (unsigned long)g_output.selectedRange.length,
        (pbAfterCopy ?: @"").UTF8String);
    if (!copy_ok) fails++;
    [win close];

    /* 设置窗三字段 ⌘V */
    bt_show_settings();
    [g_settings_win setFrameOrigin:NSMakePoint(-3000, -3000)];
    struct { NSTextField *field; NSString *name; NSString *sentinel; } fields[3] = {
        {g_set_base, @"base", @"https://example.com/v1"},
        {g_set_model, @"model", @"test-model-x"},
        {g_set_key, @"key", @"sk-paste-test-123"},
    };
    for (int i = 0; i < 3; i++) {
        fields[i].field.stringValue = @"";
        bt_set_pb(fields[i].sentinel);
        [g_settings_win makeKeyAndOrderFront:nil];
        [g_settings_win makeFirstResponder:fields[i].field];
        bt_pump_brief();
        bt_send_cmd_key(g_settings_win, @"v", 9, fields[i].field);
        BOOL ok = [fields[i].field.stringValue isEqualToString:fields[i].sentinel];
        printf("PASTE-TEST settings-%s-cmd-v %s text=%s\n",
            fields[i].name.UTF8String, ok ? "PASS" : "FAIL",
            fields[i].field.stringValue.UTF8String);
        if (!ok) fails++;
        fields[i].field.stringValue = @"";
    }
    [g_settings_win close];

    if (savedPB) bt_set_pb(savedPB);
    printf("PASTE-TEST done fails=%d\n", fails);
    return fails ? 1 : 0;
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
        g_engine_seg.selectedSegment = 0; /* Bing */
        g_output.string = @"The weather is nice today; let's take a walk in the park.";
        g_status.stringValue = @"Bing · 中→英 · 42 ms";
        /* 复制按钮路径 */
        [g_target copyClicked:nil];
        NSString *pb = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        BOOL copy_ok = [pb isEqualToString:g_output.string];
        printf("COPY ok=%d\n", copy_ok);
        /* 设置齿轮紧跟标题同行，底部不再有文字「设置」按钮 */
        BOOL bottom_settings_found = NO;
        NSMutableArray<NSView *> *stack = [NSMutableArray arrayWithObject:v];
        while (stack.count) {
            NSView *cur = stack.lastObject;
            [stack removeLastObject];
            if ([cur isKindOfClass:NSButton.class] &&
                [((NSButton *)cur).title isEqualToString:@"设置"])
                bottom_settings_found = YES;
            [stack addObjectsFromArray:cur.subviews];
        }
        BOOL gear_layout_ok = g_settings_btn != nil &&
            g_settings_btn.image != nil &&
            [g_settings_btn.toolTip isEqualToString:@"设置"] &&
            g_settings_btn.frame.origin.x >= NSMaxX(g_title_label.frame) &&
            g_settings_btn.frame.origin.x - NSMaxX(g_title_label.frame) <= 8 &&
            fabs(NSMidY(g_settings_btn.frame) - NSMidY(g_title_label.frame)) <= 2 &&
            !bottom_settings_found;
        printf("SETTINGS-GEAR layout %s title_max_x=%.0f gear_x=%.0f tooltip=%s bottom_text_button=%d\n",
            gear_layout_ok ? "PASS" : "FAIL", NSMaxX(g_title_label.frame),
            g_settings_btn.frame.origin.x,
            (g_settings_btn.toolTip ?: @"-").UTF8String,
            bottom_settings_found);
        /* 离屏渲染 PNG */
        NSRect r = v.bounds;
        NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:r];
        [v cacheDisplayInRect:r toBitmapImageRep:rep];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        BOOL wrote = [png writeToFile:args[1] atomically:YES];
        printf("RENDER path=%s bytes=%lu ok=%d\n", args[1].UTF8String,
            (unsigned long)png.length, wrote);
        /* 齿轮点击打开现有设置窗 */
        [g_settings_btn performClick:nil];
        bt_pump_brief();
        BOOL gear_click_ok = g_settings_win != nil && g_settings_win.isVisible;
        printf("SETTINGS-GEAR click-open-settings %s visible=%d\n",
            gear_click_ok ? "PASS" : "FAIL", g_settings_win.isVisible);
        if (g_settings_win) {
            [g_settings_win setFrameOrigin:NSMakePoint(-3000, -3000)];
            [g_settings_win close];
        }
        return (ime_ok && copy_ok && gear_layout_ok && wrote && gear_click_ok) ? 0 : 1;
    }
    if ([mode isEqualToString:@"--selftest-paste"]) {
        return bt_selftest_paste();
    }
    if ([mode isEqualToString:@"--selftest-history-ui"] && args.count >= 3) {
        return bt_selftest_history_ui(args[1], args[2]);
    }
    if ([mode isEqualToString:@"--selftest-hotkey"]) {
        int fails = 0;
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        id savedAuto = [d objectForKey:@"bt_auto_clipboard"];
        [d setBool:NO forKey:@"bt_auto_clipboard"];
        if (!g_status_item) {
            g_status_item = [[NSStatusBar systemStatusBar]
                statusItemWithLength:NSSquareStatusItemLength];
            g_status_item.button.title = @"译";
        }
        printf("HOTKEY saved=%s code=%u mods=%u\n",
            bt_hotkey_display(bt_saved_hotkey_code(), bt_saved_hotkey_mods()).UTF8String,
            bt_saved_hotkey_code(), bt_saved_hotkey_mods());
        OSStatus st = bt_register_hotkey(80, controlKey | optionKey | shiftKey);
        BOOL reg_ok = st == noErr && g_hotkey_ref != NULL;
        printf("HOTKEY register-test-combo %s status=%d\n",
            reg_ok ? "PASS" : "FAIL", (int)st);
        if (!reg_ok) fails++;
        bt_pump_brief(); /* 等 status item 就绪 */
        bt_show_popover(); /* 等价热键 handler 的 toggle 动作 */
        for (int i = 0; i < 20 && !g_popover.shown; i++) bt_pump_brief();
        BOOL shown = g_popover.shown;
        printf("HOTKEY toggle-open %s shown=%d\n", shown ? "PASS" : "FAIL", shown);
        if (!shown) fails++;
        bt_show_popover();
        for (int i = 0; i < 20 && g_popover.shown; i++) bt_pump_brief();
        BOOL closed = !g_popover.shown;
        printf("HOTKEY toggle-close %s shown=%d\n", closed ? "PASS" : "FAIL",
            g_popover.shown);
        if (!closed) fails++;
        if (g_hotkey_ref) { UnregisterEventHotKey(g_hotkey_ref); g_hotkey_ref = NULL; }
        if (savedAuto) [d setObject:savedAuto forKey:@"bt_auto_clipboard"];
        else [d removeObjectForKey:@"bt_auto_clipboard"];
        printf("HOTKEY done fails=%d\n", fails);
        return fails ? 1 : 0;
    }
    if ([mode isEqualToString:@"--selftest-clipboard"]) {
        int fails = 0;
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        id savedAuto = [d objectForKey:@"bt_auto_clipboard"];
        NSInteger savedEngine = [d integerForKey:@"bt_engine"];
        NSInteger savedDir = [d integerForKey:@"bt_dir_mode"];
        NSString *savedPB = [NSPasteboard.generalPasteboard
            stringForType:NSPasteboardTypeString];
        if (!g_status_item) {
            g_status_item = [[NSStatusBar systemStatusBar]
                statusItemWithLength:NSSquareStatusItemLength];
            g_status_item.button.title = @"译";
        }
        [d setBool:NO forKey:@"bt_auto_clipboard"];
        bt_pump_brief(); /* 等 status item 就绪 */
        bt_show_popover();
        for (int i = 0; i < 20 && !g_popover.shown; i++) bt_pump_brief();
        bt_show_popover();
        for (int i = 0; i < 20 && g_popover.shown; i++) bt_pump_brief();
        g_engine_seg.selectedSegment = 0; /* Bing */
        g_dir_seg.selectedSegment = 0;
        g_input.string = @"";
        g_output.string = @"";
        bt_set_pb(@"Knowledge is power.");
        [d setBool:YES forKey:@"bt_auto_clipboard"];
        int target = g_done_count + 1;
        bt_show_popover();
        for (int i = 0; i < 20 && !g_popover.shown; i++) bt_pump_brief();
        printf("CLIPBOARD popover-shown=%d\n", g_popover.shown);
        bt_selftest_drain();
        bt_pump_until_done(target, 25);
        BOOL fill_ok = [g_input.string isEqualToString:@"Knowledge is power."];
        BOOL trans_ok = g_output.string.length > 0 &&
            ![g_output.string isEqualToString:g_input.string];
        printf("CLIPBOARD autofill %s input=%s\n", fill_ok ? "PASS" : "FAIL",
            g_input.string.UTF8String);
        printf("CLIPBOARD auto-translate %s output=%s\n",
            trans_ok ? "PASS" : "FAIL", g_output.string.UTF8String);
        if (!fill_ok) fails++;
        if (!trans_ok) fails++;
        bt_show_popover();
        for (int i = 0; i < 20 && g_popover.shown; i++) bt_pump_brief();
        int before = g_done_count;
        bt_show_popover(); /* 同剪贴板重开 */
        for (int i = 0; i < 20 && !g_popover.shown; i++) bt_pump_brief();
        bt_selftest_drain();
        bt_pump_brief();
        BOOL no_repeat = g_done_count == before;
        printf("CLIPBOARD same-no-retranslate %s done=%d\n",
            no_repeat ? "PASS" : "FAIL", g_done_count);
        if (!no_repeat) fails++;
        bt_show_popover(); bt_pump_brief();
        if (savedAuto) [d setObject:savedAuto forKey:@"bt_auto_clipboard"];
        else [d removeObjectForKey:@"bt_auto_clipboard"];
        [d setInteger:savedEngine forKey:@"bt_engine"];
        [d setInteger:savedDir forKey:@"bt_dir_mode"];
        if (savedPB) bt_set_pb(savedPB);
        printf("CLIPBOARD done fails=%d\n", fails);
        return fails ? 1 : 0;
    }
    if ([mode isEqualToString:@"--selftest-dict-ui"] && args.count >= 3) {
        NSView *v = bt_build_popover_view();
        g_engine_seg.selectedSegment = 0;
        g_dir_seg.selectedSegment = 2;
        g_input.string = args[1];
        g_hint.hidden = YES;
        g_stash_text = args[1];
        int target = g_done_count + 1;
        bt_app_execute(1, 1);
        bt_pump_until_done(target, 25);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
        while (g_dict_card.hidden && deadline.timeIntervalSinceNow > 0) bt_pump_brief();
        bt_pump_brief();
        BOOL wrote = bt_render_png(v, args[2]);
        printf("DICT-UI text=%s output=%s height=%.0f card_hidden=%d card_h=%.0f word=%s phonetic=%s body=%s wrote=%d\n",
            args[1].UTF8String, (g_output.string ?: @"").UTF8String,
            v.frame.size.height, g_dict_card.hidden,
            g_dict_card.frame.size.height,
            (g_dict_word_label.stringValue ?: @"").UTF8String,
            (g_dict_phonetic_label.stringValue ?: @"").UTF8String,
            (g_dict_body.stringValue ?: @"").UTF8String, wrote);
        if (!g_dict_card.hidden) {
            [g_dict_speak_btn performClick:nil];
            bt_pump_brief();
            printf("DICT-UI speak-clicked word=%s\n", (g_dict_word ?: @"").UTF8String);
        }
        return wrote ? 0 : 1;
    }
    if ([mode isEqualToString:@"--selftest-dict"]) {
        int fails = 0;
        BOOL word_ok = bt_is_single_english_word(@"serendipity") &&
            bt_is_single_english_word(@"well-known") &&
            !bt_is_single_english_word(@"hello world") &&
            !bt_is_single_english_word(@"你好") &&
            !bt_is_single_english_word(@"hello.");
        printf("DICT word-detect %s (sentence-no-request by gate)\n",
            word_ok ? "PASS" : "FAIL");
        if (!word_ok) fails++;
        __block NSDictionary *card = nil;
        __block BOOL dict_done = NO;
        bt_fetch_dictionary(@"serendipity", ^(NSDictionary *c) {
            card = c; dict_done = YES;
        });
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
        while (!dict_done && deadline.timeIntervalSinceNow > 0) bt_pump_brief();
        BOOL dict_ok = card && [card[@"phonetic"] length] > 0 &&
            [card[@"meanings"] count] > 0 &&
            [card[@"meanings"][0][@"pos"] isEqualToString:@"n."];
        printf("DICT serendipity %s phonetic=%s meanings=%s\n",
            dict_ok ? "PASS" : "FAIL",
            [(NSString *)(card[@"phonetic"] ?: @"(nil)") UTF8String],
            ([card[@"meanings"] description] ?: @"(nil)").UTF8String);
        if (!dict_ok) fails++;
        printf("DICT done fails=%d\n", fails);
        return fails ? 1 : 0;
    }
    if ([mode isEqualToString:@"--selftest-history"]) {
        int fails = 0;
        NSData *backup = [NSData dataWithContentsOfFile:bt_history_path()];
        NSView *v = bt_build_popover_view();
        (void)v;
        bt_build_history_view();
        bt_history_clear();
        g_engine_seg.selectedSegment = 0; /* Bing */
        g_dir_seg.selectedSegment = 0;
        for (NSString *text in @[@"History test alpha.",
                                 @"History test alpha.",
                                 @"History test beta."]) {
            g_stash_text = text;
            int target = g_done_count + 1;
            bt_app_execute(1, 1);
            bt_pump_until_done(target, 25);
        }
        bt_history_load();
        BOOL dedupe_ok = g_history.count == 2 &&
            [g_history[0][@"text"] isEqualToString:@"History test beta."] &&
            [g_history[1][@"text"] isEqualToString:@"History test alpha."];
        printf("HISTORY write-dedupe-top %s count=%lu top=%s\n",
            dedupe_ok ? "PASS" : "FAIL", (unsigned long)g_history.count,
            g_history.count ? [g_history[0][@"text"] UTF8String] : "-");
        if (!dedupe_ok) fails++;
        NSData *fileData = [NSData dataWithContentsOfFile:bt_history_path()];
        id fileJson = fileData ? [NSJSONSerialization JSONObjectWithData:fileData
            options:0 error:nil] : nil;
        BOOL file_ok = [fileJson isKindOfClass:NSArray.class] &&
            [fileJson count] == 2;
        printf("HISTORY file %s path=%s\n", file_ok ? "PASS" : "FAIL",
            bt_history_path().UTF8String);
        if (!file_ok) fails++;
        [g_history_table reloadData];
        [g_history_table selectRowIndexes:[NSIndexSet indexSetWithIndex:1]
            byExtendingSelection:NO];
        int target = g_done_count + 1;
        [g_target historyClicked:nil];
        bt_selftest_drain();
        bt_pump_until_done(target, 25);
        BOOL refill_ok = g_current_popover_view == g_main_view &&
            [g_input.string isEqualToString:@"History test alpha."] &&
            g_output.string.length > 0;
        printf("HISTORY click-refill-translate %s input=%s output=%s\n",
            refill_ok ? "PASS" : "FAIL", g_input.string.UTF8String,
            g_output.string.UTF8String);
        if (!refill_ok) fails++;
        bt_history_clear();
        NSData *cleared = [NSData dataWithContentsOfFile:bt_history_path()];
        id clearedJson = cleared ? [NSJSONSerialization JSONObjectWithData:cleared
            options:0 error:nil] : nil;
        BOOL clear_ok = g_history.count == 0 &&
            [clearedJson isKindOfClass:NSArray.class] && [clearedJson count] == 0;
        printf("HISTORY clear %s count=%lu\n", clear_ok ? "PASS" : "FAIL",
            (unsigned long)g_history.count);
        if (!clear_ok) fails++;
        if (backup) [backup writeToFile:bt_history_path() atomically:YES];
        else [[NSFileManager defaultManager] removeItemAtPath:bt_history_path()
            error:nil];
        g_history = nil;
        bt_history_load();
        bt_history_reload_table();
        printf("HISTORY done fails=%d\n", fails);
        return fails ? 1 : 0;
    }
    if ([mode isEqualToString:@"--selftest-default-engine"]) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        id saved = [d objectForKey:@"bt_engine"];
        [d removeObjectForKey:@"bt_engine"];
        NSView *v = bt_build_popover_view();
        (void)v;
        BOOL ui_ok = g_engine_seg.segmentCount == 2 &&
            g_engine_seg.selectedSegment == 0 &&
            [[g_engine_seg labelForSegment:0] isEqualToString:@"Bing"] &&
            [[g_engine_seg labelForSegment:1] isEqualToString:@"大模型"] &&
            g_download_btn == nil;
        printf("DEFAULT-ENGINE two-segments-bing-selected %s seg=%ld\n",
            ui_ok ? "PASS" : "FAIL", (long)g_engine_seg.selectedSegment);
        /* 旧 Apple 值迁移 */
        [d setInteger:0 forKey:@"bt_engine"];
        int migrated = bt_saved_engine();
        BOOL mig_ok = migrated == 1 && [d integerForKey:@"bt_engine"] == 1;
        printf("DEFAULT-ENGINE apple-migrates-bing %s engine=%d\n",
            mig_ok ? "PASS" : "FAIL", migrated);
        g_stash_text = @"Default engine test sentence.";
        int target = g_done_count + 1;
        bt_app_execute(bt_saved_engine(), 1);
        bt_pump_until_done(target, 25);
        BOOL trans_ok = g_output.string.length > 0;
        printf("DEFAULT-ENGINE bing-translate %s output=%s\n",
            trans_ok ? "PASS" : "FAIL", g_output.string.UTF8String);
        if (saved) [d setObject:saved forKey:@"bt_engine"];
        else [d removeObjectForKey:@"bt_engine"];
        return (ui_ok && mig_ok && trans_ok) ? 0 : 1;
    }
    if ([mode isEqualToString:@"--selftest-memory"]) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSInteger savedEngine = [d integerForKey:@"bt_engine"];
        NSInteger savedDir = [d integerForKey:@"bt_dir_mode"];
        [d setInteger:1 forKey:@"bt_engine"];
        [d setInteger:2 forKey:@"bt_dir_mode"];
        NSView *v = bt_build_popover_view();
        (void)v;
        BOOL ok = g_engine_seg.selectedSegment == 0 &&
            g_dir_seg.selectedSegment == 2;
        printf("MEMORY engine-dir-restore %s engine=%ld dir=%ld\n",
            ok ? "PASS" : "FAIL", (long)g_engine_seg.selectedSegment,
            (long)g_dir_seg.selectedSegment);
        [d setInteger:savedEngine forKey:@"bt_engine"];
        [d setInteger:savedDir forKey:@"bt_dir_mode"];
        return ok ? 0 : 1;
    }
    if ([mode isEqualToString:@"--selftest-login-item"] && args.count >= 2) {
        NSString *op = args[1];
        NSError *err = nil;
        BOOL ok = YES;
        if ([op isEqualToString:@"on"])
            ok = [SMAppService.mainAppService registerAndReturnError:&err];
        else if ([op isEqualToString:@"off"])
            ok = [SMAppService.mainAppService unregisterAndReturnError:&err];
        else if (![op isEqualToString:@"status"])
            return 64;
        SMAppServiceStatus status = SMAppService.mainAppService.status;
        printf("LOGIN op=%s ok=%d status=%ld enabled=%d err=%s\n",
            op.UTF8String, ok, (long)status,
            status == SMAppServiceStatusEnabled,
            (err.localizedDescription ?: @"-").UTF8String);
        if (!ok) return 1;
        if ([op isEqualToString:@"on"])
            return status == SMAppServiceStatusEnabled ? 0 : 1;
        if ([op isEqualToString:@"off"])
            return status != SMAppServiceStatusEnabled ? 0 : 1;
        return 0;
    }
    if ([mode isEqualToString:@"--selftest-settings-ui"] && args.count >= 2) {
        bt_show_settings();
        [g_settings_win setFrameOrigin:NSMakePoint(-3000, -3000)];
        bt_pump_brief();
        NSView *v = g_settings_win.contentView;
        NSRect r = v.bounds;
        NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:r];
        [v cacheDisplayInRect:r toBitmapImageRep:rep];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        BOOL wrote = [png writeToFile:args[1] atomically:YES];
        SMAppServiceStatus status = SMAppService.mainAppService.status;
        printf("SETTINGS-RENDER path=%s bytes=%lu ok=%d login_check=%ld login_status=%ld\n",
            args[1].UTF8String, (unsigned long)png.length, wrote,
            (long)g_login_check.state, (long)status);
        [g_settings_win close];
        return wrote ? 0 : 1;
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
        bt_install_main_menu();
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
        bt_register_hotkey(bt_saved_hotkey_code(), bt_saved_hotkey_mods());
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
