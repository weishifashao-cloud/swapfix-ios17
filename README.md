# SwapFix iOS 17（iPhone SE 2 / 21D61）

把 `swapfix-share` 里那套 **iOS 16.1.1 / iPhone14,6** 的 swap 插件，按 iOS 17 的内核结构
重写成可在 **iPhone12,8 + iOS 17.3.1** 上跑的版本。

> 原包只有二进制、没有源码，所以这里是**重新实现**，不是打补丁。

## 1. 为什么要重写，不能只改偏移

对着 XNU `xnu-10063.121.3`（iOS 17.2/17.3 一系）逐条核对后，原包的 4 个前提在 iOS 17 上都不成立：

| 原包假设 | iOS 17 实际 | 影响 |
|---|---|---|
| swap 三元组是 `[hiwater, 34×hi/10, 26×hi/10]` | 是四元组 `[chunk, hiwater, 17×max/10, 13×max/10]`，`chunk` 在 `hiwater` 前面 8 字节 | 原扫描规则扫不到，必须按新关系匹配 |
| `vm_num_swap_files_config` 默认 5，改它就能扩 | 仍默认 5，但**只有 `memorystatus_swap_all_apps` 在启动时为真**，才会在 `vm_compressor_swap_init_swap_file_limit()` 里抬高上限 | 运行时要自己写 config |
| 写 `memorystatus_swap_all_apps=1` 就等于开了 iPad 式换出 | iOS 17 还多一道 `vm_config.freezer_swap_is_active`（`struct vm_config` 第 5 个 int），冻结的 c_segment 只有这个为真才会进 `C_ON_SWAPOUT_Q` | 这是 iOS 17 最关键的新门控 |
| `gSystemInfo` 前 32 字节是 `{slide, staticBase, base, virtBase}` | Dopamine 3.x 是 `{slide, staticBase, staticSptmBase, staticTxmBase, base, ...}`，`base` 挪到 +0x20 | 按老布局读会把 `staticSptmBase` 当 base，直接 panic |

另外 iOS 17 把 freezer 的这批参数改成了 `EXPERIMENT_FACTOR_UINT`：
sysctl 的 `arg1` 指向 `struct experiment_spec`，真正的变量在 `spec->ptr`（也就是 `kread64(arg1)`）。
所以定位逻辑必须是「先按名字找到 oid → 读 arg1 → 再解一层」。

## 2. 做了什么

**daemon（常驻）**

- 用 libjailbreak 拿 `gSystemInfo`，按 Mach-O 头（`0xfeedfacf`）校验 base，两种布局都试；
- 解析内核 Mach-O 段表，只扫 `__DATA/__DATA_CONST/__DATA_DIRTY`；
- swap 四元组按 `chunk` 是 2 的幂 + `b≈17m/10, c≈13m/10, m=k·hiwater` 匹配（16.1.1 的 `[256,870,665]` 也满足，m=512,k=2）；
- config 对按「附近 ±0x8000 + files 等于磁盘 swapfile 数」双重校验；
- 其余参数走「名字字符串 → 指向它的 qword → oid.arg1 → spec->ptr」，**用 sysctl 当前值反证**，
  多个候选都能匹配就放弃，绝不写；
- 写完全部回读校验，结果写进 `com.weishi.swapfix.status.json`；
- 保护 App 每 20 秒用 `memorystatus_control(2)` 抬到 jetsam 95。

**按你给的表落的值**

| 参数 | 目标 |
|---|---|
| `vm_num_swap_files_config` | 16（2GB，可在设置里改 512MB–3GB） |
| `swapfile_reclaim_threshold_segs` | `UINT64_MAX` |
| `swapfile_reclam_minimum_segs` | `UINT64_MAX` |
| `kern.memorystatus_swap_all_apps` | 1 |
| `freeze_private_shared_pages_ratio` | 0 |
| `freeze_max_candidate_band` | 40 |
| `freeze_min_processes` | 0 |
| `freeze_pages_min` | 64 |
| `freeze_pages_max` | `INT_MAX` |
| `freeze_processes_max` | 32 |
| `max_freeze_demotions_daily` | 4 |
| `freeze_budget_pages_remaining` | 写 `0x7fffffff`，但**内核会按 interval 重算**，不保证固定 |
| `apps/sysprocs_idle_delay_time` | 0（iOS 17 这两个是 RW sysctl，直接 sysctl 写，不动内核） |
| `vm_config.freezer_swap_is_active` | 1（实验开关，默认关） |

## 3. 安装

前提：**Dopamine 3.x rootless**（A12/A13 支持到 18.7.1，17.3.1 在范围内），已装
`preferenceloader`，并且 `/var/jb/basebin/libjailbreak.dylib` 存在。

```sh
# 旧包 com.gavin.swapfix 会占同一批路径、还会留一个守护进程，必须先卸
apt remove com.gavin.swapfix      # 或者 dpkg -r com.gavin.swapfix
dpkg -i com.weishi.swapfix_1.0.2_iphoneos-arm64e.deb
```

控制文件里已经写了 `Conflicts/Replaces: com.gavin.swapfix`，用 Sileo/apt 安装时会自动先卸旧包。

第一次**先只读探测**：

```sh
/var/jb/usr/local/bin/swapfixd --probe
```

把输出（或 `/var/mobile/Library/Logs/swapfixd.log`）留着。重点看：

- `kernel base` 是不是 `0xfffffff007...` 且不是 0；
- `swap quad` 有没有值，`chunk/hiwater/reclaim/min` 是否合理（chunk 一般是 65536 或 262144）；
- 9 个 sysctl 参数是否 `[+]`（`[-]` 会写原因）；
- `vm_config` 是不是「唯一候选」。

确认没问题后，设置 → SwapFix 打开开关即可；daemon 会在 5 秒内应用并回写状态。

### 3.1 如果 `vm_config` 定位不到

`vm_config` 是 `struct vm_config`（5 个 int），没有 sysctl 名字可锚定，只能按模式扫。
内核里如果出现多个候选，插件会拒绝写入。这时有两个选择：

1. 保持关闭（只做 swap 容量 + freezer 参数 + 保护档位）；
2. 手动给地址：新建
   `/var/mobile/Library/Preferences/com.weishi.swapfix.offsets.plist`
   ```xml
   <?xml version="1.0" encoding="UTF-8"?>
   <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
   <plist version="1.0"><dict>
     <key>vm_config</key><string>0xfffffff00xxxxxxx</string>
   </dict></plist>
   ```
   插件会先校验该地址上 `[0]=1、[2]=1、[4]=0` 才使用，校验不过就忽略。

地址怎么来：要么从 21D61 的 kernelcache 里算，要么把 `--probe` 输出里的候选地址
逐个确认（写之前一定要确认，写错会 panic）。

## 4. 验证

```sh
sysctl vm.swapusage
sysctl kern.memorystatus_swap_all_apps
sysctl kern.memorystatus_freeze_max_candidate_band
sysctl kern.memorystatus_freeze_pages_min
sysctl kern.memorystatus_freeze_processes_max
ls -l /private/var/vm/swapfile*
```

`vm.swapusage` 的 `total` 应该随着 swapfile 建立涨到设定容量；`used` 只有在真的换出后才会涨。

## 5. 风险与边界

- 这台机器上没有 Xcode / iOS SDK，**本仓库的二进制必须由 CI 或 macOS 编译**；
- iOS 17 的 freezer 写盘路径是启动时定死的，`vm_config` 那个实验开关是唯一能在运行时不重启就改的办法，
  但候选不唯一时会直接跳过（宁可不生效，也不要写错地址 panic）；
- `freeze_pages_max = INT_MAX` 意味着单个进程理论上可以被整块写出，SE2 只有 3GB，
  如果你看到 freeze 时卡顿，把它改小（改 `sf_apply.m` 里的 `pagesMaxTarget`）；
- 不要和其他 swap/内存类插件（原版 SwapFix、Jetsam 调整类）同时装；
- 每次重越狱后 `/var/mobile` 下的配置和备份可能丢，daemon 会从
  `swapfix.protect.backup.json` 恢复保护列表。

## 6. 目录

```
daemon/        守护进程（内核定位 + 写入 + 保护循环）
prefs/         设置面板（PSListController + App 多选）
layout/        LaunchDaemon / PreferenceLoader 入口
build/         编译、签名、打 deb（macOS）
docs/          移植笔记、设备端 README
.github/       GitHub Actions（macos-14 出 deb）
```
