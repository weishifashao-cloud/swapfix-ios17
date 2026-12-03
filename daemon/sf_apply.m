//
//  sf_apply.m
//  SwapFix for iOS 17
//

#import "sf_apply.h"
#include <sys/sysctl.h>
#include <limits.h>
#include <math.h>

@implementation SFApplyResult
- (instancetype)init
{
    self = [super init];
    if (self) {
        _applied = [NSMutableArray array];
        _skipped = [NSMutableArray array];
        _errors = [NSMutableArray array];
    }
    return self;
}
@end

static NSString *hex(uint64_t v)
{
    return [NSString stringWithFormat:@"0x%llx", v];
}

@implementation SFApply

+ (uint32_t)pagesMaxTarget
{
    return (uint32_t)INT_MAX;
}

+ (BOOL)write32:(SFKernel *)k
          param:(SFParam *)p
         target:(uint32_t)target
          label:(NSString *)label
         result:(SFApplyResult *)r
      probeOnly:(BOOL)probe
{
    if (!p || !p.found) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：没定位到（%@）", label, p.note ?: @"未知"]];
        return NO;
    }
    if (!p.verified) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：地址未通过校验，跳过", label]];
        return NO;
    }
    if (p.oldValue == target) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：已是目标值 %u", label, target]];
        return YES;
    }
    if (probe) {
        [r.applied addObject:[NSString stringWithFormat:@"%@：将 %llu → %u @%@", label, p.oldValue, target, hex(p.addr)]];
        return YES;
    }

    if (![k write32:p.addr value:target]) {
        [r.errors addObject:[NSString stringWithFormat:@"%@：写入失败 @%@", label, hex(p.addr)]];
        return NO;
    }
    uint32_t back = [k read32:p.addr];
    if (back != target) {
        [r.errors addObject:[NSString stringWithFormat:@"%@：回读不符（期望 %u，实际 %u）@%@", label, target, back, hex(p.addr)]];
        return NO;
    }
    [r.applied addObject:[NSString stringWithFormat:@"%@：%llu → %u @%@", label, p.oldValue, target, hex(p.addr)]];
    return YES;
}

+ (BOOL)write64:(SFKernel *)k
          param:(SFParam *)p
         target:(uint64_t)target
          label:(NSString *)label
         result:(SFApplyResult *)r
      probeOnly:(BOOL)probe
{
    if (!p || !p.found) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：没定位到（%@）", label, p.note ?: @"未知"]];
        return NO;
    }
    if (!p.verified) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：地址未通过校验，跳过", label]];
        return NO;
    }
    if (p.oldValue == target) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：已是目标值", label]];
        return YES;
    }
    if (probe) {
        [r.applied addObject:[NSString stringWithFormat:@"%@：将 %llu → %llu @%@", label, p.oldValue, target, hex(p.addr)]];
        return YES;
    }
    if (![k write64:p.addr value:target]) {
        [r.errors addObject:[NSString stringWithFormat:@"%@：写入失败 @%@", label, hex(p.addr)]];
        return NO;
    }
    uint64_t back = [k read64:p.addr];
    if (back != target) {
        [r.errors addObject:[NSString stringWithFormat:@"%@：回读不符 @%@", label, hex(p.addr)]];
        return NO;
    }
    [r.applied addObject:[NSString stringWithFormat:@"%@：%llu → %llu @%@", label, p.oldValue, target, hex(p.addr)]];
    return YES;
}

+ (void)writeSysctlIdle:(NSString *)name result:(SFApplyResult *)r probeOnly:(BOOL)probe
{
    // 这两个是 uint64_t 的 QUAD sysctl，写 4 字节会 EINVAL，必须先问长度
    size_t sz = 0;
    if (sysctlbyname(name.UTF8String, NULL, &sz, NULL, 0) != 0) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：这个内核里没有", name]];
        return;
    }

    uint64_t cur = 0;
    size_t len = sizeof(cur);
    if (sysctlbyname(name.UTF8String, &cur, &len, NULL, 0) != 0) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：读不到", name]];
        return;
    }
    if (cur == 0) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：已经是 0", name]];
        return;
    }
    if (probe) {
        [r.applied addObject:[NSString stringWithFormat:@"%@：将 %llu → 0（%zu 字节）", name, cur, sz]];
        return;
    }

    int rc;
    if (sz == 8) {
        uint64_t v = 0;
        rc = sysctlbyname(name.UTF8String, NULL, NULL, &v, sizeof(v));
    } else {
        int v = 0;
        rc = sysctlbyname(name.UTF8String, NULL, NULL, &v, sizeof(v));
    }
    if (rc != 0) {
        [r.skipped addObject:[NSString stringWithFormat:@"%@：sysctl 写入被拒(rc=%d)", name, rc]];
        return;
    }
    [r.applied addObject:[NSString stringWithFormat:@"%@：%llu → 0", name, cur]];
}

+ (SFApplyResult *)applyKernel:(SFKernel *)kernel
                        locator:(SFLocator *)locator
                        targets:(NSDictionary *)targets
{
    SFApplyResult *r = [SFApplyResult new];

    double gb = [targets[@"swap_gb"] doubleValue];
    if (gb <= 0) gb = 2.0;
    BOOL wantSwapAll = [targets[@"swap_all_apps"] boolValue];
    BOOL wantVMConfig = [targets[@"patch_vm_config"] boolValue];
    BOOL probe = [targets[@"probe_only"] boolValue];

    int files = (int)llround(gb * 1024.0 / 128.0);
    if (files < 1) files = 1;
    if (files > 32) files = 32;

    SFParam *swapAll = [locator paramForKey:@"swap_all_apps"];

    // 1. swapfile 上限（config, files 对）—— 先抬上限，再打开换出，避免中间态被 5 个文件卡住
    SFParam *cfg = [locator paramForKey:@"swap_config"];
    if (cfg.found && !cfg.verified) {
        [r.skipped addObject:[NSString stringWithFormat:@"swap 上限：候选不唯一，跳过（%@）", cfg.note ?: @""]];
    } else if (cfg.found) {
        uint32_t oldCfg = (uint32_t)cfg.oldValue;
        int onDisk = 0;
        for (int i = 0; i < 64; i++) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:
                 [NSString stringWithFormat:@"/private/var/vm/swapfile%d", i]]) onDisk++;
        }
        if (probe) {
            [r.applied addObject:[NSString stringWithFormat:@"swap 上限：将 %u → %d 个文件 (%dMB)", oldCfg, files, files * 128]];
        } else if (oldCfg != (uint32_t)files) {
            if ([kernel write32:cfg.addr value:(uint32_t)files] &&
                [kernel read32:cfg.addr] == (uint32_t)files) {
                [r.applied addObject:[NSString stringWithFormat:@"swap 上限：%u → %d 个文件 (%dMB) @%@",
                                      oldCfg, files, files * 128, hex(cfg.addr)]];
                if (onDisk > files) {
                    [r.skipped addObject:@"缩容：已存在的 swapfile 需要重启手机才会删除"];
                }
            } else {
                [r.errors addObject:@"swap 上限：写入/回读失败"];
            }
        } else {
            [r.skipped addObject:[NSString stringWithFormat:@"swap 上限：已是 %d 个文件", files]];
        }
    } else {
        [r.skipped addObject:[NSString stringWithFormat:@"swap 上限：没定位到（%@）", cfg.note ?: @"未知"]];
    }

    // 3. 禁止 GC 删 swapfile
    uint64_t quad = [locator swapQuad];
    if (quad) {
        if (probe) {
            [r.applied addObject:@"swapfile 回收：将阈值与下限设为 UINT64_MAX（永不删除）"];
        } else {
            BOOL ok1 = [kernel write64:quad + 16 value:UINT64_MAX];
            BOOL ok2 = [kernel write64:quad + 24 value:UINT64_MAX];
            if (ok1 && ok2 &&
                [kernel read64:quad + 16] == UINT64_MAX &&
                [kernel read64:quad + 24] == UINT64_MAX) {
                [r.applied addObject:[NSString stringWithFormat:@"swapfile 回收：阈值/下限 → MAX @%@", hex(quad)]];
            } else {
                [r.errors addObject:@"swapfile 回收：写入/回读失败"];
            }
        }
    } else {
        [r.skipped addObject:@"swapfile 回收：没定位到 swap 三元组"];
    }

    // 3.5 最后才打开 swap_all_apps：此时上限和阈值都已就位
    if (wantSwapAll) {
        BOOL ok = [self write32:kernel param:swapAll target:1 label:@"iPad 式整 App 换出"
                         result:r probeOnly:probe];
        if (ok) r.swapActive = YES;
    } else {
        // 关掉开关：把 swap_all_apps 写回 0；已建立的 swapfile 要重启才会回收
        if (swapAll.found && swapAll.verified && swapAll.oldValue != 0) {
            if (probe) {
                [r.applied addObject:@"iPad 式整 App 换出：将 1 → 0"];
            } else if ([kernel write32:swapAll.addr value:0] &&
                       [kernel read32:swapAll.addr] == 0) {
                [r.applied addObject:[NSString stringWithFormat:@"iPad 式整 App 换出：1 → 0 @%@", hex(swapAll.addr)]];
                [r.skipped addObject:@"已建立的 swapfile 需要重启手机才会消失"];
            } else {
                [r.errors addObject:@"iPad 式整 App 换出：写回 0 失败"];
            }
        } else {
            [r.skipped addObject:@"iPad 式整 App 换出：开关关闭"];
        }
    }

    // 4. freezer 参数（与用户给定的目标表一致）
    [self write32:kernel param:[locator paramForKey:@"freeze_ratio"] target:0
            label:@"共享页比例 (ratio)" result:r probeOnly:probe];
    [self write32:kernel param:[locator paramForKey:@"freeze_cand_band"] target:40
            label:@"冻结候选档位 (band)" result:r probeOnly:probe];
    [self write32:kernel param:[locator paramForKey:@"freeze_min_procs"] target:0
            label:@"最小挂起进程数 (min_processes)" result:r probeOnly:probe];
    [self write32:kernel param:[locator paramForKey:@"freeze_pages_min"] target:64
            label:@"单进程冻结页下限 (pages_min)" result:r probeOnly:probe];
    [self write32:kernel param:[locator paramForKey:@"freeze_pages_max"] target:[self pagesMaxTarget]
            label:@"单进程冻结页上限 (pages_max)" result:r probeOnly:probe];
    [self write32:kernel param:[locator paramForKey:@"freeze_procs_max"] target:32
            label:@"并发冻结进程数 (processes_max)" result:r probeOnly:probe];
    [self write32:kernel param:[locator paramForKey:@"freeze_demotions"] target:4
            label:@"每日解除冻结上限 (demotions)" result:r probeOnly:probe];

    // 5. 冻结预算（内核会按 interval 重算，这里只抬高当次）
    [self write64:kernel param:[locator paramForKey:@"freeze_budget"] target:0x7fffffffULL
            label:@"冻结预算 (budget_pages)" result:r probeOnly:probe];

    // 6. 后台 idle 判定时间（sysctl 直接改，不需要内核写）
    [self writeSysctlIdle:@"kern.memorystatus_apps_idle_delay_time" result:r probeOnly:probe];
    [self writeSysctlIdle:@"kern.memorystatus_sysprocs_idle_delay_time" result:r probeOnly:probe];

    // 7. 实验：vm_config.freezer_swap_is_active
    SFParam *vmc = [locator paramForKey:@"vm_config"];
    if (wantVMConfig) {
        if (vmc.found && vmc.verified && locator.vmConfigAddr) {
            uint32_t old = (uint32_t)vmc.oldValue;
            if (old == 1) {
                [r.skipped addObject:@"vm_config：freezer_swap_is_active 已经是 1"];
            } else if (probe) {
                [r.applied addObject:@"vm_config：将 freezer_swap_is_active 0 → 1（实验）"];
            } else if ([kernel write32:locator.vmConfigAddr + 16 value:1] &&
                       [kernel read32:locator.vmConfigAddr + 16] == 1) {
                [r.applied addObject:[NSString stringWithFormat:@"vm_config：freezer_swap_is_active → 1 @%@",
                                      hex(locator.vmConfigAddr)]];
            } else {
                [r.errors addObject:@"vm_config：写入/回读失败"];
            }
        } else {
            [r.skipped addObject:[NSString stringWithFormat:@"vm_config：没定位到或候选不唯一（%@）", vmc.note ?: @"未知"]];
        }
    } else {
        [r.skipped addObject:@"vm_config 实验开关：关闭"];
    }

    return r;
}

@end
