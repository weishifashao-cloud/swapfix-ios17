# CHANGELOG

## 1.0.4

- prefs: 「swap 容量」「选择保护 App」不再走 PSListController 的 `detail` 实例化流程，
  改为按钮 cell 自行 push（修复点击闪退到桌面：`unrecognized selector`）。
- kernel: `gSystemInfo` 改为直接读本进程内存（原来用 `kread64` 读用户态地址，base 永远校验失败）。
- kernel: freezer 参数改为在 `experiment_spec` 里扫指针字段，用 sysctl 实值反证。
- kernel: `stripPAC` 改为按 bit47 符号扩展；扫描块增加重叠；默认只读，`--enable` 后才写。
