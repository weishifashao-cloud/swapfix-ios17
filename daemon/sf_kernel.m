//
//  sf_kernel.m
//  SwapFix for iOS 17
//

#import "sf_kernel.h"
#include <dlfcn.h>
#include <glob.h>
#include <string.h>
#include <mach-o/loader.h>

typedef int (*fn_jb_init)(void);
typedef uint32_t (*fn_kread32)(uint64_t);
typedef uint64_t (*fn_kread64)(uint64_t);
typedef int (*fn_kwrite32)(uint64_t, uint32_t);
typedef int (*fn_kwrite64)(uint64_t, uint64_t);
typedef int (*fn_kreadbuf)(uint64_t, void *, size_t);
typedef int (*fn_kwritebuf)(uint64_t, const void *, size_t);

static const uint64_t kKernelVABase = 0xfffffff000000000ULL;

@implementation SFKernel {
    void *_h;
    fn_kread32 _kread32;
    fn_kread64 _kread64;
    fn_kwrite32 _kwrite32;
    fn_kwrite64 _kwrite64;
    fn_kreadbuf _kreadbuf;
    fn_kwritebuf _kwritebuf;

    BOOL _ready;
    BOOL _readOnly;
    uint64_t _base;
    uint64_t _slide;
    NSString *_loadPath;
    NSString *_loadError;

    NSMutableArray<NSString *> *_segNames;
    NSMutableDictionary<NSString *, NSValue *> *_segMap;   // name -> {va,size}
    NSMutableDictionary<NSString *, NSValue *> *_secMap;   // "seg.sect" -> {va,size}
}

@synthesize ready = _ready;
@synthesize readOnly = _readOnly;
@synthesize base = _base;
@synthesize slide = _slide;
@synthesize loadPath = _loadPath;
@synthesize loadError = _loadError;

- (instancetype)init
{
    self = [super init];
    if (self) {
        _segNames = [NSMutableArray array];
        _segMap = [NSMutableDictionary dictionary];
        _secMap = [NSMutableDictionary dictionary];
    }
    return self;
}

#pragma mark - 加载 libjailbreak

- (NSString *)firstExistingPath:(NSArray<NSString *> *)paths
{
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in paths) {
        if ([fm fileExistsAtPath:p]) return p;
    }
    return nil;
}

- (NSString *)globJailbreak
{
    glob_t g;
    memset(&g, 0, sizeof(g));
    NSMutableArray<NSString *> *pats = [NSMutableArray array];
    [pats addObject:@"/var/containers/Bundle/Application/.jbroot-*/basebin/libjailbreak.dylib"];
    [pats addObject:@"/var/containers/Bundle/Application/.jbroot-*/usr/lib/libjailbreak.dylib"];
    [pats addObject:@"/var/containers/Bundle/Application/jbroot-*/basebin/libjailbreak.dylib"];
    [pats addObject:@"/var/containers/Bundle/Application/jbroot-*/usr/lib/libjailbreak.dylib"];
    NSString *found = nil;
    for (NSString *pat in pats) {
        if (glob(pat.fileSystemRepresentation, 0, NULL, &g) == 0) {
            for (size_t i = 0; i < g.gl_pathc; i++) {
                NSString *p = [NSString stringWithUTF8String:g.gl_pathv[i]];
                if (p.length) { found = p; break; }
            }
        }
        globfree(&g);
        memset(&g, 0, sizeof(g));
        if (found) break;
    }
    return found;
}

- (BOOL)load
{
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    NSString *env = [[NSProcessInfo processInfo] environment][@"JBROOT"];
    if (env.length) {
        [cands addObject:[env stringByAppendingPathComponent:@"basebin/libjailbreak.dylib"]];
        [cands addObject:[env stringByAppendingPathComponent:@"usr/lib/libjailbreak.dylib"]];
    }
    [cands addObject:@"/var/jb/basebin/libjailbreak.dylib"];
    [cands addObject:@"/var/jb/usr/lib/libjailbreak.dylib"];
    [cands addObject:@"/basebin/libjailbreak.dylib"];

    NSString *path = [self firstExistingPath:cands];
    if (!path) path = [self globJailbreak];
    if (!path) {
        _loadError = @"libjailbreak.dylib 未找到（需要 Dopamine 3.x / 带 libjailbreak 的越狱）";
        return NO;
    }

    _h = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!_h) {
        _loadError = [NSString stringWithFormat:@"dlopen 失败: %s", dlerror()];
        return NO;
    }
    _loadPath = path;

    fn_jb_init jb_init = (fn_jb_init)dlsym(_h, "jbclient_initialize_primitives");
    _kread32 = (fn_kread32)dlsym(_h, "kread32");
    _kread64 = (fn_kread64)dlsym(_h, "kread64");
    _kwrite32 = (fn_kwrite32)dlsym(_h, "kwrite32");
    _kwrite64 = (fn_kwrite64)dlsym(_h, "kwrite64");
    _kreadbuf = (fn_kreadbuf)dlsym(_h, "kreadbuf");
    _kwritebuf = (fn_kwritebuf)dlsym(_h, "kwritebuf");

    if (!jb_init || !_kread32 || !_kread64) {
        _loadError = @"libjailbreak 符号缺失 (jbclient_initialize_primitives / kread32 / kread64)";
        return NO;
    }

    int rc = jb_init();
    if (rc != 0) {
        _loadError = [NSString stringWithFormat:@"jbclient_initialize_primitives 返回 %d", rc];
        return NO;
    }

    if (!_kwrite32 || !_kwrite64) {
        _readOnly = YES;
    }

    if (![self resolveKernelBase]) {
        if (!_loadError.length) {
            _loadError = @"无法确定 kernel base（gSystemInfo 校验失败）";
        }
        return NO;
    }

    [self parseSegments];
    _ready = YES;
    return YES;
}

#pragma mark - 内核基址

- (uint64_t)gSystemInfoAddress
{
    if (!_h) return 0;
    void *p = dlsym(_h, "gSystemInfo");
    return (uint64_t)p;
}

- (BOOL)looksLikeKernelMachO:(uint64_t)addr
{
    if (![self isKernelPointer:addr]) return NO;
    uint32_t magic = _kread32(addr);
    if (magic != MH_MAGIC_64) return NO;
    uint32_t cputype = _kread32(addr + 4);
    // arm64 / arm64e
    if (cputype != 0x0100000cU) return NO;
    uint32_t ncmds = _kread32(addr + 16);
    if (ncmds == 0 || ncmds > 4096) return NO;
    return YES;
}

- (BOOL)resolveKernelBase
{
    uint64_t si = [self gSystemInfoAddress];
    if (!si) {
        _loadError = @"gSystemInfo 符号缺失";
        return NO;
    }

    uint64_t q[8] = {0};
    for (int i = 0; i < 8; i++) q[i] = _kread64(si + i * 8);

    _slide = q[0];

    // Dopamine 3.x: {slide, staticBase, staticSptmBase, staticTxmBase, base, virtBase, ...}
    // Dopamine 2.x: {slide, staticBase, base, virtBase, ...}
    uint64_t cands[5];
    int n = 0;
    cands[n++] = q[4];              // 3.x base
    cands[n++] = q[2];              // 2.x base
    cands[n++] = q[1] + q[0];       // staticBase + slide
    cands[n++] = q[1];
    cands[n++] = q[0];

    for (int i = 0; i < n; i++) {
        uint64_t c = cands[i];
        if (!c) continue;
        if ([self looksLikeKernelMachO:c]) {
            _base = c;
            return YES;
        }
    }

    _loadError = [NSString stringWithFormat:
                  @"kernel base 校验失败 (slide=0x%llx static=0x%llx q2=0x%llx q4=0x%llx)",
                  q[0], q[1], q[2], q[4]];
    return NO;
}

#pragma mark - 段表

- (void)parseSegments
{
    uint32_t ncmds = _kread32(_base + 16);
    uint64_t p = _base + 32;
    uint64_t textVM = 0;
    BOOL haveText = NO;

    for (uint32_t i = 0; i < ncmds; i++) {
        uint32_t cmd = _kread32(p);
        uint32_t sz = _kread32(p + 4);
        if (sz < 8 || sz > 0x1000) break;

        if (cmd == LC_SEGMENT_64) {
            char nm[17] = {0};
            [self read:p + 8 buf:nm len:16];
            uint64_t vmaddr = _kread64(p + 24);
            uint64_t vmsize = _kread64(p + 32);
            uint32_t initprot = _kread32(p + 60);
            uint32_t nsects = _kread32(p + 64);

            if (strcmp(nm, "__PAGEZERO") != 0 && vmsize > 0) {
                if (!haveText) { textVM = vmaddr; haveText = YES; }
                uint64_t va = _base + (vmaddr - textVM);
                NSString *name = [NSString stringWithUTF8String:nm];
                if (name.length) {
                    [_segNames addObject:name];
                    _segMap[name] = [NSValue valueWithBytes:&va objCType:@encode(uint64_t)];
                    // 存 {va,size}：拼成 NSValue 两元素数组更直观，这里用字符串键存 size
                    _segMap[[name stringByAppendingString:@".size"]] =
                        [NSValue valueWithBytes:&vmsize objCType:@encode(uint64_t)];
                    _segMap[[name stringByAppendingString:@".prot"]] =
                        [NSValue valueWithBytes:&initprot objCType:@encode(uint32_t)];

                    // sections
                    uint64_t sp = p + 72;
                    for (uint32_t s = 0; s < nsects; s++) {
                        char sn[17] = {0};
                        [self read:sp buf:sn len:16];
                        uint64_t saddr = _kread64(sp + 32);
                        uint64_t ssize = _kread64(sp + 40);
                        if (ssize > 0) {
                            uint64_t sva = _base + (saddr - textVM);
                            NSString *key = [NSString stringWithFormat:@"%@.%s", name, sn];
                            _secMap[key] = [NSValue valueWithBytes:&sva objCType:@encode(uint64_t)];
                            _secMap[[key stringByAppendingString:@".size"]] =
                                [NSValue valueWithBytes:&ssize objCType:@encode(uint64_t)];
                        }
                        sp += 80;
                    }
                }
            }
        }
        p += sz;
    }
}

- (NSArray<NSString *> *)segmentNames
{
    return [_segNames copy];
}

- (BOOL)segmentNamed:(NSString *)name va:(uint64_t *)va size:(uint64_t *)size
{
    NSValue *v = _segMap[name];
    NSValue *s = _segMap[[name stringByAppendingString:@".size"]];
    if (!v || !s) return NO;
    if (va) [v getValue:va];
    if (size) [s getValue:size];
    return YES;
}

- (BOOL)sectionNamed:(NSString *)section inSegment:(NSString *)segment va:(uint64_t *)va size:(uint64_t *)size
{
    NSString *key = [NSString stringWithFormat:@"%@.%@", segment, section];
    NSValue *v = _secMap[key];
    NSValue *s = _secMap[[key stringByAppendingString:@".size"]];
    if (!v || !s) return NO;
    if (va) [v getValue:va];
    if (size) [s getValue:size];
    return YES;
}

#pragma mark - 读写

- (uint32_t)read32:(uint64_t)addr
{
    return _kread32 ? _kread32(addr) : 0;
}

- (uint64_t)read64:(uint64_t)addr
{
    return _kread64 ? _kread64(addr) : 0;
}

- (BOOL)read:(uint64_t)addr buf:(void *)buf len:(size_t)len
{
    if (!buf || len == 0) return NO;
    if (_kreadbuf) {
        return _kreadbuf(addr, buf, len) == 0;
    }
    uint8_t *out = (uint8_t *)buf;
    for (size_t off = 0; off < len; off += 8) {
        uint64_t v = _kread64(addr + off);
        size_t n = MIN((size_t)8, len - off);
        memcpy(out + off, &v, n);
    }
    return YES;
}

- (BOOL)write32:(uint64_t)addr value:(uint32_t)value
{
    if (!_kwrite32) return NO;
    return _kwrite32(addr, value) == 0;
}

- (BOOL)write64:(uint64_t)addr value:(uint64_t)value
{
    if (!_kwrite64) return NO;
    return _kwrite64(addr, value) == 0;
}

- (BOOL)write:(uint64_t)addr buf:(const void *)buf len:(size_t)len
{
    if (!buf || len == 0) return NO;
    if (_kwritebuf) return _kwritebuf(addr, buf, len) == 0;
    const uint8_t *in = (const uint8_t *)buf;
    for (size_t off = 0; off < len; off += 8) {
        uint64_t v = 0;
        size_t n = MIN((size_t)8, len - off);
        memcpy(&v, in + off, n);
        if (![self write64:addr + off value:v]) return NO;
    }
    return YES;
}

- (BOOL)isKernelPointer:(uint64_t)p
{
    if (p < kKernelVABase) return NO;
    return ((p >> 48) & 0xffff) == 0xffff;
}

- (uint64_t)stripPAC:(uint64_t)p
{
    return p & 0x0000FFFFFFFFFFFFULL;
}

@end
