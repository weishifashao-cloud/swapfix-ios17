//
//  main.m
//  swapfixd — SwapFix for iOS 17 (iPhone SE 2 / iPhone12,8 / 21D61)
//
//  用法:
//    swapfixd --probe        只读探测，打印报告后退出（推荐第一次先跑这个）
//    swapfixd --apply-once   跑一次应用流程后退出
//    swapfixd                常驻（LaunchDaemon）
//

#import <Foundation/Foundation.h>
#import "sf_kernel.h"
#import "sf_locate.h"
#import "sf_apply.h"
#import "sf_protect.h"

#include <sys/stat.h>
#include <sys/utsname.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <stdarg.h>
#include <string.h>
#include <time.h>

static NSString *gMobileHome = @"/var/mobile";
static NSString *gLogPath;
static NSString *gStatusPath;
static NSString *gPrefsPath;
static NSString *gBackupPath;
static NSString *gEnablePath;

static void SFLogv(NSString *fmt, va_list ap, BOOL echo)
{
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];

    if (echo) {
        fputs(line.UTF8String, stderr);
    }
    if (gLogPath.length) {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:gLogPath contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
        }
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        } @catch (NSException *e) {
            (void)e;
        }
    }
}

static void SFLog(NSString *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    SFLogv(fmt, ap, NO);
    va_end(ap);
}

static void SFPrint(NSString *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    SFLogv(fmt, ap, YES);
    va_end(ap);
}

static void TrimLog(void)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attr = [fm attributesOfItemAtPath:gLogPath error:nil];
    unsigned long long size = [[attr objectForKey:NSFileSize] unsignedLongLongValue];
    if (size < 256 * 1024) return;
    NSData *d = [NSData dataWithContentsOfFile:gLogPath];
    if (d.length < 128 * 1024) return;
    NSData *tail = [d subdataWithRange:NSMakeRange(d.length - 128 * 1024, 128 * 1024)];
    [tail writeToFile:gLogPath atomically:YES];
}

static NSString *SysctlString(const char *name)
{
    char buf[128] = {0};
    size_t len = sizeof(buf) - 1;
    if (sysctlbyname(name, buf, &len, NULL, 0) != 0) return nil;
    return [NSString stringWithUTF8String:buf];
}

static NSString *SwapUsageString(void)
{
    struct {
        uint64_t total;
        uint64_t avail;
        uint64_t used;
        uint32_t pagesize;
        int32_t  encrypted;
    } u;
    memset(&u, 0, sizeof(u));
    size_t len = sizeof(u);
    if (sysctlbyname("vm.swapusage", &u, &len, NULL, 0) != 0) return @"(读不到)";
    return [NSString stringWithFormat:@"total=%.1fMB used=%.1fMB free=%.1fMB page=%u",
            u.total / 1048576.0, u.used / 1048576.0, u.avail / 1048576.0, u.pagesize];
}

#pragma mark - 写入开关（先探测、确认后再开）

static BOOL ApplyEnabled(void)
{
    if (!gEnablePath) return NO;
    NSString *s = [NSString stringWithContentsOfFile:gEnablePath
                                            encoding:NSUTF8StringEncoding
                                               error:nil];
    if (!s) return NO;                       // 没这个文件 = 还没确认，只探测
    NSString *trimmed = [s stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return ![trimmed isEqualToString:@"0"];
}

static BOOL SetApplyEnabled(BOOL on)
{
    if (!gEnablePath) return NO;
    return [[NSString stringWithFormat:@"%d\n", on ? 1 : 0]
            writeToFile:gEnablePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

#pragma mark - 路径

static void SetupPaths(void)
{
    NSString *env = [[[NSProcessInfo processInfo] environment] objectForKey:@"CFFIXED_USER_HOME"];
    if (env.length && [env hasPrefix:@"/var/mobile"]) {
        gMobileHome = env;
    }

    NSString *prefsDir = [gMobileHome stringByAppendingPathComponent:@"Library/Preferences"];
    NSString *logsDir = [gMobileHome stringByAppendingPathComponent:@"Library/Logs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:prefsDir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:logsDir
                              withIntermediateDirectories:YES attributes:nil error:nil];

    gPrefsPath = [prefsDir stringByAppendingPathComponent:@"com.weishi.swapfix.plist"];
    gStatusPath = [prefsDir stringByAppendingPathComponent:@"com.weishi.swapfix.status.json"];
    gEnablePath = [prefsDir stringByAppendingPathComponent:@"com.weishi.swapfix.enabled"];
    gLogPath = [logsDir stringByAppendingPathComponent:@"swapfixd.log"];
    gBackupPath = [gMobileHome stringByAppendingPathComponent:@"swapfix.protect.backup.json"];
}

#pragma mark - 配置

static NSDictionary *LoadPrefs(void)
{
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:gPrefsPath];
    if (!d) return @{};

    // 保护列表丢了就用备份补
    if (!d[@"protect_bids"]) {
        NSArray *backup = [NSJSONSerialization JSONObjectWithData:
                           [NSData dataWithContentsOfFile:gBackupPath] options:0 error:nil];
        if ([backup isKindOfClass:[NSArray class]]) {
            NSMutableDictionary *m = [d mutableCopy];
            m[@"protect_bids"] = backup;
            d = m;
        }
    }
    return d;
}

static void BackupProtectList(NSArray *bids)
{
    if (![bids isKindOfClass:[NSArray class]]) return;
    NSData *d = [NSJSONSerialization dataWithJSONObject:bids options:0 error:nil];
    [d writeToFile:gBackupPath atomically:YES];
}

#pragma mark - 状态

static void WriteStatus(SFKernel *k, SFLocator *loc, SFApplyResult *r, NSString *mode)
{
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"time"] = @([[NSDate date] timeIntervalSince1970]);
    d[@"mode"] = mode ?: @"apply";
    d[@"device"] = SysctlString("hw.machine") ?: @"?";
    d[@"osversion"] = SysctlString("kern.osversion") ?: @"?";
    d[@"kernelReady"] = @(k.ready);
    d[@"readOnly"] = @(k.readOnly);
    d[@"enabled"] = @(ApplyEnabled());
    d[@"loadPath"] = k.loadPath ?: @"";
    d[@"loadError"] = k.loadError ?: @"";
    d[@"base"] = [NSString stringWithFormat:@"0x%llx", k.base];
    d[@"slide"] = [NSString stringWithFormat:@"0x%llx", k.slide];
    d[@"swapQuad"] = [NSString stringWithFormat:@"0x%llx", loc.swapQuad];
    d[@"vmConfig"] = [NSString stringWithFormat:@"0x%llx", loc.vmConfigAddr];

    NSMutableDictionary *ps = [NSMutableDictionary dictionary];
    for (NSString *key in loc.params) {
        SFParam *p = loc.params[key];
        ps[key] = @{
            @"addr": [NSString stringWithFormat:@"0x%llx", p.addr],
            @"found": @(p.found),
            @"verified": @(p.verified),
            @"old": @(p.oldValue),
            @"note": p.note ?: @"",
        };
    }
    d[@"params"] = ps;

    if (r) {
        d[@"applied"] = r.applied ?: @[];
        d[@"skipped"] = r.skipped ?: @[];
        d[@"errors"] = r.errors ?: @[];
    }
    d[@"log"] = loc.log ?: @[];

    NSData *json = [NSJSONSerialization dataWithJSONObject:d
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    [json writeToFile:gStatusPath atomically:YES];
}

#pragma mark - 主流程

static void RunApply(BOOL probeOnly)
{
    // 装完默认不写内核：必须先用 --probe 看报告，再 --enable。
    // 这样即使定位逻辑在这台机器上不成立，也不会写错地址。
    if (!probeOnly && !ApplyEnabled()) {
        SFLog(@"未启用（%@ 为空/为 0），本次只探测不写内核", gEnablePath.lastPathComponent);
        probeOnly = YES;
    }

    SFKernel *k = [SFKernel new];
    if (![k load]) {
        SFLog(@"内核访问不可用：%@", k.loadError);
        SFApplyResult *r = [SFApplyResult new];
        [r.errors addObject:k.loadError ?: @"内核访问不可用"];
        WriteStatus(k, [SFLocator new], r, probeOnly ? @"probe" : @"apply");
        return;
    }

    SFLog(@"kernel base=0x%llx slide=0x%llx via %@ readonly=%d",
          k.base, k.slide, k.loadPath.lastPathComponent, k.readOnly);

    SFLocator *loc = [SFLocator alloc];
    loc = [loc initWithKernel:k];
    [loc locateAll];
    for (NSString *line in loc.log) SFLog(@"%@", line);

    NSDictionary *prefs = LoadPrefs();
    BackupProtectList(prefs[@"protect_bids"]);

    NSMutableDictionary *targets = [NSMutableDictionary dictionary];
    targets[@"swap_gb"] = @([prefs[@"swap_gb"] doubleValue] > 0 ? [prefs[@"swap_gb"] doubleValue] : 2.0);
    // 没有这个键时默认打开（设置面板的 get 也返回 YES）
    targets[@"swap_all_apps"] = prefs[@"swap_all_apps"] ? @([prefs[@"swap_all_apps"] boolValue]) : @YES;
    targets[@"patch_vm_config"] = @([prefs[@"patch_vm_config"] boolValue]);
    targets[@"probe_only"] = @(probeOnly);

    SFApplyResult *r = [SFApply applyKernel:k locator:loc targets:targets];

    for (NSString *s in r.applied) SFLog(@"[OK] %@", s);
    for (NSString *s in r.skipped) SFLog(@"[--] %@", s);
    for (NSString *s in r.errors) SFLog(@"[!!] %@", s);

    WriteStatus(k, loc, r, probeOnly ? @"probe" : @"apply");

    if (probeOnly) {
        NSString *machine = SysctlString("hw.machine") ?: @"?";
        NSString *osver = SysctlString("kern.osversion") ?: @"?";
        SFPrint(@"\n===== SwapFix 只读探测报告 =====");
        SFPrint(@"device=%@  osversion=%@", machine, osver);
        SFPrint(@"libjailbreak=%@", k.loadPath ?: @"-");
        SFPrint(@"kernel base=0x%llx  slide=0x%llx  writable=%d", k.base, k.slide, !k.readOnly);
        SFPrint(@"vm.swapusage: %@", SwapUsageString());

        SFPrint(@"--- 内核段表 ---");
        for (NSString *name in k.segmentNames) {
            uint64_t va = 0, sz = 0;
            if ([k segmentNamed:name va:&va size:&sz]) {
                SFPrint(@"  %-14@ 0x%llx  size=0x%llx", name, va, sz);
            }
        }

        SFPrint(@"--- 已定位参数 ---");
        NSArray *keys = [loc.params.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *key in keys) {
            SFParam *p = loc.params[key];
            if (p.found && p.verified) {
                SFPrint(@"[+] %-18@ 0x%llx  %-18@ 当前=%llu",
                        key, p.addr, [k describeAddress:p.addr], p.oldValue);
            } else {
                SFPrint(@"[-] %-18@ %@", key, p.note ?: @"未定位");
            }
        }

        SFPrint(@"--- swap 结构 ---");
        SFPrint(@"  quad=0x%llx %@", loc.swapQuad,
                loc.swapQuad ? [k describeAddress:loc.swapQuad] : @"");
        SFPrint(@"  vm_config=0x%llx", loc.vmConfigAddr);

        SFPrint(@"--- 定位日志 ---");
        for (NSString *line in loc.log) SFPrint(@"%@", line);

        SFPrint(@"--- 将执行 ---");
        for (NSString *s in r.applied) SFPrint(@"[OK] %@", s);
        for (NSString *s in r.skipped) SFPrint(@"[--] %@", s);
        for (NSString *s in r.errors) SFPrint(@"[!!] %@", s);
        SFPrint(@"==============================");
        if (!ApplyEnabled()) {
            SFPrint(@"当前为只读模式。确认以上结果无误后执行：");
            SFPrint(@"  /var/jb/usr/local/bin/swapfixd --enable");
        }
    }
}

// 保护列表：优先读设置里的文本框（逗号分隔），再退回旧的数组
static NSArray<NSString *> *ProtectBIDs(NSDictionary *prefs)
{
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    id txt = prefs[@"protect_bids_text"];
    if ([txt isKindOfClass:[NSString class]] && [txt length]) {
        NSString *norm = [txt stringByReplacingOccurrencesOfString:@"，" withString:@","];
        for (NSString *piece in [norm componentsSeparatedByString:@","]) {
            NSString *t = [piece stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length) [out addObject:t];
        }
    }
    if (out.count == 0) {
        id arr = prefs[@"protect_bids"];
        if ([arr isKindOfClass:[NSArray class]]) [out addObjectsFromArray:arr];
    }
    return out;
}

static NSInteger ProtectTick(void)
{
    NSDictionary *prefs = LoadPrefs();
    NSArray *bids = ProtectBIDs(prefs);
    if (bids.count == 0) return 0;

    NSMutableArray<NSString *> *log = [NSMutableArray array];
    NSInteger n = [SFProtect tickWithProtectSet:[NSSet setWithArray:bids] dryRun:NO log:log];
    for (NSString *line in log) SFLog(@"%@", line);
    return n;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        SetupPaths();

        BOOL probe = NO, once = NO;
        int enable = -1;   // -1 不改，1 开，0 关
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--probe") == 0) probe = YES;
            if (strcmp(argv[i], "--apply-once") == 0) once = YES;
            if (strcmp(argv[i], "--enable") == 0) enable = 1;
            if (strcmp(argv[i], "--disable") == 0) enable = 0;
        }

        NSString *machine = SysctlString("hw.machine") ?: @"?";
        NSString *osver = SysctlString("kern.osversion") ?: @"?";
        SFLog(@"swapfixd start (probe=%d once=%d enable=%d) device=%@ os=%@",
              probe, once, enable, machine, osver);

        if (enable >= 0) {
            if (!SetApplyEnabled(enable == 1)) {
                SFPrint(@"写入开关失败：%@", gEnablePath);
                return 1;
            }
            SFPrint(enable ? @"已启用，开始应用内核参数" : @"已关闭，只探测不写。");
            if (enable == 0) return 0;
            RunApply(NO);
            return 0;
        }

        if (probe) {
            RunApply(YES);
            return 0;
        }

        RunApply(NO);
        if (once) return 0;

        // 常驻：配置变化重跑，定期补保护档位
        NSDate *prefsMTime = nil;
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:gPrefsPath error:nil];
        prefsMTime = attr.fileModificationDate;

        time_t lastProtect = 0;
        while (1) {
            @autoreleasepool {
                NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:gPrefsPath error:nil];
                NSDate *m = a.fileModificationDate;
                if (m && ![m isEqualToDate:prefsMTime]) {
                    prefsMTime = m;
                    SFLog(@"配置变化，重新应用");
                    RunApply(NO);
                }

                time_t now = time(NULL);
                if (now - lastProtect >= 20) {
                    lastProtect = now;
                    ProtectTick();
                    TrimLog();
                }
                sleep(5);
            }
        }
    }
    return 0;
}
