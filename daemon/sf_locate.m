//
//  sf_locate.m
//  SwapFix for iOS 17
//

#import "sf_locate.h"
#include <sys/sysctl.h>
#include <string.h>
#include <stdlib.h>
#include <stdarg.h>
#include <dispatch/dispatch.h>

typedef BOOL (^sf_scan_block)(uint64_t baseAddr, const uint8_t *buf, size_t len);

@interface SFLocator ()
- (void)logf:(NSString *)fmt, ...;
@end

@implementation SFParam
- (NSString *)description
{
    return [NSString stringWithFormat:@"%@ addr=0x%llx w=%d found=%d verified=%d old=0x%llx note=%@",
            _key, _addr, (int)_width, _found, _verified, _oldValue, _note ?: @""];
}
@end

#pragma mark - sysctl 读

static uint64_t sf_sysctl_u64(const char *name)
{
    uint64_t v = 0;
    size_t len = sizeof(v);
    if (sysctlbyname(name, &v, &len, NULL, 0) == 0) {
        if (len == 4) v &= 0xffffffffULL;
        return v;
    }
    uint32_t v32 = 0;
    len = sizeof(v32);
    if (sysctlbyname(name, &v32, &len, NULL, 0) == 0) {
        return v32;
    }
    return 0;
}

static const void *sf_memmem(const void *hay, size_t hlen, const void *needle, size_t nlen)
{
    if (!nlen || nlen > hlen) return NULL;
    const uint8_t *h = (const uint8_t *)hay;
    const uint8_t *n = (const uint8_t *)needle;
    for (size_t i = 0; i + nlen <= hlen; i++) {
        if (h[i] == n[0] && memcmp(h + i, n, nlen) == 0) return h + i;
    }
    return NULL;
}

#pragma mark - 模式匹配

// iOS 16/17 的 swap 三元组关系：
//   b = 17 * maxSegs / 10, c = 13 * maxSegs / 10, maxSegs = k * hiwater (k>=2)
// 16.1.1 实测 [256, 870, 665] 也满足（maxSegs=512, k=2）。
static BOOL sf_match_swap_triple(uint64_t hi, uint64_t b, uint64_t c)
{
    if (hi < 8 || hi > (1ULL << 20)) return NO;
    if (hi & (hi - 1)) return NO;
    if (b < 64 || c < 64 || b <= c) return NO;

    uint64_t m1 = (b * 10 + 8) / 17;   // 四舍五入
    uint64_t m2 = (c * 10 + 6) / 13;
    if (m1 != m2) return NO;
    if (m1 == 0 || (m1 % hi) != 0) return NO;

    uint64_t mult = m1 / hi;
    if (mult < 2 || mult > 8) return NO;

    if (b != (m1 * 17) / 10) return NO;
    if (c != (m1 * 13) / 10) return NO;
    return YES;
}

static BOOL sf_match_chunk(uint64_t chunk)
{
    if (chunk < 0x2000 || chunk > 0x40000) return NO;
    return (chunk & (chunk - 1)) == 0;
}

#pragma mark - SFLocator

@implementation SFLocator {
    uint64_t _swapQuad;
    uint64_t _vmConfig;
    NSMutableArray<NSNumber *> *_vmConfigCands;
    uint8_t *_buf;
    size_t _bufSize;
}

- (instancetype)initWithKernel:(SFKernel *)kernel
{
    self = [super init];
    if (self) {
        _kernel = kernel;
        _params = [NSMutableDictionary dictionary];
        _log = [NSMutableArray array];
        _vmConfigCands = [NSMutableArray array];
        _bufSize = 0x40000;
        _buf = malloc(_bufSize);
    }
    return self;
}

- (void)dealloc
{
    if (_buf) free(_buf);
}

- (void)logf:(NSString *)fmt, ...
{
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    [_log addObject:s];
}

- (SFParam *)paramForKey:(NSString *)key
{
    return _params[key];
}

- (uint64_t)swapQuad
{
    return _swapQuad;
}

- (uint64_t)vmConfigAddr
{
    return _vmConfig;
}

- (SFParam *)makeParam:(NSString *)key sysctl:(NSString *)sysctl width:(SFWidth)width
{
    SFParam *p = [SFParam new];
    p.key = key;
    p.sysctlName = sysctl;
    p.width = width;
    p.found = NO;
    if (sysctl.length) {
        p.oldValue = sf_sysctl_u64(sysctl.UTF8String);
    }
    _params[key] = p;
    return p;
}

#pragma mark 区域枚举

- (NSArray<NSString *> *)readableDataSegments
{
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in @[@"__DATA", @"__DATA_CONST", @"__DATA_DIRTY", @"__BOOTDATA"]) {
        uint64_t va = 0, sz = 0;
        if ([_kernel segmentNamed:n va:&va size:&sz] && sz > 0) {
            [out addObject:n];
        }
    }
    return out;
}

- (BOOL)scanVA:(uint64_t)va size:(uint64_t)size block:(sf_scan_block)block
{
    if (!_buf) return NO;
    BOOL stop = NO;
    uint64_t off = 0;
    while (off < size && !stop) {
        size_t n = (size_t)MIN((uint64_t)_bufSize, size - off);
        if (![_kernel read:va + off buf:_buf len:n]) {
            off += n;
            continue;
        }
        stop = block(va + off, _buf, n);
        off += n;
    }
    return stop;
}

#pragma mark 一次性找字符串 + 一次性找 oid

- (NSDictionary<NSString *, NSNumber *> *)findStrings:(NSArray<NSString *> *)names
{
    NSMutableDictionary *found = [NSMutableDictionary dictionary];

    for (NSString *seg in @[@"__TEXT", @"__TEXT_EXEC"]) {
        uint64_t va = 0, size = 0;
        if (![_kernel segmentNamed:seg va:&va size:&size] || size == 0) continue;

        [self scanVA:va size:size block:^BOOL(uint64_t baseAddr, const uint8_t *buf, size_t len) {
            for (NSString *name in names) {
                if (found[name]) continue;
                const char *s = name.UTF8String;
                size_t slen = strlen(s);
                if (slen == 0 || len < slen) continue;
                void *hit = (void *)sf_memmem(buf, len, s, slen);
                if (hit) {
                    size_t idx = (const uint8_t *)hit - buf;
                    if (idx == 0 || buf[idx - 1] == 0) {
                        found[name] = @(baseAddr + idx);
                    }
                }
            }
            return found.count >= names.count;
        }];

        if (found.count >= names.count) break;
    }
    return found;
}

// 扫一遍数据段，返回 目标地址 -> [name 字段地址...]
- (NSDictionary<NSNumber *, NSArray<NSNumber *> *> *)findOidNameFieldsForTargets:(NSArray<NSNumber *> *)targets
{
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (targets.count == 0) return out;

    typedef struct { uint64_t v[32]; } sf_masks_t;
    sf_masks_t masks;
    NSUInteger n = MIN(targets.count, (NSUInteger)32);
    for (NSUInteger i = 0; i < n; i++) {
        masks.v[i] = targets[i].unsignedLongLongValue & 0x0000FFFFFFFFFFFFULL;
    }

    for (NSString *seg in [self readableDataSegments]) {
        uint64_t va = 0, size = 0;
        if (![_kernel segmentNamed:seg va:&va size:&size] || size == 0) continue;

        [self scanVA:va size:size block:^BOOL(uint64_t baseAddr, const uint8_t *buf, size_t len) {
            for (size_t i = 0; i + 8 <= len; i += 8) {
                uint64_t q = 0;
                memcpy(&q, buf + i, 8);
                uint64_t m = q & 0x0000FFFFFFFFFFFFULL;
                for (NSUInteger k = 0; k < n; k++) {
                    if (m == masks.v[k]) {
                        NSNumber *key = targets[k];
                        NSMutableArray *arr = out[key];
                        if (!arr) { arr = [NSMutableArray array]; out[key] = arr; }
                        if (arr.count < 8) [arr addObject:@(baseAddr + i)];
                        break;
                    }
                }
            }
            return NO;
        }];
    }
    return out;
}

- (BOOL)verifyParam:(SFParam *)param oidNameFields:(NSArray<NSNumber *> *)ptrs
{
    uint64_t want = param.oldValue;
    NSMutableArray<NSNumber *> *verifiedHits = [NSMutableArray array];
    NSMutableString *dbg = [NSMutableString string];

    for (NSNumber *n in ptrs) {
        uint64_t nameField = n.unsignedLongLongValue;
        uint64_t arg1 = [_kernel read64:nameField - 0x10];
        uint64_t handler = [_kernel read64:nameField + 0x08];
        uint64_t fmtPtr = [_kernel read64:nameField + 0x10];

        [dbg appendFormat:@" oid@0x%llx arg1=0x%llx", nameField, arg1];

        if (![_kernel isKernelPointer:handler]) continue;

        // sysctl_oid.fmt 指向 1~2 字节的格式串，用来确认结构没认错
        char fmt[4] = {0};
        if (fmtPtr) [_kernel read:fmtPtr buf:fmt len:3];
        for (int i = 0; i < 3; i++) {
            if (fmt[i] && (fmt[i] < 0x20 || fmt[i] > 0x7e)) { fmt[0] = 0; break; }
        }
        if (fmt[0] == 0) continue;

        uint64_t cands[4] = {0, 0, 0, 0};
        int nc = 0;
        if ([_kernel isKernelPointer:arg1]) {
            cands[nc++] = arg1;                 // 普通 SYSCTL_*
            uint64_t spec = [_kernel read64:arg1];
            if ([_kernel isKernelPointer:spec]) {
                cands[nc++] = spec;             // EXPERIMENT_FACTOR_* 的 spec->ptr
            }
        }

        for (int i = 0; i < nc; i++) {
            uint64_t c = cands[i];
            if (![_kernel isKernelPointer:c]) continue;
            uint64_t got = (param.width == SFWidth64) ? [_kernel read64:c] : [_kernel read32:c];
            if (got == want) {
                [verifiedHits addObject:@(c)];
            }
        }
    }

    NSMutableOrderedSet *uniq = [NSMutableOrderedSet orderedSetWithArray:verifiedHits];
    if (uniq.count == 1) {
        param.addr = [[uniq objectAtIndex:0] unsignedLongLongValue];
        param.found = YES;
        param.verified = YES;
        param.note = ptrs.count ? @"OID 校验通过" : @"没找到 oid";
        return YES;
    }
    if (uniq.count > 1) {
        param.note = [NSString stringWithFormat:@"多个候选都能匹配，拒绝写入 (%@)", dbg];
        return NO;
    }
    param.note = [NSString stringWithFormat:@"候选与 sysctl 当前值(%llu)不符 (%@)", want, dbg];
    return NO;
}

- (void)resolveAllSysctls
{
    struct { const char *key; const char *sysctl; SFWidth w; } table[] = {
        {"swap_all_apps",      "kern.memorystatus_swap_all_apps",                     SFWidth32},
        {"freeze_ratio",       "kern.memorystatus_freeze_private_shared_pages_ratio",  SFWidth32},
        {"freeze_cand_band",   "kern.memorystatus_freeze_max_candidate_band",          SFWidth32},
        {"freeze_min_procs",   "kern.memorystatus_freeze_min_processes",               SFWidth32},
        {"freeze_pages_min",   "kern.memorystatus_freeze_pages_min",                   SFWidth32},
        {"freeze_pages_max",   "kern.memorystatus_freeze_pages_max",                   SFWidth32},
        {"freeze_procs_max",   "kern.memorystatus_freeze_processes_max",               SFWidth32},
        {"freeze_demotions",   "kern.memorystatus_max_freeze_demotions_daily",         SFWidth32},
        {"freeze_budget",      "kern.memorystatus_freeze_budget_pages_remaining",      SFWidth64},
    };
    const size_t count = sizeof(table) / sizeof(table[0]);

    NSMutableArray<NSString *> *shortNames = [NSMutableArray array];
    NSMutableArray<SFParam *> *paramList = [NSMutableArray array];

    for (size_t i = 0; i < count; i++) {
        NSString *key = [NSString stringWithUTF8String:table[i].key];
        NSString *full = [NSString stringWithUTF8String:table[i].sysctl];
        SFParam *p = [self makeParam:key sysctl:full width:table[i].w];
        [paramList addObject:p];

        NSString *shortName = full;
        NSRange dot = [full rangeOfString:@"." options:NSBackwardsSearch];
        if (dot.location != NSNotFound) shortName = [full substringFromIndex:dot.location + 1];
        [shortNames addObject:shortName];
    }

    NSDictionary<NSString *, NSNumber *> *strAddrs = [self findStrings:shortNames];

    NSMutableArray<NSNumber *> *targets = [NSMutableArray array];
    for (NSString *sn in shortNames) {
        NSNumber *a = strAddrs[sn];
        if (a) [targets addObject:a];
    }
    NSDictionary<NSNumber *, NSArray<NSNumber *> *> *oidFields =
        [self findOidNameFieldsForTargets:targets];

    for (NSUInteger i = 0; i < paramList.count; i++) {
        SFParam *p = paramList[i];
        NSString *sn = shortNames[i];
        NSNumber *strAddr = strAddrs[sn];
        if (!strAddr) {
            p.note = @"内核里没找到 sysctl 名字字符串（该版本可能移除了这个参数）";
            [self logf:@"[-] %@ : %@", p.key, p.note];
            continue;
        }
        NSArray *fields = oidFields[strAddr] ?: @[];
        if (fields.count == 0) {
            p.note = @"没找到引用该名字的 sysctl_oid";
            [self logf:@"[-] %@ : %@", p.key, p.note];
            continue;
        }
        BOOL ok = [self verifyParam:p oidNameFields:fields];
        if (ok) {
            [self logf:@"[+] %@ @0x%llx old=%llu", p.key, p.addr, p.oldValue];
        } else {
            [self logf:@"[-] %@ : %@", p.key, p.note];
        }
    }
}

#pragma mark swap 四元组 + config 对

- (void)locateSwapQuad
{
    SFParam *p = [self makeParam:@"swap_quad" sysctl:nil width:SFWidth64];

    for (NSString *seg in @[@"__DATA", @"__DATA_CONST", @"__DATA_DIRTY"]) {
        uint64_t va = 0, size = 0;
        if (![_kernel segmentNamed:seg va:&va size:&size] || size < 32) continue;

        __block uint64_t hit = 0;
        [self scanVA:va size:size block:^BOOL(uint64_t baseAddr, const uint8_t *buf, size_t len) {
            if (len < 32) return NO;
            for (size_t i = 0; i + 32 <= len; i += 8) {
                uint64_t chunk = 0, hi = 0, b = 0, c = 0;
                memcpy(&chunk, buf + i, 8);
                if (!sf_match_chunk(chunk)) continue;
                memcpy(&hi, buf + i + 8, 8);
                memcpy(&b, buf + i + 16, 8);
                memcpy(&c, buf + i + 24, 8);
                if (sf_match_swap_triple(hi, b, c)) {
                    hit = baseAddr + i;
                    return YES;
                }
            }
            return NO;
        }];

        if (hit) {
            _swapQuad = hit;
            p.addr = hit;
            p.found = YES;
            p.verified = YES;
            p.oldValue = [_kernel read64:hit + 16];
            uint64_t chunk = [_kernel read64:hit];
            p.note = [NSString stringWithFormat:@"chunk=%llu hiwater=%llu reclaim=%llu min=%llu (%@)",
                      chunk, [_kernel read64:hit + 8],
                      [_kernel read64:hit + 16], [_kernel read64:hit + 24], seg];
            [self logf:@"[+] swap quad @0x%llx %@", hit, p.note];
            if (chunk == 65536) {
                [self logf:@"[i] chunk=64KB：这台机器启动时 swap 已启用，vm_config 应该是通的"];
            } else if (chunk == 262144) {
                [self logf:@"[i] chunk=256KB：启动时 swap_all_apps=0，要真正写盘需打开「强制 iPad swap 通路」"];
            }
            return;
        }
    }

    p.note = @"没扫描到 swap 三元组（内核结构可能变化，需更新匹配规则）";
    [self logf:@"[-] %@", p.note];
}

- (int)swapFilesOnDisk
{
    int files = 0;
    for (int i = 0; i < 64; i++) {
        NSString *path = [NSString stringWithFormat:@"/private/var/vm/swapfile%d", i];
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) files++;
    }
    return files;
}

- (void)locateSwapConfig
{
    SFParam *p = [self makeParam:@"swap_config" sysctl:nil width:SFWidth32];
    if (!_swapQuad) {
        p.note = @"依赖 swap quad，未定位";
        return;
    }

    int files = [self swapFilesOnDisk];

    // 结构顺序：vm_num_swap_files_config, vm_num_swap_files, vm_num_pinned_swap_files
    uint64_t window = 0x40000;
    uint64_t start = (_swapQuad > window) ? _swapQuad - window : _swapQuad;
    size_t size = (size_t)(window + 0x10000);
    uint8_t *buf = malloc(size);
    if (!buf) return;
    if (![_kernel read:start buf:buf len:size]) {
        // 大窗口可能跨段失败，退回到紧邻窗口
        size = 0x10000;
        start = (_swapQuad > 0x8000) ? _swapQuad - 0x8000 : _swapQuad;
        buf = realloc(buf, size);
        if (!buf || ![_kernel read:start buf:buf len:size]) {
            free(buf);
            p.note = @"读取 swap quad 附近内存失败";
            return;
        }
    }

    NSMutableArray<NSNumber *> *hits = [NSMutableArray array];
    for (size_t i = 0; i + 12 <= size; i += 4) {
        int32_t a = 0, b = 0, c = 0;
        memcpy(&a, buf + i, 4);
        memcpy(&b, buf + i + 4, 4);
        memcpy(&c, buf + i + 8, 4);
        if (a < 4 || a > 64) continue;
        if (b < 0 || b > a) continue;
        if (b != files) continue;
        if (c != 0) continue;              // vm_num_pinned_swap_files
        [hits addObject:@(start + i)];
    }
    free(buf);

    if (hits.count == 0) {
        p.note = [NSString stringWithFormat:@"附近没找到 (config, files=%d, pinned=0) 结构", files];
        [self logf:@"[-] %@", p.note];
        return;
    }

    uint64_t best = 0, bestDist = UINT64_MAX;
    for (NSNumber *n in hits) {
        uint64_t a = n.unsignedLongLongValue;
        uint64_t d = (a > _swapQuad) ? (a - _swapQuad) : (_swapQuad - a);
        if (d < bestDist) { bestDist = d; best = a; }
    }

    p.addr = best;
    p.found = YES;
    p.verified = (hits.count <= 3);
    p.oldValue = [_kernel read32:best];
    p.note = [NSString stringWithFormat:@"config=%u files=%u pinned=%u（候选 %lu 个，磁盘 files=%d）",
              [_kernel read32:best], [_kernel read32:best + 4], [_kernel read32:best + 8],
              (unsigned long)hits.count, files];
    [self logf:@"[+] swap config @0x%llx %@", best, p.note];
}

#pragma mark 覆盖文件（可选）

- (NSDictionary *)overrides
{
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = @"/var/mobile/Library/Preferences/com.weishi.swapfix.offsets.plist";
        d = [NSDictionary dictionaryWithContentsOfFile:path];
    });
    return d;
}

- (uint64_t)overrideValueForKey:(NSString *)key
{
    id v = [self overrides][key];
    if ([v isKindOfClass:[NSNumber class]]) return [v unsignedLongLongValue];
    if ([v isKindOfClass:[NSString class]]) {
        unsigned long long x = 0;
        if ([[NSScanner scannerWithString:v] scanHexLongLong:&x]) return x;
    }
    return 0;
}

#pragma mark vm_config

- (void)locateVMConfig
{
    SFParam *p = [self makeParam:@"vm_config" sysctl:nil width:SFWidth32];

    uint64_t ov = [self overrideValueForKey:@"vm_config"];
    if (ov) {
        uint32_t a = [_kernel read32:ov], c = [_kernel read32:ov + 8];
        uint32_t e = [_kernel read32:ov + 16];
        if (a == 1 && c == 1 && e == 0) {
            _vmConfig = ov;
            p.addr = ov;
            p.found = YES;
            p.verified = YES;
            p.oldValue = e;
            p.note = [NSString stringWithFormat:@"vm_config @0x%llx（手动覆盖，模式校验通过）", ov];
            [self logf:@"[+] %@", p.note];
            return;
        }
        [self logf:@"[-] 覆盖的 vm_config 0x%llx 校验不通过，忽略", ov];
    }

    for (NSString *seg in @[@"__DATA", @"__DATA_DIRTY"]) {
        uint64_t va = 0, size = 0;
        if (![_kernel segmentNamed:seg va:&va size:&size] || size < 32) continue;

        [self scanVA:va size:size block:^BOOL(uint64_t baseAddr, const uint8_t *buf, size_t len) {
            for (size_t i = 0; i + 24 <= len; i += 4) {
                uint32_t a = 0, b = 0, c = 0, d = 0, e = 0;
                memcpy(&a, buf + i, 4);
                if (a != 1) continue;
                memcpy(&b, buf + i + 4, 4);
                memcpy(&c, buf + i + 8, 4);
                memcpy(&d, buf + i + 12, 4);
                memcpy(&e, buf + i + 16, 4);
                // struct vm_config: compressor_is_present=1, swap_is_present=1
                if (c == 1 && b <= 1 && d <= 1 && e == 0) {
                    // 结构后面通常是 4 字节填充 0
                    uint32_t pad = 0;
                    memcpy(&pad, buf + i + 20, 4);
                    if (pad != 0) continue;
                    [self->_vmConfigCands addObject:@(baseAddr + i)];
                    if (self->_vmConfigCands.count > 16) return YES;
                }
            }
            return NO;
        }];
    }

    if (_vmConfigCands.count == 1) {
        _vmConfig = _vmConfigCands.firstObject.unsignedLongLongValue;
        p.addr = _vmConfig;
        p.found = YES;
        p.verified = YES;
        p.oldValue = [_kernel read32:_vmConfig + 16];
        p.note = [NSString stringWithFormat:@"vm_config @0x%llx freezer_swap=%u（唯一候选）",
                  _vmConfig, [_kernel read32:_vmConfig + 16]];
        [self logf:@"[+] %@", p.note];
        return;
    }

    if (_vmConfigCands.count == 0) {
        p.note = @"没找到 struct vm_config";
    } else {
        NSMutableString *s = [NSMutableString string];
        for (NSNumber *n in _vmConfigCands) [s appendFormat:@"0x%llx ", n.unsignedLongLongValue];
        p.note = [NSString stringWithFormat:@"vm_config 候选不唯一，拒绝写入：%@", s];
        _vmConfig = 0;
    }
    [self logf:@"[-] %@", p.note];
}

#pragma mark 入口

- (void)locateAll
{
    [self locateSwapQuad];
    [self locateSwapConfig];
    [self resolveAllSysctls];
    [self locateVMConfig];
}

@end
