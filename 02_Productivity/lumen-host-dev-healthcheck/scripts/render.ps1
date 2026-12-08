<#
.SYNOPSIS
    体检报告渲染器：把 collect.ps1 输出的 JSON 渲染为 Markdown。

.DESCRIPTION
    写操作仅三种：
      1. 写报告 .md（默认 ~/.healthcheck/reports/<编号>-HealthCheck.md）
      2. 把本次 JSON 快照复制到同目录（供 -Compare 使用）
      3. 更新观察项状态 ~/.healthcheck/state/observe.json（跨次累计，连续 3 次升级建议处理）
    其余全部为内存计算。

    缺失字段一律渲染为「未采集」，不臆造；不适用的写「不适用」。

.PARAMETER InputFile
    collect.ps1 产出的 JSON 路径（必填）。

.PARAMETER OutFile
    输出的 Markdown 路径；缺省按报告编号自动生成。

.PARAMETER Compare
    与 ~/.healthcheck/reports/ 中最近一份 JSON 快照做 Δ 对比。

.PARAMETER TemplatePath
    报告骨架模板；缺省取 ../templates/report.md。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File render.ps1 -InputFile "$env:TEMP\hc.json" -Compare
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$InputFile,
    [string]$OutFile,
    [switch]$Compare,
    [string]$TemplatePath
)

$ErrorActionPreference = 'Continue'
$NA = '未采集'

# --------------------------------------------------------------- 基础取值
function V {
    param($Value, [string]$Suffix = '')
    if ($null -eq $Value) { return $NA }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return $NA }
    return ($s + $Suffix)
}
function VB {
    param($Value)
    if ($Value -eq $true) { return '是' }
    if ($Value -eq $false) { return '否' }
    return $NA
}
function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}
# 数组取值：过滤 $null 元素。
# 不要用 (Get-Arr ...)[0] 之外的技巧：空值会被包成「含一个 $null 的数组」，Count 为 1 造成假阳性。
function Get-Arr {
    param($Object, [string]$Name)
    $v = Get-Prop $Object $Name
    if ($null -eq $v) { return @() }
    return @($v | Where-Object { $null -ne $_ })
}

# 读取输入
if (-not (Test-Path -LiteralPath $InputFile)) {
    Write-Error "找不到输入文件: $InputFile"
    exit 1
}
$rawJson = [System.IO.File]::ReadAllText($InputFile, [System.Text.Encoding]::UTF8)
try {
    $d = $rawJson.TrimStart([char]0xFEFF) | ConvertFrom-Json
} catch {
    Write-Error "JSON 解析失败: $($_.Exception.Message)"
    exit 1
}

$genAt = if ($d.meta.generatedAt) { [datetime]$d.meta.generatedAt } else { Get-Date }
$reportId = $genAt.ToString('yyyy-MM-dd-HHmm')
$timeZone = V $d.meta.timeZone
$reportsDir = Join-Path $env:USERPROFILE '.healthcheck\reports'
$stateDir   = Join-Path $env:USERPROFILE '.healthcheck\state'
$statePath  = Join-Path $stateDir 'observe.json'
$today      = $genAt.ToString('yyyy-MM-dd')

# 本次实际采集了哪些章节（-Quick / -Sections 会裁剪）；未采集的章节必须显式说明，不能渲染成 0
$metaSections = @()
if ($d.meta -and $d.meta.sections) { $metaSections = @($d.meta.sections) }
function Has-Section {
    param([string]$Name)
    if ($metaSections.Count -eq 0) { return $true }
    return ($metaSections -contains $Name)
}

if (-not $OutFile) { $OutFile = Join-Path $reportsDir ("$reportId-HealthCheck.md") }
if (-not $TemplatePath) {
    if ($PSScriptRoot) { $TemplatePath = Join-Path $PSScriptRoot '..\templates\report.md' }
}
if ($TemplatePath -and -not (Test-Path -LiteralPath $TemplatePath)) {
    Write-Error "找不到模板: $TemplatePath"
    exit 1
}

# --------------------------------------------------------------- 判读引擎
$findings = New-Object System.Collections.ArrayList
function Add-Finding {
    param([string]$Level, [string]$Title, [string]$Phenomenon, [string]$RootCause,
          [string]$Action, [string]$Verify = '', [string]$Rollback = '')
    [void]$findings.Add([pscustomobject]@{
        level = $Level; title = $Title; phenomenon = $Phenomenon; rootCause = $RootCause
        action = $Action; verify = $Verify; rollback = $Rollback
    })
}

$evtSection = Get-Prop $d 'events'
$e7  = Get-Prop $evtSection 'window7d'
$e30 = Get-Prop $evtSection 'window30d'

function EvCount { param($Key) $n = Get-Prop $e7 $Key; if ($n) { return [int]$n.count } else { return 0 } }
function EvFirst { param($Key) $n = Get-Prop $e7 $Key; if ($n) { return $n.firstSeen } else { return $null } }
function EvLast  { param($Key) $n = Get-Prop $e7 $Key; if ($n) { return $n.lastSeen } else { return $null } }

# 关键判据：事件「最近一次」是否晚于「本次开机」。
# 7 天窗口会把已修复只是还在窗口内的旧记录继续算作故障，必须据此降级。
$lastBootTime = $null
$lbRaw = Get-Prop (Get-Prop $d 'baseline') 'lastBoot'
if ($lbRaw) { try { $lastBootTime = [datetime]$lbRaw } catch { $lastBootTime = $null } }

function Test-Recent {
    param($LastSeen)
    if (-not $LastSeen) { return $null }
    if (-not $lastBootTime) { return $null }
    try { return ([datetime]$LastSeen -ge $lastBootTime) } catch { return $null }
}

# 1) 快速启动故障链：29 + 41 + 6008 成对
if (Has-Section 'events') {
if ((EvCount 'kernelBoot29') -gt 0 -and (EvCount 'kernelPower41') -gt 0 -and (EvCount 'unexpected6008') -gt 0) {
    $fsActive = Test-Recent (EvLast 'kernelBoot29')
    $fsLevel  = if ($fsActive -eq $false) { '观察项' } else { '故障' }
    $fsNote   = if ($fsActive -eq $false) { "；最近一次早于本次开机（$(V $lbRaw)），当前未复发，需再观察 1-2 次关机开机确认" } else { '' }
    Add-Finding $fsLevel '快速启动故障链（29 + 41 + 6008）' `
        ("近 7 天：Kernel-Boot 29 x {0}，Kernel-Power 41 x {1}，EventLog 6008 x {2}；最早 {3}{4}" -f `
            (EvCount 'kernelBoot29'), (EvCount 'kernelPower41'), (EvCount 'unexpected6008'), (V (EvFirst 'kernelBoot29')), $fsNote) `
        'hiberfil.sys 读写失败（0xC00000D4）：快速启动需恢复内核会话，文件损坏即回退为完整冷启动，并同时留下 41/6008 的误报。' `
        '关闭快速启动（保留休眠）：HiberbootEnabled = 0；若从不休眠再执行 powercfg /h off 释放休眠文件。' `
        '连续 2 次关机开机后，29/41/6008 均应为 0。注意：重启不走休眠恢复路径，用重启验证无效。' `
        'GUI：电源选项 - 选择电源按钮功能 - 勾回启用快速启动。'
}

# 2) 服务启动即退出（7024 形态）
$suspicious = (Get-Arr (Get-Prop $d 'drivers') 'suspiciousServices')
if ($suspicious.Count -gt 0) {
    $names = ($suspicious | ForEach-Object { "$($_.service)(ExitCode=$($_.exitCode))" }) -join '、'
    Add-Finding '故障' 'AUTO_START 服务启动后立即退出' `
        "可疑服务：$names" `
        '典型为孤儿驱动包：驱动包注册了 AUTO_START 服务，但硬件不存在或未绑定任何设备。' `
        '逐个核对服务与驱动包：sc config <svc> start= disabled 后观察是否仍报 7024；确认孤儿后 pnputil /delete-driver <oemNN.inf> /uninstall（不加 /force）。' `
        '重启后 7024 应归零，相关设备功能不受影响。' `
        '注意：pnputil 卸载会同时移除 INF 注册的服务，恢复需重装驱动包。'
} elseif ((EvCount 'svc7024') -gt 0) {
    $svcActive = Test-Recent (EvLast 'svc7024')
    $svcNote   = if ($svcActive -eq $false) { "；最近一次早于本次开机（$(V $lbRaw)），当前未复发" } else { '；本次开机后仍在发生' }
    Add-Finding '观察项' '存在 7024 但未定位到可疑服务' `
        ("近 7 天 7024 x {0}{1}" -f (EvCount 'svc7024'), $svcNote) `
        '服务启动后退出，但 Auto + Stopped + ExitCode 1066 的服务清单为空，可能已修复或为一次性退出。' `
        '读取 7024 事件正文确认服务名，再与 services 清单对照。' `
        '确认对应服务不再报错即可关闭。' '无。'
}

# 3) 设备异常
$problem = (Get-Arr (Get-Prop $d 'drivers') 'problemDevices')
if ($problem.Count -gt 0) {
    Add-Finding '故障' '设备工作不正常' `
        (($problem | ForEach-Object { "$($_.name)(Code=$($_.errorCode))" }) -join '、') `
        'ConfigManagerErrorCode 非 0 表示驱动未加载或资源冲突。' `
        '在设备管理器中查看具体错误码，重装或更新对应驱动。' `
        '错误码归 0 且设备状态为 OK。' '回滚驱动版本。'
}

# 4) 磁盘健康与空间
$vols = (Get-Arr (Get-Prop $d 'disk') 'volumes')
foreach ($v in $vols) {
    if ($v.usedPct -ne $null -and [double]$v.usedPct -ge 90) {
        Add-Finding '故障' ("分区空间告急：" + $v.drive) `
            ("{0} 已用 {1}%（剩余 {2} GB）" -f $v.drive, $v.usedPct, $v.freeGB) `
            '剩余空间低于 10%，会影响更新、休眠文件写入与临时文件。' `
            '按清理候选先回收空间，再定位增长源。' `
            '占用率降到 85% 以下。' '无（删除类操作不可回滚）。'
    }
}
$diskHealth = Get-Prop (Get-Prop $d 'baseline') 'diskHealth'
if ($diskHealth -and $diskHealth -ne 'Healthy') {
    Add-Finding '故障' '系统盘健康状态异常' "HealthStatus = $diskHealth" '物理磁盘报告非 Healthy。' '立即备份并做 SMART 检测。' 'HealthStatus 恢复 Healthy。' '无。'
}

# 5) 观察项与噪音
if ((EvCount 'wudfrd219') -gt 0) {
    # 判读修正（2026-12-02 用户实机确认）：该事件在部分机型上每次开机都会出现且
    # 重试成功（UMDF 加载首试失败、随后系统自动重载成功），设备 ProblemCode = 0、
    # 功能无异常——属已知开机噪音而非观察项。不再进观察项跟踪，避免跨次累计被
    # 误升级为"建议处理"。
    Add-Finding '噪音' 'WUDFRd 用户态驱动加载失败（219）——已知开机重试噪音' `
        ("近 7 天 {0} 条（模式：开机首试失败后系统自动重载成功）" -f (EvCount 'wudfrd219')) `
        '设备的内核驱动正常、ProblemCode = 0；UMDF 用户态组件开机首试加载失败后由系统自动重试成功，每次开机重复出现，属已知噪音模式。' `
        '无需处理；仅在设备管理器出现黄色感叹号或设备功能异常时再升级排查。' `
        '设备功能正常即维持噪音判定。' '无。'
}
if ((EvCount 'ntfs147') -gt 0 -or (EvCount 'ntfs149') -gt 0) {
    Add-Finding '噪音' 'Ntfs 147/149 高延迟 IO 告警' `
        ("147 x {0}，149 x {1}" -f (EvCount 'ntfs147'), (EvCount 'ntfs149')) `
        '若多条事件时间戳集中在睡眠唤醒瞬间，且耗时跨越挂起时段，属统计假象而非真实 IO 故障。' `
        '核对时间戳是否聚集在唤醒时刻：是则不处理；否则检查磁盘 SMART。' `
        '唤醒后不复发即为假象。' '无。'
}
if ((EvCount 'dptf') -gt 0) {
    Add-Finding '观察项' 'DPTF/ESIF 用户态日志噪音' `
        ("近 7 天 {0} 条" -f (EvCount 'dptf')) `
        '内核态 DPTF 驱动正常运行时，ESIF 用户态仍可能打印 ERROR；不影响温控策略执行。' `
        '记录版本号与首次出现日期；同版本重装通常无效，需等厂商更新。' `
        '设备管理器中 Dynamic Tuning 相关设备状态为 OK。' '无。'
}
if ((EvCount 'disk11') -gt 0) {
    Add-Finding '观察项' '磁盘控制器错误（disk 11）' `
        ("近 7 天 {0} 条" -f (EvCount 'disk11')) `
        '需确认是否位于非系统盘（如 U 盘/移动盘）；系统盘若反复出现则需检查线缆与固件。' `
        '对照事件正文中的设备号，确认是否为外部设备。' `
        '系统盘 SMART 正常且不再复现。' '无。'
}

# ExtraChecks 自定义事件的判读提示（key 以 x- 开头；观察项详表见第 7 节）
$extraEvtKeys = @()
if ($e7) {
    $extraEvtKeys = @($e7.PSObject.Properties.Name | Where-Object { $_ -like 'x-*' })
}
foreach ($k in $extraEvtKeys) {
    $n = Get-Prop $e7 $k
    if ($n -and [int]$n.count -gt 0) {
        $label = V $n.label
        Add-Finding '观察项' ("扩展事件：$label") `
            ("近 7 天 x {0}，最近 {1}" -f $n.count, (V $n.lastSeen)) `
            '来自 ExtraChecks 外置清单的自定义事件；根因由清单编写者定义或人工判读。' `
            '按自定义事件的说明处理；如为一次性现象可归档观察。' '复查对应事件不再出现。' '无。'
    }
}

# 6) 电源配置
$boot = Get-Prop $d 'boot'
$hiberboot = Get-Prop $boot 'hiberbootEnabled'
$hiberfil = Get-Prop (Get-Prop $d 'disk') 'hiberfil'
if ($hiberboot -eq 1 -and $hiberfil -and (EvCount 'kernelBoot29') -eq 0) {
    Add-Finding '观察项' '快速启动已开启但历史可能有失败记录' `
        ("HiberbootEnabled = 1，hiberfil {0} GB" -f $hiberfil.sizeGB) `
        '若历史上出现过 29/41/6008，开启快速启动有复发风险；SSD 上关闭快速启动几乎无性能损失。' `
        '建议保持关闭（HiberbootEnabled = 0）。' `
        '连续多次关机开机无 29。' 'GUI 一键开启。'
}
if ($hiberfil) {
    Add-Finding '观察项' '休眠文件占用磁盘' `
        ("hiberfil.sys 占 {0} GB" -f $hiberfil.sizeGB) `
        '休眠功能开启时该文件必然存在；若从不使用休眠则纯属占用。' `
        '确认不使用休眠后执行 powercfg /h off（管理员）。' `
        '文件消失、休眠选项从电源菜单移除。' 'powercfg /h on 可恢复（会重建文件）。'
}

$pfSettings = (Get-Arr (Get-Prop $d 'disk') 'pagefileSettings')
$pfUsage    = (Get-Arr (Get-Prop $d 'disk') 'pagefileUsage')
foreach ($pf in $pfSettings) {
    if (-not $pf.systemManaged) {
        $use = $pfUsage | Where-Object { $_.name -eq $pf.name } | Select-Object -First 1
        $peak = if ($use) { $use.peakMB } else { $null }
        Add-Finding '观察项' ("固定大小分页文件：" + $pf.name) `
            ("配置 {0}-{1} MB，实际分配 {2} MB，峰值使用 {3} MB" -f $pf.initialMB, $pf.maximumMB, $(if($use){$use.allocatedMB}else{$NA}), (V $peak)) `
            '固定大小且峰值为 0 表示预留但闲置；若该盘不是系统盘，多数场景可改为系统托管或移除。' `
            '确认无内核转储需求后可调整（需管理员 + 重启生效）。' `
            '重启后 Win32_PageFileSetting 与 Commit Limit 符合预期。' '改回原固定值即可。'
    }
}

# 7) BIOS 陈旧
$biosDate = Get-Prop (Get-Prop $d 'baseline') 'biosDate'
if ($biosDate) {
    try {
        $age = ((Get-Date) - [datetime]$biosDate).TotalDays / 365
        if ($age -gt 3) {
            Add-Finding '观察项' 'BIOS 版本陈旧' `
                ("{0}（{1}，约 {2:N1} 年）" -f (V (Get-Prop (Get-Prop $d 'baseline') 'biosVersion')), $biosDate, $age) `
                '旧 BIOS 可能缺少电源管理与安全修复；但刷新有变砖风险。' `
                '仅在明确需要（如电源异常、兼容性问题）时，从厂商官网按机型下载并用官方工具刷新。' `
                '刷新后版本号变化、电源行为正常。' '注意：BIOS 回滚困难，务必备份与接电源操作。'
        }
    } catch { }
}

# 8) 残留账户
$accounts = Get-Prop $d 'accounts'
$suspect = (Get-Arr $accounts 'suspectAccounts')
$activeSuspect = @($suspect | Where-Object { $_.enabled -eq $true })
if ($activeSuspect.Count -gt 0) {
    Add-Finding '观察项' '启用中的残留沙箱账户' `
        (($activeSuspect | ForEach-Object { "$($_.name)（$($_.verdict)）" }) -join '、') `
        '沙箱账户通常无配置文件目录、从未登录；保持启用会扩大攻击面。' `
        '禁用而非删除（可一条命令恢复）；确认对应工具不再使用后再删除。' `
        '账户 Enabled = False。' 'Enable-LocalUser -Name <账户名>。'
}
} # end Has-Section events

# --------------------------------------------------------------- 观察项状态更新（observe.json 写入）
$obs = Get-Prop $d 'observe'
$obsItems = (Get-Arr $obs 'items')
$oldStateRaw = Get-Prop $obs 'state'

# 解析旧状态为可变哈希表（顶层 items.<key>）
$oldItems = @{}
if ($oldStateRaw -and $oldStateRaw.items) {
    foreach ($p in $oldStateRaw.items.PSObject.Properties) { $oldItems[$p.Name] = $p.Value }
}

$newItems = [ordered]@{}
foreach ($o in $obsItems) {
    if ([int]$o.count30d -gt 0) {
        $old = $oldItems[$o.key]
        if ($old -and $old.count) {
            $newItems[$o.key] = @{
                firstSeen  = [string]$old.firstSeen
                count      = [int]$old.count + 1
                lastSeen   = $today
                resolvedAt = $null
            }
        } else {
            $newItems[$o.key] = @{
                firstSeen  = $(if ($o.firstSeen) { [string]$o.firstSeen } else { $today })
                count      = 1
                lastSeen   = $today
                resolvedAt = $null
            }
        }
    } else {
        # 本次未出现：保留历史并标记 resolved（供追溯），不再计入活跃
        $old = $oldItems[$o.key]
        if ($old) {
            $newItems[$o.key] = @{
                firstSeen  = [string]$old.firstSeen
                count      = [int]$old.count
                lastSeen   = [string]$old.lastSeen
                resolvedAt = $today
            }
        }
    }
}
$stateJson = [ordered]@{ updatedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); items = $newItems }

function Get-StateStreak {
    param([string]$Key)
    if ($newItems.Contains($Key)) { return [int]$newItems[$Key].count }
    return 0
}

# --------------------------------------------------------------- 分区与基线
$b = Get-Prop $d 'baseline'
$baselineLines = @(
    '| 项目 | 值 |',
    '|---|---|',
    ("| 机型 | {0}" -f (V (Get-Prop $b 'model'))),
    ("| 主板 | {0} |" -f (V (Get-Prop $b 'baseBoard'))),
    ("| CPU | {0}，{1} 核 {2} 线程 |" -f (V (Get-Prop $b 'cpuName')), (V (Get-Prop $b 'cpuCores')), (V (Get-Prop $b 'cpuThreads'))),
    ("| 内存 | {0} GB（可用 {1} GB） |" -f (V (Get-Prop $b 'ramTotalGB')), (V (Get-Prop $b 'ramFreeGB'))),
    ("| 系统盘 | {0}，{1}，{2} GB，{3} |" -f (V (Get-Prop $b 'diskModel')), (V (Get-Prop $b 'diskMedia')), (V (Get-Prop $b 'diskSizeGB')), (V (Get-Prop $b 'diskHealth'))),
    ("| BIOS | {0}，{1} |" -f (V (Get-Prop $b 'biosVersion')), (V (Get-Prop $b 'biosDate'))),
    ("| 系统 | {0}，{1}（Build {2}） |" -f (V (Get-Prop $b 'osCaption')), (V (Get-Prop $b 'osVersion')), (V (Get-Prop $b 'osBuild'))),
    ("| 系统安装日期 | {0} |" -f (V (Get-Prop $b 'osInstallDate'))),
    ("| 上次开机 | {0} |" -f (V (Get-Prop $b 'lastBoot')))
)
$volLines = @('| 盘符 | 卷标 | 容量 | 剩余 | 占用率 |', '|---|---|---|---|---|')
foreach ($v in $vols) {
    $volLines += ("| {0} | {1} | {2} GB | {3} GB | {4}% |" -f $v.drive, (V $v.label), $v.sizeGB, $v.freeGB, $v.usedPct)
}
$memLines = @()
$memLines += ("- 分页文件配置：" + $(if ($pfSettings.Count -gt 0) { ($pfSettings | ForEach-Object { "$($_.name) $(if($_.systemManaged){'系统托管'}else{"$($_.initialMB)-$($_.maximumMB) MB"})" }) -join '；' } else { $NA }))
$memLines += ("- 分页文件用量：" + $(if ($pfUsage.Count -gt 0) { ($pfUsage | ForEach-Object { "$($_.name) 分配$($_.allocatedMB)MB / 峰值$(V $_.peakMB)MB" }) -join '；' } else { $NA }))
$memLines += ("- 休眠文件：" + $(if ($hiberfil) { "$([math]::Round($hiberfil.sizeGB,2)) GB @ $($hiberfil.path)" } else { '不存在' }))
$baselineBlock = ($baselineLines -join "`n") + "`n`n### 分区`n`n" + ($volLines -join "`n") + "`n`n" + ($memLines -join "`n")

# --------------------------------------------------------------- 总览
$fatal  = @($findings | Where-Object { $_.level -eq '故障' })
$watch  = @($findings | Where-Object { $_.level -eq '观察项' })
$noise  = @($findings | Where-Object { $_.level -eq '噪音' })
$overviewLines = @(
    '| 状态 | 项目 |',
    '|---|---|',
    '| 已修复 | 无（本次为只读体检） |',
    '| 已清理 | 无（本次为只读体检） |',
    ('| 待你处理 | {0} |' -f $(if ($fatal.Count -gt 0) { ($fatal | ForEach-Object { $_.title }) -join '、' } else { '无' })),
    ('| 观察项 | {0} |' -f $(if ($watch.Count -gt 0) { ($watch | ForEach-Object { $_.title }) -join '、' } else { '无' })),
    ('| 噪音 | {0} |' -f $(if ($noise.Count -gt 0) { ($noise | ForEach-Object { $_.title }) -join '、' } else { '无' }))
)

# --------------------------------------------------------------- 分项详情
$detailLines = @()
if ($findings.Count -eq 0) {
    $detailLines += '本次未发现需要处理的问题。'
} else {
    $i = 0
    $rankMap = @{ '故障' = 0; '观察项' = 1; '噪音' = 2 }
    foreach ($f in ($findings | Sort-Object { $rankMap[$_.level] })) {
        $i++
        $detailLines += ("### 3.{0} [{1}] {2}" -f $i, $f.level, $f.title)
        $detailLines += ''
        $detailLines += '| 项 | 内容 |'
        $detailLines += '|---|---|'
        $detailLines += ("| 现象 | {0} |" -f ($f.phenomenon -replace '\|', '/'))
        $detailLines += ("| 根因 | {0} |" -f ($f.rootCause -replace '\|', '/'))
        $detailLines += ("| 处置 | {0} |" -f ($f.action -replace '\|', '/'))
        $detailLines += ("| 验证 | {0} |" -f ($f.verify -replace '\|', '/'))
        $detailLines += ("| 回滚 | {0} |" -f ($f.rollback -replace '\|', '/'))
        $detailLines += ''
    }
}

# --------------------------------------------------------------- 清理候选
$clean = Get-Prop $d 'clean'
$cands = (Get-Arr $clean 'candidates')
$cleanLines = @('| 项目 | 预估释放 | 档位 | 状态 | 来源 | 判定依据 |', '|---|---|---|---|---|---|')
$safeMB = 0.0; $confirmMB = 0.0
foreach ($c in $cands) {
    if (-not $c.exists) { continue }
    $tierText = if ($c.tier -eq 'safe') { '可安全删除' } else { '需确认' }
    $mb = if ($null -ne $c.mb) { [double]$c.mb } else { 0 }
    if ($c.tier -eq 'safe') { $safeMB += $mb } else { $confirmMB += $mb }
    $sizeText = if ($c.accessDenied) { '需管理员复核' } elseif ($null -ne $c.mb) { ("{0} MB" -f $c.mb) } else { $NA }
    $orgText = if ($c.origin -eq 'external') { 'ExtraChecks' } else { '内置' }
    $cleanLines += ("| {0} | {1} | {2} | 待确认 | {3} | {4} |" -f $c.path, $sizeText, $tierText, $orgText, ($c.reason -replace '\|', '/'))
}
if ($cands.Count -eq 0) { $cleanLines += "| $NA | $NA | $NA | $NA | $NA | 未采集 |" }
$cleanLines += ''
$cleanLines += ("**合计**：可安全删除约 **{0} MB**；需确认约 **{1} MB**。所有项均为候选，未经确认不执行。" -f [math]::Round($safeMB,1), [math]::Round($confirmMB,1))
if (-not (Has-Section 'clean')) { $cleanLines = @('本次未采集清理候选（-Quick 或 -Sections 未包含 clean 章节）。') }

# --------------------------------------------------------------- 判定不处理
$notHandled = @()
$av = Get-Prop $d 'av'
$ghosts = @((Get-Arr $av 'securityCenter2') | Where-Object { $_.ghost -eq $true })
foreach ($g in $ghosts) {
    $notHandled += ("### 幽灵 AV 登记：{0}`n`n- 位置：`HKLM\SOFTWARE\Microsoft\Security Center\Provider\Av\`（对应 GUID 见采集 JSON）`n- 指向：`{1}`（路径不存在）`n- 状态：productState = {2}（{3}）`n- 为什么不处理：该键的 ACL 只给 `NT SERVICE\wscsvc` 删除权限，管理员、SYSTEM 与安全模式全部被拒绝；夺取所有权会弱化该安全键权限，收益仅为一个显示条目。`n- 判定：**判定不处理**（零功能影响）。" -f $g.displayName, $g.productExe, $g.productState, $g.stateHint)
}
$protected = (Get-Arr $clean 'protectedPaths')
if ($protected.Count -gt 0) {
    $ph = @('### 明确不可删的路径', '', '| 来源 | 路径 | 存在 |', '|---|---|---|')
    foreach ($p in $protected) {
        $ph += ("| {0} | {1} | {2} |" -f $p.shellFolder, $p.path, (VB $p.exists))
    }
    $ph += ''
    $ph += '这些目录由 `User Shell Folders` 指向或属于系统组件（WpSystem / WindowsApps / PerfLogs / MapData），删除等同于删用户数据或破坏应用。'
    $notHandled += ($ph -join "`n")
}
if ($notHandled.Count -eq 0) { $notHandled += '本次未识别到「判定不处理」项。' }

# --------------------------------------------------------------- 编程环境
$dev = Get-Prop $d 'dev'
$devLines = @()
if ($dev) {
    $rt = (Get-Arr $dev 'runtimes')
    $kindCn = @{ direct = '直连'; shim = 'shim'; stub = '存根' }
    $devLines += '### 6.1 运行时'
    $devLines += ''
    $devLines += '| 工具 | 版本 | 路径 | 类别 | 判定 |'
    $devLines += '|---|---|---|---|---|'
    foreach ($r in $rt) {
        $verdict = if (-not $r.found) { '不适用' }
                   elseif ($r.kind -eq 'stub') { '需关注（存根）' }
                   else { '正常' }
        $devLines += ("| {0} | {1} | {2} | {3} | {4} |" -f $r.name, (V $r.version), (V $r.path), (V $kindCn[[string]$r.kind]), $verdict)
    }
    $devLines += ''

    $pp = Get-Prop $dev 'path'
    $miss = (Get-Arr $pp 'missing')
    $dup  = (Get-Arr $pp 'duplicates')
    $devLines += '### 6.2 PATH 健康'
    $devLines += ''
    $devLines += ("- 条目总数：{0}；失效：{1}；重复：{2}" -f (V (Get-Prop $pp 'total')), $miss.Count, $dup.Count)
    if ($miss.Count -gt 0) { $devLines += ("- 失效路径：" + (($miss | ForEach-Object { "``$($_.entry)``" }) -join '、')) }
    if ($dup.Count -gt 0)  { $devLines += ("- 重复项：" + (($dup | ForEach-Object { "``$($_.entry)``x$($_.count)" }) -join '、')) }
    $devLines += ("- 判定：{0}" -f $(if ($miss.Count -eq 0 -and $dup.Count -eq 0) { '正常' } else { '需关注' }))
    $devLines += ''

    $ports = (Get-Arr $dev 'ports') | Where-Object { $_.listening }
    $devLines += '### 6.3 端口占用'
    $devLines += ''
    if ($ports.Count -gt 0) {
        $devLines += '| 端口 | 进程 | PID |'
        $devLines += '|---|---|---|'
        foreach ($p in $ports) { $devLines += ("| {0} | {1} | {2} |" -f $p.port, (V $p.process), (V $p.pid)) }
    } else { $devLines += '关注端口均未被占用。' }
    $devLines += ''

    $px = Get-Prop $dev 'proxies'
    $devLines += '### 6.4 代理与镜像'
    $devLines += ''
    $devLines += '| 项 | 值 |'
    $devLines += '|---|---|'
    $devLines += ("| npm registry | {0} |" -f (V (Get-Prop $px 'npmRegistry')))
    $devLines += ("| npm proxy | {0} |" -f (V (Get-Prop $px 'npmProxy')))
    $devLines += ("| pip | {0} |" -f ((V (Get-Prop $px 'pip')) -replace "`r?`n", '<br>'))
    $devLines += ("| git proxy | {0} |" -f (V (Get-Prop $px 'git')))
    $devLines += ("| 系统代理 | {0} |" -f (V (Get-Prop $px 'systemProxy')))
    $devLines += ''

    $caches = (Get-Arr $dev 'caches') | Sort-Object { [double]$_.mb } -Descending
    $devLines += '### 6.5 包管理器缓存'
    $devLines += ''
    if ($caches.Count -gt 0) {
        $devLines += '| 路径 | 体积 | 文件数 |'
        $devLines += '|---|---|---|'
        foreach ($c in $caches) { $devLines += ("| {0} | {1} MB | {2} |" -f $c.path, $c.mb, $c.files) }
    } else { $devLines += $NA }
    $devLines += ''

    $hot = (Get-Arr $dev 'hotspots')
    $devLines += '### 6.6 磁盘热点 Top10'
    $devLines += ''
    if ($hot.Count -gt 0) {
        $devLines += '| 路径 | 类型 | 体积 |'
        $devLines += '|---|---|---|'
        foreach ($h in $hot) { $devLines += ("| {0} | {1} | {2} MB |" -f $h.path, $h.kind, $h.mb) }
    } else { $devLines += '未发现 node_modules / .venv / target 等大目录（扫描深度 4；可按需要用 -ScanRoots 追加根目录）。' }
    $devLines += ''

    $rk = (Get-Arr $dev 'runKeys')
    $devLines += '### 6.7 开发相关自启项'
    $devLines += ''
    $devLines += ("共 {0} 项（HKLM / HKCU Run）：" -f $rk.Count)
    foreach ($r in $rk) { $devLines += ("- {0} = ``{1}``" -f $r.name, $r.value) }
} else {
    $devLines += $NA
}
if (-not (Has-Section 'dev')) { $devLines = @('本次未采集编程环境（-Quick 或 -Sections 未包含 dev 章节）。') }

# --------------------------------------------------------------- 观察项表（带跨次状态）
$verdictCn = @{ fault = '观察项（历史故障类）'; observation = '观察项'; noise = '噪音' }
$obsRenderItems = @($obsItems | Where-Object { $_.count30d -gt 0 })
$obsLines = @('| 项目 | 30 天次数 | 首次出现 | 最近出现 | 判断 |', '|---|---|---|---|---|')
foreach ($o in $obsRenderItems) {
    $verdictText = if ($o.verdict) { $verdictCn[[string]$o.verdict] } else { '观察项' }
    $streak = Get-StateStreak ([string]$o.key)
    $streakText = ''
    if ($streak -ge 3) { $streakText = "（连续 $streak 次体检仍报，**建议处理**）" }
    elseif ($streak -eq 2) { $streakText = "（连续 2 次，再报 1 次将升级）" }
    $obsLines += ("| {0} | {1} | {2} | {3} | {4}{5} |" -f $o.label, $o.count30d, (V $o.firstSeen), (V $o.lastSeen), $verdictText, $streakText)
}
if ($obsRenderItems.Count -eq 0) { $obsLines += "| 无 | 0 | $NA | $NA | 正常 |" }
$obsLines += ''
$obsLines += ("三档定义：**故障** 需处理；**观察项** 记录并跟踪；**噪音** 可忽略。观察项在 `~/.healthcheck/state/observe.json` 中跨次累计，连续 3 次仍报自动升级为「建议处理」。")
if (-not (Has-Section 'observe')) { $obsLines = @('本次未采集观察项统计（-Quick 或 -Sections 未包含 observe 章节）。') }

# --------------------------------------------------------------- 复查清单（路径动态生成）
$collectPath = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'collect.ps1' } else { 'collect.ps1' }
$renderPath  = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'render.ps1' }  else { 'render.ps1' }
# 单引号 here-string：内部反引号/引号/$ 均为字面（双引号 here-string 含 markdown 三连反引号会触发
# PS 5.1 tokenizer Bug "missing terminator: \\"@"），动态路径用占位符 Replace 注入。
$recheck = @'
```powershell
# 1) 快速启动故障是否复发（期望 0 条）
Get-WinEvent -FilterHashtable @{LogName='System'; Id=29,41,6008; StartTime=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime}

# 2) 服务启动后退出（期望 0 条）
Get-WinEvent -FilterHashtable @{LogName='System'; Id=7024; StartTime=(Get-Date).AddDays(-7)}

# 3) 系统还原点（建议 >= 1）
Get-ComputerRestorePoint

# 4) 磁盘与休眠文件
Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' |
  ForEach-Object { '{0} 剩余 {1} GB' -f $_.DeviceID, [math]::Round($_.FreeSpace/1GB,2) }
Get-ChildItem C:\ -Force -File | Where-Object Name -match 'hiberfil|pagefile'

# 5) 分页文件与快速启动
Get-CimInstance Win32_PageFileSetting | Select-Object Name, InitialSize, MaximumSize
(Get-ItemProperty ('HKLM' + ':\SYSTEM\CurrentControlSet\Control\Session Manager\Power')).HiberbootEnabled

# 6) 残留账户
Get-LocalUser | Where-Object Name -like '*Sandbox*' | Select-Object Name, Enabled

# 7) 一致性复查：重新采集并渲染
powershell -NoProfile -ExecutionPolicy Bypass -File "{{COLLECT}}" -OutFile "$env:TEMP\hc.json"
powershell -NoProfile -ExecutionPolicy Bypass -File "{{RENDER}}" -InputFile "$env:TEMP\hc.json" -Compare
```
'@
$recheck = $recheck.Replace('{{COLLECT}}', $collectPath).Replace('{{RENDER}}', $renderPath)

# --------------------------------------------------------------- 变更清单
$changeLines = @(
    '| 变更 | 可逆性 | 恢复方式 |',
    '|---|---|---|',
    '| 本次为只读体检，未做任何变更 | — | — |',
    '| 写入报告文件（本文件） | 可一键恢复 | 删除本 .md 即可 |',
    '| 写入 JSON 快照（供对比） | 可一键恢复 | 删除同名 .json 即可 |',
    '| 更新 observe.json 观察项状态 | 可一键恢复 | 删除 ~/.healthcheck/state/observe.json 即可重置 |'
)
if ($fatal.Count -gt 0) {
    $changeLines += '| 上述故障项的处理 | 逐项见第 3 节「回滚」列 | — |'
}

# --------------------------------------------------------------- 对比
$compareText = '本次未启用 -Compare。'
$prevJson = $null
if ($Compare) {
    $existing = @(Get-ChildItem -LiteralPath $reportsDir -Filter '*-HealthCheck.json' -File -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -notmatch 'Quick-HealthCheck\.json$' } |
                  Sort-Object LastWriteTime -Descending)
    if ($existing.Count -gt 0) { $prevJson = $existing[0].FullName }
    if (-not $prevJson) {
        $compareText = '本次启用了 -Compare，但 ~/.healthcheck/reports/ 中尚无历史快照（属于首次运行）。从第二次运行起会自动生成对比表。'
    }
}
if ($prevJson) {
    try {
        $pJ = [System.IO.File]::ReadAllText($prevJson, [System.Text.Encoding]::UTF8)
        $p = $pJ.TrimStart([char]0xFEFF) | ConvertFrom-Json
        $cLines = @('| 指标 | 上次 | 本次 | Δ |', '|---|---|---|---|')
        $pVols = (Get-Arr (Get-Prop $p 'disk') 'volumes')
        foreach ($v in $vols) {
            $pv = $pVols | Where-Object { $_.drive -eq $v.drive } | Select-Object -First 1
            if ($pv) {
                $delta = [math]::Round([double]$v.freeGB - [double]$pv.freeGB, 2)
                $cLines += ("| {0} 剩余 | {1} GB | {2} GB | {3}{4} GB |" -f $v.drive, $pv.freeGB, $v.freeGB, $(if($delta -ge 0){'+'}else{''}), $delta)
            }
        }
        $pObs = (Get-Arr (Get-Prop $p 'observe') 'items')
        $cLines += ("| 观察项（30 天次数合计） | {0} | {1} | {2} |" -f `
            (($pObs | Measure-Object -Property count30d -Sum).Sum), `
            (($obsRenderItems | Measure-Object -Property count30d -Sum).Sum), `
            ([int](($obsRenderItems | Measure-Object -Property count30d -Sum).Sum) - [int](($pObs | Measure-Object -Property count30d -Sum).Sum)))
        $compareText = ($cLines -join "`n") + "`n`n对比基线：``$prevJson``"
    } catch {
        $compareText = "对比失败：$($_.Exception.Message)"
    }
}

# --------------------------------------------------------------- 头部
$extraNote = if ($d.meta.extraChecks) { "；ExtraChecks：``$($d.meta.extraChecks)``" } else { '' }
$header = @(
    ("> 记录时间：{0}（{1}）" -f $genAt.ToString('yyyy-MM-dd HH:mm'), $timeZone),
    '> 操作性质：只读体检',
    ("> 报告编号：{0}{1}" -f $reportId, $extraNote),
    ("> 对比基线：{0}" -f $(if ($prevJson) { "``$prevJson``" } else { '无' }))
) -join "`n"

# --------------------------------------------------------------- 套模板
$template = [System.IO.File]::ReadAllText($TemplatePath, [System.Text.Encoding]::UTF8)
$map = @{
    '{{HEADER}}'      = $header
    '{{BASELINE}}'    = $baselineBlock
    '{{OVERVIEW}}'    = ($overviewLines -join "`n")
    '{{DETAILS}}'     = ($detailLines -join "`n")
    '{{CLEANUP}}'     = ($cleanLines -join "`n")
    '{{NOT_HANDLED}}' = ($notHandled -join "`n`n")
    '{{DEVENV}}'      = ($devLines -join "`n")
    '{{OBSERVE}}'     = ($obsLines -join "`n")
    '{{RECHECK}}'     = $recheck
    '{{CHANGES}}'     = ($changeLines -join "`n")
    '{{COMPARE}}'     = $compareText
}
$md = $template
foreach ($k in $map.Keys) { $md = $md.Replace($k, [string]$map[$k]) }

# --------------------------------------------------------------- 落盘
$outDir = Split-Path -Parent $OutFile
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
[System.IO.File]::WriteAllText($OutFile, $md, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "报告: $OutFile"

# JSON 快照（供下次 -Compare；Quick 快照带后缀标记，不作为对比基线）
$snapSuffix = if ($d.meta.quick) { '-Quick' } else { '' }
$snapshot = Join-Path (Split-Path -Parent $OutFile) ("{0}{1}-HealthCheck.json" -f $reportId, $snapSuffix)
try { Copy-Item -LiteralPath $InputFile -Destination $snapshot -Force -ErrorAction SilentlyContinue } catch { }
Write-Host "快照: $snapshot"

# observe.json 状态写入（跨次累计；连续 3 次升级建议处理）。
# 仅当本次实际采集了 observe 节才更新——-Quick 模式未采集观察项时保留原状态，不重置。
if (Has-Section 'observe') {
    $obsStateDir = Split-Path -Parent $statePath
    if (-not (Test-Path -LiteralPath $obsStateDir)) { New-Item -ItemType Directory -Path $obsStateDir -Force | Out-Null }
    $stateJsonText = $stateJson | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($statePath, $stateJsonText, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "状态: $statePath"
} else {
    Write-Host "状态: 保留原 observe.json（本次未采集 observe 节）"
}

# --------------------------------------------------------------- 终端摘要
Write-Host ''
Write-Host '=== 体检报告已生成 ==='
Write-Host ("三档统计 : 故障 {0} / 观察项 {1} / 噪音 {2}" -f $fatal.Count, $watch.Count, $noise.Count)
if (Has-Section 'clean') { Write-Host ("清理候选 : 可安全删除 {0} MB；需确认 {1} MB" -f [math]::Round($safeMB,1), [math]::Round($confirmMB,1)) } else { Write-Host '清理候选 : 本次未采集（-Quick）' }
if ($fatal.Count -gt 0) {
    Write-Host '待处理故障：'
    $fatal | ForEach-Object { Write-Host ("  - {0}" -f $_.title) }
}
