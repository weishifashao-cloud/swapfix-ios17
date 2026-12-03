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
        SFPrint(@"\n===== SwapFix 探测报告 =====");
        SFPrint(@"device=%@ osversion=%@", machine, osver);
        SFPrint(@"kernel base=0x%llx slide=0x%llx", k.base, k.slide);
        SFPrint(@"swap quad=0x%llx  vm_config=0x%llx", loc.swapQuad, loc.vmConfigAddr);
        for (NSString *line in loc.log) SFPrint(@"%@", line);
        SFPrint(@"--- 将执行 ---");
        for (NSString *s in r.applied) SFPrint(@"[OK] %@", s);
        for (NSString *s in r.skipped) SFPrint(@"[--] %@", s);
        for (NSString *s in r.errors) SFPrint(@"[!!] %@", s);
        SFPrint(@"===========================");
    }
}

static NSInteger ProtectTick(void)
{
    NSDictionary *prefs = LoadPrefs();
    NSArray *bids = prefs[@"protect_bids"];
    if (![bids isKindOfClass:[NSArray class]] || bids.count == 0) return 0;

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
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--probe") == 0) probe = YES;
            if (strcmp(argv[i], "--apply-once") == 0) once = YES;
        }

        NSString *machine = SysctlString("hw.machine") ?: @"?";
        NSString *osver = SysctlString("kern.osversion") ?: @"?";
        SFLog(@"swapfixd start (probe=%d once=%d) device=%@ os=%@", probe, once, machine, osver);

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
