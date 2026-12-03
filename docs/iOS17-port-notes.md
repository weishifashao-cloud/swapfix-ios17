# iOS 17 移植笔记（对照 XNU 源码）

源码基线：`apple-oss-distributions/xnu`，tag `xnu-10063.121.3`（iOS 17.2/17.3 一系）；
16.1.1 的对照基线是 `xnu-10002.1.13`。

---

## 1. swap 全局变量：从三元组变四元组

`osfmk/vm/vm_compressor_backing_store.c`：

```c
uint64_t compressed_swap_chunk_size, vm_swapfile_hiwater_segs,
         swapfile_reclaim_threshold_segs, swapfile_reclam_minimum_segs;

compressed_swap_chunk_size     = c_seg_bufsize;
vm_swapfile_hiwater_segs       = MIN_SWAP_FILE_SIZE / compressed_swap_chunk_size;
swapfile_reclaim_threshold_segs = 17 * (MAX_SWAP_FILE_SIZE / compressed_swap_chunk_size) / 10;
swapfile_reclam_minimum_segs    = 13 * (MAX_SWAP_FILE_SIZE / compressed_swap_chunk_size) / 10;
```

而 `c_seg_bufsize`（`osfmk/vm/vm_compressor.c`）在启动时二选一：

```c
if (memorystatus_swap_all_apps) c_seg_bufsize = C_SEG_BUFSIZE_ARM_SWAP;  // 65536
else                             c_seg_bufsize = C_SEG_BUFSIZE_DEFAULT;   // 262144
```

这解释了两件事：

1. 原包在 16.1.1 看到 `[256, 870, 665]`：chunk=256KB、`MIN=64MB` → hiwater=256；
   `MAX=128MB` → maxSegs=512；`17*512/10=870`、`13*512/10=665`。
   作者写的「b=34a/10、c=26a/10」只是 `MAX = 2×MIN` 时的巧合。
2. 在 SE2 上如果启动时 `swap_all_apps=0`，chunk 会是 **262144**，hiwater 只有 256；
   开 swap 之后 chunk 不会变（启动时定死），所以扫描器两种 chunk 都要认。

本仓库的匹配条件（`sf_locate.m`）：

```
chunk ∈ {2^n | 8KB..256KB}
b ≈ 17m/10, c ≈ 13m/10（四舍五入）
m % hiwater == 0 且 m/hiwater ∈ [2,8]
```

`[256,870,665]`（m=512,k=2）与 `[256,3481,2662]`（chunk=64K、m=2048,k=8）都能命中。

## 2. swap 文件上限：启动时才算

`vm_compressor_swap_init_swap_file_limit()`：

```c
vm_num_swap_files_config = VM_MAX_SWAP_FILE_NUM;      // 5
if (memorystatus_swap_all_apps) {
    vm_num_swap_files_config = vm_swap_volume_capacity * 100 / VM_SWAP_MIN_VOLUME_CAPACITY
                             * VM_MIN_SWAP_FILE_SWAP_ENABLED_NUM / 100;
    ...
}
```

非 large-memory 的 arm64（SE2 属于这类）：
`VM_MAX_SWAP_FILE_SWAP_ENABLED_NUM = 4GB / MAX_SWAP_FILE_SIZE = 32`，
所以运行时最多写 32 个文件（4GB）是安全的，本插件默认 16 个（2GB）。

`vm_num_swap_files_config` 和 `vm_num_swap_files` 在文件里是相邻的两个 int，
`files` 还等于磁盘上 `/private/var/vm/swapfile*` 的数量——这就是第二重校验。

## 3. iOS 17 新增的门控：vm_config

`osfmk/vm/vm_pageout.c`：

```c
struct vm_config {
    boolean_t compressor_is_present;
    boolean_t compressor_is_active;
    boolean_t swap_is_present;
    boolean_t swap_is_active;
    boolean_t freezer_swap_is_active;
};
```

`vm_config_init()` 只在 `VM_PAGER_COMPRESSOR_NO_SWAP_PLUS_FREEZER_COMPRESSOR_WITH_SWAP`
模式下把 `freezer_swap_is_active` 置真，而这个模式来自启动时的 device tree / boot-arg。

冻结链路（`osfmk/vm/vm_compressor.c`）：

```c
if (current_chead == &freezer_context_global.freezer_ctx_chead &&
    VM_CONFIG_SWAP_IS_PRESENT && VM_CONFIG_FREEZER_SWAP_IS_ACTIVE)
        new_state = C_ON_SWAPOUT_Q;
```

也就是说：**只把 `memorystatus_swap_all_apps` 写成 1，冻结的 App 仍然留在内存里压缩，
不会写盘。** 这是 iOS 16 与 17 最大的行为差异。

同一处还有 `vnode_setswapmount` 只在 macOS 生效，iOS 的 `vm_swappin_enabled`
固定为 FALSE，但它只影响 hibernate/pin，不影响正常 swapin，不用管。

## 4. freezer 参数：变成了 experiment factor

`bsd/kern/kern_memorystatus_freeze.c` 里：

```c
EXPERIMENT_FACTOR_UINT(_kern, memorystatus_freeze_pages_min, &memorystatus_freeze_pages_min, 0, UINT32_MAX, "");
EXPERIMENT_FACTOR_UINT(_kern, memorystatus_freeze_processes_max, &memorystatus_frozen_processes_max, 0, UINT32_MAX, "");
EXPERIMENT_FACTOR_UINT(_kern, memorystatus_freeze_min_processes, &memorystatus_freeze_suspended_threshold, 0, UINT32_MAX, "");
```

`bsd/sys/sysctl.h` 里宏展开是：

```c
struct experiment_spec { void *ptr; ... } experiment_... = { .ptr = p, ... };
SYSCTL_PROC(..., &experiment_..., 1, &experiment_factor_uint_handler, "IU", ...);
```

所以 oid 的 `arg1` 指向的是 spec，**真正的变量是 `kread64(arg1)`**。
原包在 `ratio` 上踩过的坑（写成 `arg1+0x18` 挂机）就是没解这一层。

`sysctl_oid` 布局（`bsd/sys/sysctl.h`）：

```
0x00 parent / 0x08 link / 0x10 number / 0x14 kind
0x18 arg1 / 0x20 arg2 / 0x28 name / 0x30 handler / 0x38 fmt
```

名字在 +0x28，所以 `arg1 = kread64(name_ptr - 0x10)`。

## 5. 默认值（iOS 17，非 watch）

| 常量 | 值 |
|---|---|
| `FREEZE_PROCESSES_MAX` | 20 |
| `FREEZE_PROCESSES_MAX_SWAP_ENABLED` | 36 |
| `FREEZE_PAGES_MAX` | `max_task_footprint_mb` 页 |
| `FREEZE_PAGES_MIN` | 8MB / 16KB = 512 页 |
| `FREEZE_SUSPENDED_THRESHOLD_DEFAULT` | 4 |
| `FREEZE_MAX_CANDIDATE_BAND` | `JETSAM_PRIORITY_AGING_BAND2` = 20 |
| `MAX_FROZEN_PROCESS_DEMOTIONS` | 2（swap 打开时 4） |

jetsam 档位：`IDLE=0, AGING_BAND2=20, BACKGROUND=30, MAIL/ELEVATED_INACTIVE=40,
FREEZER=75, FOREGROUND=100`。所以候选档位写 40 才能把 30/40 档的挂起进程纳入冻结。

`memorystatus_freeze_configure_for_swap()` 本来会在启动时把 20→36、2→4、pages_max 拉到
`entitled_mb`（或 INT_MAX），但它**只在启动时调用一次**；运行时改了 `swap_all_apps`
不会触发，所以这些值要自己补。

## 6. idle delay 不用动内核

`kern.memorystatus_apps_idle_delay_time` / `..._sysprocs_...` 在 iOS 17 是
`SYSCTL_PROC(CTLTYPE_INT | CTLFLAG_RW, handler=sysctl_jetsam_set_*_idle_delay_time)`，
写的是「秒」，内部再转成 absolutetime。直接 `sysctl -w` 即可，不需要 kwrite。

## 7. gSystemInfo 布局变化

`BaseBin/libjailbreak/src/info.h`（Dopamine 3.x）：

```c
struct system_info {
    struct {
        uint64_t slide;
        uint64_t staticBase;
        uint64_t staticSptmBase;
        uint64_t staticTxmBase;
        uint64_t base;      // <-- +0x20
        uint64_t virtBase;
        ...
    } kernelConstant;
```

Dopamine 2.x 是 `{slide, staticBase, base, virtBase}`（base 在 +0x10）。
本插件两个都读，并用 `kread32(cand) == 0xfeedfacf && cputype == 0x0100000c`
校验，任何一个通过就用。

## 8. 还没解决 / 需要设备确认的

- SE2 上 `kern.swap_all_apps` 的 device tree 默认值未知：`--probe` 会打印
  `kern.memorystatus_swap_all_apps` 当前值，如果是 1，说明 iOS 17 已经给这台机器开了 swap，
  那么 `vm_num_swap_files_config` 的启动值应该已经是 32 而不是 5；
- `vm_config` 的自动定位依赖 `{1,?,1,?,?}` 这个五元 int 模式，如果内核里出现多个候选，
  插件会拒绝写入 → 这时需要人工用 kernelcache 算偏移再填表；
- `freeze_budget_pages_remaining` 会被 `memorystatus_freeze_force_new_interval()`
  重算，属正常现象，不是写失败。
