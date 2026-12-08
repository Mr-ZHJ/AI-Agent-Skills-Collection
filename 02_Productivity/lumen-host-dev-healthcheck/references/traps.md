# 误判实战记录（判读前必读）

这些记录来自真实的 Windows 体检实践；每一条都曾经导致过误判。判读时先对照本表，再下结论。

## 11 条误判对照表

| 误判 | 事实 | 检查方法 |
|---|---|---|
| 把非系统盘根目录下的数字/普通名目录（如 F 盘根下的用户名目录）当成残留目录 | 它可能是 Shell Folders 重定向的文档/图片/音乐/视频目录 | 读 `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders` 的 `Personal` 等键 |
| 直接删厂商工具目录（如傲梅还原位于系统盘根的 Aomei 目录） | BCD 里可能有 PE 启动项指向它的 `.wim`，删文件会让该启动项指向空 | `bcdedit /enum all` 搜关键词，先删启动条目再删文件 |
| 以为管理员/SYSTEM 能删安全中心登记 | `HKLM\SOFTWARE\Microsoft\Security Center\Provider\Av\{GUID}` 的 ACL 只给 `NT SERVICE\wscsvc` Delete 权限 | 读 ACL（`RegistryKey.GetAccessControl`），安全模式也无解 → 判定不处理 |
| 把同一产品两条卸载登记当重复（如 Autodesk ODIS） | bundle 与 app 双登记是安装方式的设计 | 看是否一条有 `UninstallString`、一条无 |
| 用「重启」验证快速启动故障 | 重启不走休眠恢复路径，永远看不出问题 | 必须完整**关机 → 开机** |
| 以为「重装驱动」就升级了 | 同版本重装不改文件，`oemNN.inf` 的 `LastWriteTime` 不变 | 对比 `%WINDIR%\INF\oem*.inf` 时间戳与 `DriverVer` |
| 把 `Ntfs 147/149` 当磁盘故障 | 多条同秒、时长跨挂起期 → 统计假象 | 看时间戳是否集中在唤醒瞬间 |
| 把 `WUDFRd 219` 当新引入的问题 | 可能早在数天前就存在 | 按时间排序找最早一条 |
| 把 `WUDFRd 219` 判为观察项并跨次跟踪 | 2026-12-02 实机确认：该机型每次开机都出现且系统自动重试成功（UMDF 用户态组件首试失败后重载成功），设备 ProblemCode = 0、功能正常，30 天 136 条全为同一模式；曾因此被累计 6 次误导升级"建议处理" | 判定**噪音**、不进 observe 跟踪；仅设备管理器出现感叹号或功能异常时才升级排查 |
| 用 `Win32_PnPSignedDriver.InfName` 匹配 DriverStore 目录名判定孤儿驱动 | 前者是 `oemNN.inf`，后者是原始 INF 名，映射永不成立 → 满屏假阳性（实测把 6 个正常服务误判为孤儿） | 改用 `Auto + Stopped + ExitCode 1066` 判据，或提权后用 `pnputil /enum-drivers` |
| 只按 `Id` 统计事件 | 同一 Id 在不同来源里含义完全不同（System 里 `Id=11` 既有磁盘错误也有大量 Kernel-General）→ 实测把 1 条磁盘错误放大成 100 条 | 过滤条件必须带 `ProviderName` |
| 把「枚举被拒」当成「体积为 0」 | `%WINDIR%\Temp` 非管理员读不到，会显示 0 MB | 显式探测枚举权限，标注 `accessDenied`，不要据此判定「无用」 |

## 实现限制（必须如实写进报告）

1. **严格孤儿驱动判定受限。** 把 DriverStore 目录名映射回 `oemNN.inf` 只有 `pnputil /enum-drivers`（需管理员）能给出。非管理员环境下脚本用 `ExitCode 1066` 作等价信号，并在 `deviceBindingCheck` 字段标注 `limited`。报告中必须带上该标注，不得声称做了设备级 INF 绑定核对。
2. **非管理员采集的部分字段写「需管理员」。** 含 `pnputil /enum-drivers`、`vssadmin`、`bcdedit`、SMART 可靠性计数。不要报错中断。
3. **体积统计有时间上限。** 单目录默认 15 秒、热点深度 4、全局 5 分钟；超时截断的结果仍输出（`truncated` 语义），报告数字被视为下限。

## 事件日志判读补充口径

- 事件定义**必须带 ProviderName** 过滤；Provider 过滤后为 0 但无 Provider 时计数 >0，输出的 `note` 字段会标注「同 Id 另有 N 条其它来源事件（已按 Provider 排除）」——此时不要立刻判定「无事件」，先检查 Provider 名是否拼写正确。
- 判「正在发生」的基准是 [最近一次出现时间 vs 本次开机时间]，不是 7 天窗口有没有——窗口内的旧记录可能早已修复。
