//
//  sf_protect.m
//  SwapFix for iOS 17
//

#import "sf_protect.h"
#include <sys/sysctl.h>
#include <string.h>

// iOS SDK 不自带 libproc.h，这里只声明用到的两个符号
#define PROC_PIDPATHINFO_MAXSIZE (4 * 1024)
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

#define MEMORYSTATUS_CMD_GET_PRIORITY_LIST        1
#define MEMORYSTATUS_CMD_SET_PRIORITY_PROPERTIES  2

#define P_MEMSTAT_SUSPENDED 0x00000001

typedef struct {
    int32_t  pid;
    int32_t  priority;
    uint64_t user_data;
    int32_t  limit;
    uint32_t state;
} ms_priority_entry_t;

typedef struct {
    int32_t  priority;
    uint64_t user_data;
} ms_priority_props_t;

extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags,
                                void *buffer, size_t buffersize);

static NSMutableDictionary<NSString *, NSString *> *gAppCache; // app 目录 -> bundle id

@implementation SFProtect

+ (NSString *)bundleIDForAppDir:(NSString *)appDir
{
    if (!gAppCache) gAppCache = [NSMutableDictionary dictionary];
    NSString *cached = gAppCache[appDir];
    if (cached.length) return cached;

    NSString *plist = [appDir stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
    NSString *bid = info[@"CFBundleIdentifier"];
    if (bid.length) gAppCache[appDir] = bid;
    return bid;
}

+ (NSString *)appDirFromPath:(NSString *)path
{
    NSRange r = [path rangeOfString:@".app/" options:NSBackwardsSearch];
    if (r.location == NSNotFound) {
        if ([path hasSuffix:@".app"]) return path;
        return nil;
    }
    return [path substringToIndex:r.location + 4];
}

+ (NSInteger)tickWithProtectSet:(NSSet<NSString *> *)bids
                          dryRun:(BOOL)dryRun
                            log:(NSMutableArray<NSString *> *)log
{
    if (bids.count == 0) return 0;

    size_t size = 0x10000;
    void *buf = malloc(size);
    if (!buf) return 0;

    int rc = memorystatus_control(MEMORYSTATUS_CMD_GET_PRIORITY_LIST, 0, 0, buf, size);
    if (rc <= 0) {
        if (rc == 0) {
            // 缓冲区不够，放大一次
            size = 0x40000;
            buf = realloc(buf, size);
            if (!buf) return 0;
            rc = memorystatus_control(MEMORYSTATUS_CMD_GET_PRIORITY_LIST, 0, 0, buf, size);
        }
        if (rc <= 0) {
            [log addObject:[NSString stringWithFormat:@"GET_PRIORITY_LIST 失败 rc=%d", rc]];
            free(buf);
            return 0;
        }
    }

    NSInteger count = rc / (NSInteger)sizeof(ms_priority_entry_t);
    NSInteger changed = 0;
    ms_priority_entry_t *list = (ms_priority_entry_t *)buf;

    for (NSInteger i = 0; i < count; i++) {
        ms_priority_entry_t *e = &list[i];
        if (e->pid <= 0) continue;
        if (e->priority >= 95) continue;

        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (proc_pidpath(e->pid, path, sizeof(path)) <= 0) continue;

        NSString *p = [NSString stringWithUTF8String:path];
        NSString *appDir = [self appDirFromPath:p];
        if (!appDir) continue;
        if ([appDir hasPrefix:@"/Applications/"] || [appDir hasPrefix:@"/System/"]) continue;

        NSString *bid = [self bundleIDForAppDir:appDir];
        if (!bid.length || ![bids containsObject:bid]) continue;

        if (dryRun) {
            [log addObject:[NSString stringWithFormat:@"[dry] %@ pid=%d band %d → 95", bid, e->pid, e->priority]];
            changed++;
            continue;
        }

        ms_priority_props_t props;
        props.priority = 95;
        props.user_data = 0;
        int w = memorystatus_control(MEMORYSTATUS_CMD_SET_PRIORITY_PROPERTIES, e->pid, 0,
                                     &props, sizeof(props));
        if (w == 0) {
            [log addObject:[NSString stringWithFormat:@"%@ pid=%d band %d → 95", bid, e->pid, e->priority]];
            changed++;
        } else {
            [log addObject:[NSString stringWithFormat:@"%@ pid=%d 设置失败 rc=%d", bid, e->pid, w]];
        }
    }

    free(buf);
    return changed;
}

@end
