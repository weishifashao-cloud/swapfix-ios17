SwapFix (iOS 17 版)
====================

适用：iPhone SE 2 (iPhone12,8) / iOS 17.3.1 (21D61)
环境：Dopamine 3.x rootless（需要 libjailbreak）

安装后
------
1. 启动守护进程（LaunchDaemon 会自动拉起；也可以手动）：
   /var/jb/usr/bin/launchctl load /var/jb/Library/LaunchDaemons/com.weishi.swapfixd.plist

2. 第一次建议只跑只读探测：
   /var/jb/usr/local/bin/swapfixd --probe

   它会把 kernel base、每个参数的地址、校验结果打印出来，
   同时写到 /var/mobile/Library/Logs/swapfixd.log。

3. 设置 -> SwapFix 里改容量 / 开关 / 保护 App。
   改完 5 秒内守护进程会自动重新应用。

4. 应用后再探一次，确认各参数已经变成目标值：
   /var/jb/usr/local/bin/swapfixd --probe
   sysctl vm.swapusage
   sysctl kern.memorystatus_swap_all_apps
   sysctl kern.memorystatus_freeze_max_candidate_band

注意
----
* 所有内核地址都是运行时定位 + 交叉校验，定位不到或候选不唯一时
  只写日志，不会盲写。
* 缩容（改小 swap 容量）需要重启手机才会真正删掉 swapfile。
* “强制 iPad swap 通路”是实验开关：iOS 17 把 freezer 能否写盘
  固定在 vm_config.freezer_swap_is_active 上，运行时改它有风险，
  默认关闭。
* 卸载：dpkg -r com.weishi.swapfix，然后重启。
