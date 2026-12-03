SwapFix (iOS 17 版)
====================

适用：iPhone SE 2 (iPhone12,8) / iOS 17.3.1 (21D61)
环境：Dopamine 3.x rootless（需要 libjailbreak）

装完之后默认是「只读模式」：守护进程会探测内核、把结果写进日志，
但一个字节都不改。要真的写入必须先确认探测结果。

第一步：只读探测
----------------
  /var/jb/usr/local/bin/swapfixd --probe

重点看这几行：
  kernel base=0xfffffff0...   ← 必须是 0xfffffff0 开头，不能是 0
  writable=1                  ← 可写
  --- 内核段表 ---            ← 应该有 __TEXT / __DATA / __DATA_CONST ...
  [+] <参数名> 0x... __DATA.__data 当前=<值>
  [-] <参数名> 原因           ← 没定位到的会写明原因（这个内核没有 / 候选不唯一 / …）

同时全文会写进 /var/mobile/Library/Logs/swapfixd.log。

第二步：确认后再开
------------------
  /var/jb/usr/local/bin/swapfixd --enable

它会立刻应用一次，输出会告诉你哪几项成功、哪几项跳过、哪几项失败。
关掉（只探测不写）：
  /var/jb/usr/local/bin/swapfixd --disable

设置 -> SwapFix 里也有同样的开关，以及容量 / 保护 App。

第三步：验证
------------
  sysctl vm.swapusage
  sysctl kern.memorystatus_swap_all_apps
  sysctl kern.memorystatus_freeze_max_candidate_band
  ls -l /private/var/vm/swapfile*

注意
----
* 所有内核地址都是运行时定位 + 用 sysctl 当前值反证；定位不到、
  候选不唯一、或者回读不一致时只写日志，不会盲写。
* 缩容（改小 swap 容量）需要重启手机才会真正删掉 swapfile。
* 「强制 iPad swap 通路」（vm_config）是实验开关，默认关闭；
  它在候选不唯一时会拒绝写入。
* 卸载：dpkg -r com.weishi.swapfix，然后重启。
