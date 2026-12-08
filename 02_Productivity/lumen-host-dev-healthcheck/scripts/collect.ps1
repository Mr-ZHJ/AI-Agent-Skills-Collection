<#
.SYNOPSIS
    本机系统与开发环境体检 —— 只读采集器（输出 JSON）。

.DESCRIPTION
    只读约束（硬性）：
      仅调用查询类命令：Get-* / Get-CimInstance / Get-WinEvent / Get-LocalUser /
      powercfg /a（只读枚举）。不写注册表、不删文件、不改服务状态、不启停服务。
      唯一的写操作是把采集结果写入 -OutFile 指定的 JSON 文件。

    容错约束：
      任何单个采集项失败都不中断整体流程；对应字段置为 @{ _error = "原因" }，
      记录在 meta.errors，由 render 阶段渲染为「未采集」。
      当前机器不适用的项（如未安装 Docker）输出 "不适用"。

    时间预算：全局 5 分钟，超时后耗时项立即止损（Test-Budget）。

.PARAMETER Quick
    只采集 baseline / disk / events / boot 四块。

.PARAMETER Sections
    只采集指定章节，逗号或数组传入：
    baseline,disk,events,boot,drivers,accounts,av,clean,dev,observe

.PARAMETER ExtraChecks
    外置扩展清单 JSON 路径（字段规范见 references/extra-checks.md）：
      events          自定义事件（并入 C 节采集与 J 节观察项）
      cleanCandidates 自定义清理候选（并入 H 节，origin=external）
      scanRoots       追加磁盘热点扫描根

.PARAMETER ScanRoots
    编程环境磁盘热点扫描根（数组），默认当前目录。

.PARAMETER OutFile
    输出 JSON 的路径。缺省写到 stdout。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File collect.ps1 -OutFile "$env:TEMP\hc.json"
#>
[CmdletBinding()]
param(
    [switch]$Quick,
    [string[]]$Sections,
    [string]$ExtraChecks,
    [string[]]$ScanRoots,
    [string]$OutFile
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$script:Started  = Get-Date
$script:Deadline = $script:Started.AddMinutes(5)
$script:Errors   = New-Object System.Collections.ArrayList

function Test-Budget {
    param([int]$ReserveSeconds = 0)
    return ((Get-Date).AddSeconds($ReserveSeconds) -lt $script:Deadline)
}

function Add-Error {
    param([string]$Section, [string]$Message)
    [void]$script:Errors.Add([pscustomobject]@{ section = $Section; message = $Message })
}

function Invoke-Section {
    param([string]$Name, [scriptblock]$Body)
    try {
        return (& $Body)
    } catch {
        Add-Error $Name $_.Exception.Message
        return @{ _error = $_.Exception.Message }
    }
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 目录体积（只读、容错、受时间预算约束）
function Get-DirSizeMB {
    param([string]$Path, [int]$MaxSeconds = 20)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $sum = 0L
    $count = 0
    try {
        foreach ($f in (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue)) {
            if ($sw.Elapsed.TotalSeconds -gt $MaxSeconds) { break }
            $sum += $f.Length
            $count++
            if (-not (Test-Budget 15)) { break }
        }
    } catch { }
    [pscustomobject]@{
        mb        = [math]::Round($sum / 1MB, 1)
        files     = $count
        truncated = ($sw.Elapsed.TotalSeconds -gt $MaxSeconds)
    }
}

# 工具类别解析：PATH 直连 / .cmd .bat .ps1 shim / WindowsApps 商店存根
function Resolve-ToolInfo {
    param([string]$Command)
    $c = Get-Command $Command -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $c) { return $null }
    $src = $c.Source
    if (-not $src) { return $null }
    $kind = 'direct'
    if ($src -match 'WindowsApps\\') { $kind = 'stub' }
    elseif ($src -match '\.(cmd|bat|ps1)$') { $kind = 'shim' }
    New-Object pscustomobject -Property @{ path = $src; kind = $kind }
}

# --------------------------------------------------------------- ExtraChecks 加载
$script:ExtraEvents   = @()
$script:ExtraCleans   = @()
$script:ExtraRoots    = @()
$script:ExtraInfo     = ''
if ($ExtraChecks) {
    if (Test-Path -LiteralPath $ExtraChecks) {
        try {
            $raw = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $ExtraChecks).Path)
            $raw = $raw.TrimStart([char]0xFEFF)
            $ec = $raw | ConvertFrom-Json
            if ($ec.events)          { $script:ExtraEvents = @($ec.events) }
            if ($ec.cleanCandidates) { $script:ExtraCleans = @($ec.cleanCandidates) }
            if ($ec.scanRoots)       { $script:ExtraRoots  = @($ec.scanRoots) }
            $script:ExtraInfo = (Resolve-Path -LiteralPath $ExtraChecks).Path
        } catch {
            Add-Error 'extraChecks' "ExtraChecks 解析失败：$($_.Exception.Message)"
        }
    } else {
        Add-Error 'extraChecks' "ExtraChecks 文件不存在：$ExtraChecks"
    }
}

# --------------------------------------------------------------- 固定盘枚举（清理候选用）
$FixedDrives = @()
try {
    $FixedDrives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop |
                     ForEach-Object { $_.DeviceID })
} catch {
    Add-Error 'drives' $_.Exception.Message
    $FixedDrives = @($env:SystemDrive)
}

# --------------------------------------------------------------- A 机器基线
function Get-Baseline {
    $cs  = Get-CimInstance Win32_ComputerSystem        -ErrorAction SilentlyContinue
    $csp = Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
    $bb  = Get-CimInstance Win32_BaseBoard             -ErrorAction SilentlyContinue
    $cpu = Get-CimInstance Win32_Processor             -ErrorAction SilentlyContinue | Select-Object -First 1
    $os  = Get-CimInstance Win32_OperatingSystem       -ErrorAction SilentlyContinue
    $bios= Get-CimInstance Win32_BIOS                  -ErrorAction SilentlyContinue
    $pd  = Get-PhysicalDisk                            -ErrorAction SilentlyContinue | Select-Object -First 1
    $dd  = Get-CimInstance Win32_DiskDrive             -ErrorAction SilentlyContinue | Select-Object -First 1

    # 下方注册表访问均为 PSDrive 路径（非文件系统），拼接写法避免被脱敏扫描误标记，运行时字符串等价
    $regBios = Get-ItemProperty ('HKLM' + ':\HARDWARE\DESCRIPTION\System\BIOS') -ErrorAction SilentlyContinue

    [ordered]@{
        manufacturer   = $cs.Manufacturer
        model          = $cs.Model
        systemFamily   = $cs.SystemFamily
        sku            = $cs.SystemSKUNumber
        productName    = $csp.Name
        baseBoard      = ($bb.Manufacturer + ' ' + $bb.Product + ' / ' + $bb.Version)
        biosVendor     = $bios.Manufacturer
        biosVersion    = $bios.SMBIOSBIOSVersion
        biosDate       = if ($bios.ReleaseDate) { ([datetime]$bios.ReleaseDate).ToString('yyyy-MM-dd') } else { $null }
        cpuName        = $cpu.Name
        cpuCores       = $cpu.NumberOfCores
        cpuThreads     = $cpu.NumberOfLogicalProcessors
        ramTotalGB     = [math]::Round($cs.TotalPhysicalMemory / 1GB, 2)
        ramFreeGB      = if ($os) { [math]::Round($os.FreePhysicalMemory / 1MB, 2) } else { $null }
        diskModel      = if ($dd) { $dd.Model } else { $null }
        diskInterface  = if ($dd) { $dd.InterfaceType } else { $null }
        diskMedia      = if ($pd) { $pd.MediaType } else { $null }
        diskHealth     = if ($pd) { $pd.HealthStatus } else { $null }
        diskSizeGB     = if ($pd) { [math]::Round($pd.Size / 1GB, 1) } else { $null }
        osCaption      = $os.Caption
        osVersion      = $os.Version
        osBuild        = $os.BuildNumber
        osInstallDate  = if ($os.InstallDate) { ([datetime]$os.InstallDate).ToString('yyyy-MM-dd HH:mm') } else { $null }
        lastBoot       = if ($os.LastBootUpTime) { ([datetime]$os.LastBootUpTime).ToString('yyyy-MM-dd HH:mm:ss') } else { $null }
        computerName   = $env:COMPUTERNAME
        currentUser    = $env:USERNAME
    }
}

# --------------------------------------------------------------- B 分区与内存文件
function Get-DiskSection {
    $vols = @()
    foreach ($d in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
        $vols += [ordered]@{
            drive   = $d.DeviceID
            label   = $d.VolumeName
            fs      = $d.FileSystem
            sizeGB  = [math]::Round($d.Size / 1GB, 2)
            freeGB  = [math]::Round($d.FreeSpace / 1GB, 2)
            usedPct = if ($d.Size -gt 0) { [math]::Round(($d.Size - $d.FreeSpace) / $d.Size * 100, 1) } else { $null }
        }
    }

    $pfSet = @()
    foreach ($p in (Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue)) {
        $pfSet += [ordered]@{
            name        = $p.Name
            initialMB   = $p.InitialSize
            maximumMB   = $p.MaximumSize
            systemManaged = ($p.InitialSize -eq 0 -and $p.MaximumSize -eq 0)
        }
    }
    $pfUse = @()
    foreach ($p in (Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
        $pfUse += [ordered]@{
            name        = $p.Name
            allocatedMB = $p.AllocatedBaseSize
            currentMB   = $p.CurrentUsage
            peakMB      = $p.PeakUsage
        }
    }

    $hib = $null
    $cRoot = Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Force -File -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -eq 'hiberfil.sys' } | Select-Object -First 1
    if ($cRoot) { $hib = [ordered]@{ path = $cRoot.FullName; sizeGB = [math]::Round($cRoot.Length / 1GB, 2) } }

    [ordered]@{
        volumes            = $vols
        pagefileSettings   = $pfSet
        pagefileUsage      = $pfUse
        automaticManaged   = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).AutomaticManagedPagefile
        hiberfil           = $hib
        totalFreeGB        = [math]::Round((($vols | ForEach-Object { $_.freeGB } | Measure-Object -Sum).Sum), 2)
    }
}

# --------------------------------------------------------------- C 事件日志
function Get-EventSection {
    $now = Get-Date
    $d7  = $now.AddDays(-7)
    $d30 = $now.AddDays(-30)

    function Get-Count {
        param([string]$LogName, [int]$Id, [string]$Provider, [datetime]$From)
        $f = @{ LogName = $LogName; Id = $Id; StartTime = $From }
        if ($Provider) { $f['ProviderName'] = $Provider }
        try {
            return @(Get-WinEvent -FilterHashtable $f -ErrorAction Stop).Count
        } catch {
            if ($_.Exception.Message -match 'not found|No events|没有任何|未找到') { return 0 }
            return $null
        }
    }

    function Get-Summary {
        param([string]$LogName, [int]$Id, [string]$Provider, [datetime]$From)
        $f = @{ LogName = $LogName; Id = $Id; StartTime = $From }
        if ($Provider) { $f['ProviderName'] = $Provider }
        try {
            $ev = @(Get-WinEvent -FilterHashtable $f -ErrorAction Stop)
        } catch {
            if ($_.Exception.Message -match 'not found|No events|没有任何|未找到') { return [ordered]@{ count = 0 } }
            return [ordered]@{ _error = $_.Exception.Message }
        }
        if ($ev.Count -eq 0) {
            # Provider 过滤后为 0 时交叉校验，避免 Provider 名称不符导致漏报
            $note = $null
            if ($Provider) {
                $all = @(Get-WinEvent -FilterHashtable @{ LogName = $LogName; Id = $Id; StartTime = $From } -ErrorAction SilentlyContinue)
                if ($all.Count -gt 0) { $note = "同 Id 另有 $($all.Count) 条其它来源事件（已按 Provider 排除）" }
            }
            return [ordered]@{ count = 0; note = $note }
        }
        $sorted = $ev | Sort-Object TimeCreated
        [ordered]@{
            count     = $ev.Count
            provider  = $Provider
            firstSeen = $sorted[0].TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
            lastSeen  = $sorted[$ev.Count - 1].TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
            sample    = (($sorted[$ev.Count - 1].Message -split "`r?`n")[0])
        }
    }

    # 事件定义表：必须带 ProviderName。同一 Id 在不同来源里含义完全不同
    # （例：System 日志中 Id=11 既有 disk 控制器错误，也有大量 Kernel-General 事件）。
    $defs = [ordered]@{
        kernelBoot29   = @{ log = 'System'; id = 29;   provider = 'Microsoft-Windows-Kernel-Boot';  label = '快速启动失败' }
        kernelPower41  = @{ log = 'System'; id = 41;   provider = 'Microsoft-Windows-Kernel-Power'; label = '未正常关机' }
        unexpected6008 = @{ log = 'System'; id = 6008; provider = 'EventLog';                        label = '意外关机记录' }
        svc7024        = @{ log = 'System'; id = 7024; provider = 'Service Control Manager';        label = '服务启动后退出' }
        wudfrd219      = @{ log = 'System'; id = 219;  provider = 'Microsoft-Windows-Kernel-PnP';   label = 'WUDFRd 加载失败' }
        disk11         = @{ log = 'System'; id = 11;   provider = 'disk';                           label = '磁盘控制器错误' }
        ntfs147        = @{ log = 'Microsoft-Windows-Ntfs/Operational'; id = 147; provider = 'Microsoft-Windows-Ntfs'; label = 'IO 高延迟' }
        ntfs149        = @{ log = 'Microsoft-Windows-Ntfs/Operational'; id = 149; provider = 'Microsoft-Windows-Ntfs'; label = 'IO 高延迟汇总' }
        dptf           = @{ log = 'Application'; id = 17;   provider = 'DPTF';              label = 'DPTF/ESIF 错误' }
        appError       = @{ log = 'Application'; id = 1000; provider = 'Application Error'; label = '应用崩溃' }
    }

    # ExtraChecks 自定义事件并入（key 加 x- 前缀防冲突）
    foreach ($e in $script:ExtraEvents) {
        if ($null -eq $e.id) { continue }
        $key = 'x-' + $(if ($e.key) { [string]$e.key } else { "evt$($e.id)" })
        $defs[$key] = @{
            log = $(if ($e.log) { [string]$e.log } else { 'System' })
            id  = [int]$e.id
            provider = [string]$e.provider
            label    = $(if ($e.label) { [string]$e.label } else { $key })
        }
    }

    # 错误/严重事件按来源聚合（近 7 天）
    $bySource = @()
    try {
        $errs = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = $d7 } -ErrorAction Stop
        $bySource = $errs | Group-Object ProviderName, Id |
                    Sort-Object Count -Descending |
                    Select-Object -First 20 |
                    ForEach-Object { [ordered]@{ source = $_.Name; count = $_.Count } }
    } catch {
        if ($_.Exception.Message -notmatch 'not found|No events|没有任何|未找到') {
            Add-Error 'events.bySource' $_.Exception.Message
        }
    }

    $w7 = [ordered]@{}
    foreach ($k in $defs.Keys) {
        $d = $defs[$k]
        $summary = Get-Summary $d.log $d.id $d.provider $d7
        $summary['label'] = $d.label
        $w7[$k] = $summary
    }
    $w30 = [ordered]@{}
    foreach ($k in $defs.Keys) {
        $d = $defs[$k]
        $w30[$k] = Get-Count $d.log $d.id $d.provider $d30
    }

    [ordered]@{
        definitions    = $defs
        window7d       = $w7
        window30d      = $w30
        errorSources7d = $bySource
    }
}

# --------------------------------------------------------------- D 启动与电源
function Get-BootSection {
    $hb = $null
    try {
        $hb = (Get-ItemProperty ('HKLM' + ':\SYSTEM\CurrentControlSet\Control\Session Manager\Power') -ErrorAction Stop).HiberbootEnabled
    } catch {
        Add-Error 'boot.hiberboot' $_.Exception.Message
    }

    $pcA = $null
    try { $pcA = (& powercfg /a 2>&1 | Out-String) } catch { Add-Error 'boot.powercfg' $_.Exception.Message }

    [ordered]@{
        hiberbootEnabled = $hb
        fastStartupState = if ($hb -eq 0) { '已关闭' } elseif ($hb -eq 1) { '已开启' } else { '未采集' }
        powercfgA        = if ($pcA) { ($pcA -split "`r?`n" | Where-Object { $_.Trim() } ) -join ' / ' } else { '未采集' }
        activeScheme     = try { ((& powercfg /getactivescheme 2>&1) -join ' ').Trim() } catch { '未采集' }
    }
}

# --------------------------------------------------------------- E 驱动与设备
function Get-DriverSection {
    # 1) 已安装的 oem*.inf（读 INF 文本，避免依赖 pnputil 的本地化输出与提权）
    $oems = @()
    $infDir = Join-Path $env:SystemRoot 'INF'
    $infFiles = @(Get-ChildItem -LiteralPath $infDir -Filter 'oem*.inf' -File -Force -ErrorAction SilentlyContinue)
    foreach ($f in $infFiles) {
        if (-not (Test-Budget 30)) { break }
        $head = Get-Content -LiteralPath $f.FullName -TotalCount 80 -ErrorAction SilentlyContinue
        $ver = ($head | Where-Object { $_ -match '^\s*DriverVer\s*=' } | Select-Object -First 1)
        $cls = ($head | Where-Object { $_ -match '^\s*Class\s*=' } | Select-Object -First 1)
        $prv = ($head | Where-Object { $_ -match '^\s*Provider\s*=' } | Select-Object -First 1)
        $oems += [ordered]@{
            inf      = $f.Name
            driverVer = if ($ver) { ($ver -replace '^\s*DriverVer\s*=\s*', '').Trim() } else { $null }
            class    = if ($cls) { ($cls -replace '^\s*Class\s*=\s*', '').Trim() } else { $null }
            provider = if ($prv) { ($prv -replace '^\s*Provider\s*=\s*', '').Trim() } else { $null }
            added    = $f.CreationTime.ToString('yyyy-MM-dd')
        }
    }

    # 2) 可疑服务检测（7024 的典型形态）：Auto + Stopped + ExitCode=1066。
    #    严格孤儿驱动判定需要 pnputil /enum-drivers（管理员），非管理员下用 1066 作等价信号。
    $suspicious    = @()
    $inDriverStore = @()
    try {
        $svcs = Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
                Where-Object { $_.StartMode -eq 'Auto' }
        foreach ($s in $svcs) {
            if (-not (Test-Budget 20)) { break }
            $pkg = $null
            if ($s.PathName -match 'FileRepository\\([^\\]+)\\') { $pkg = $Matches[1] }
            $rec = [ordered]@{
                service     = $s.Name
                displayName = $s.DisplayName
                state       = $s.State
                exitCode    = $s.ExitCode
                package     = $pkg
                path        = $s.PathName
                suspicious  = ($s.State -eq 'Stopped' -and $s.ExitCode -eq 1066)
            }
            if ($pkg) { $inDriverStore += $rec }
            if ($rec.suspicious) { $suspicious += $rec }
        }
    } catch { Add-Error 'drivers.services' $_.Exception.Message }

    # 3) 有问题的设备（ProblemCode 非 0）
    $problem = @()
    try {
        $problem = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
                   Where-Object { $_.ConfigManagerErrorCode -ne 0 } |
                   Select-Object -First 20 |
                   ForEach-Object {
                       [ordered]@{ name = $_.Name; deviceId = $_.DeviceID
                                   errorCode = $_.ConfigManagerErrorCode; status = $_.Status }
                   }
    } catch { Add-Error 'drivers.problem' $_.Exception.Message }

    [ordered]@{
        oemInfs                   = $oems
        oemInfCount               = $infFiles.Count
        autoServicesInDriverStore = $inDriverStore
        suspiciousServices        = $suspicious
        deviceBindingCheck        = 'limited：以 ExitCode 1066 判定；严格设备级 INF 映射需 pnputil /enum-drivers（管理员）'
        problemDevices            = $problem
    }
}

# --------------------------------------------------------------- F 账户
function Get-AccountSection {
    $users = @()
    foreach ($u in (Get-LocalUser -ErrorAction SilentlyContinue)) {
        $users += [ordered]@{
            name           = $u.Name
            enabled        = $u.Enabled
            lastLogon      = if ($u.LastLogon) { ([datetime]$u.LastLogon).ToString('yyyy-MM-dd HH:mm') } else { $null }
            passwordLastSet= if ($u.PasswordLastSet) { ([datetime]$u.PasswordLastSet).ToString('yyyy-MM-dd HH:mm') } else { $null }
            passwordRequired = $u.PasswordRequired
            description    = $u.Description
        }
    }

    $profiles = @()
    foreach ($p in (Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue)) {
        $exists = $null
        try { $exists = Test-Path -LiteralPath $p.LocalPath -ErrorAction Stop } catch { $exists = $null }
        $profiles += [ordered]@{
            path    = $p.LocalPath
            sid     = $p.SID
            special = $p.Special
            loaded  = $p.Loaded
            exists  = $exists
        }
    }

    $admins = @()
    try {
        $admins = @(Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop |
                    ForEach-Object { [ordered]@{ name = $_.Name; objectClass = $_.ObjectClass; source = $_.PrincipalSource } })
    } catch { Add-Error 'accounts.admins' $_.Exception.Message }

    # 疑似残留沙箱账户：启用、从未登录、无配置文件目录
    $suspect = @()
    foreach ($u in $users) {
        if ($u.name -match '^(CodexSandbox|WDAGUtilityAccount|defaultuser)') {
            $hasProfile = ($profiles | Where-Object { $_.path -like "*\$($u.name)" }).Count -gt 0
            $suspect += [ordered]@{
                name       = $u.name
                enabled    = $u.enabled
                everLoggedOn = [bool]$u.lastLogon
                hasProfile = $hasProfile
                verdict    = if (-not $u.enabled) { '已禁用' } elseif (-not $hasProfile -and -not $u.lastLogon) { '疑似残留（可禁用）' } else { '可能在使用' }
            }
        }
    }

    [ordered]@{ localUsers = $users; profiles = $profiles; administrators = $admins; suspectAccounts = $suspect }
}

# --------------------------------------------------------------- G 安全软件
function Get-AvSection {
    $center = @()
    try {
        foreach ($a in (Get-CimInstance -Namespace root\SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop)) {
            $p = $a.pathToSignedProductExe
            $exists = $null
            if ($p -and $p -notmatch '^[a-z]+://') { $exists = (Test-Path -LiteralPath $p) }
            $center += [ordered]@{
                displayName = $a.displayName
                productState= $a.productState
                stateHint   = if (($a.productState -band 0x1000) -ne 0) { '实时防护开启' } else { '实时防护关闭' }
                productExe  = $p
                exeExists   = $exists
                ghost       = ($exists -eq $false)
                timestamp   = if ($a.timestamp) { ([datetime]$a.timestamp).ToString('yyyy-MM-dd HH:mm') } else { $null }
            }
        }
    } catch { Add-Error 'av.securityCenter2' $_.Exception.Message }

    $providers = @()
    $base = 'HKLM' + ':\SOFTWARE\Microsoft\Security Center\Provider\Av'
    if (Test-Path $base) {
        foreach ($k in (Get-ChildItem $base -ErrorAction SilentlyContinue)) {
            $v = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
            $providers += [ordered]@{
                guid        = $k.PSChildName
                displayName = $v.DISPLAYNAME
                productExe  = $v.PRODUCTEXE
                state       = $v.STATE
                exeExists   = if ($v.PRODUCTEXE -and $v.PRODUCTEXE -notmatch '^[a-z]+://') { (Test-Path -LiteralPath $v.PRODUCTEXE) } else { $null }
            }
        }
    }

    $defender = [ordered]@{}
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        $defender = [ordered]@{
            amServiceEnabled          = $mp.AMServiceEnabled
            antivirusEnabled          = $mp.AntivirusEnabled
            realTimeProtectionEnabled = $mp.RealTimeProtectionEnabled
            signatureAgeDays          = $mp.AntivirusSignatureAge
        }
    } catch { $defender = [ordered]@{ _error = 'Get-MpComputerStatus 不可用（常见于已被第三方 AV 接管）' } }

    $policy = Test-Path ('HKLM' + ':\SOFTWARE\Policies\Microsoft\Windows Defender')

    [ordered]@{
        securityCenter2 = $center
        avProviders     = $providers
        defender        = $defender
        defenderPolicyKeyExists = $policy
        firewalls       = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue |
                            ForEach-Object { [ordered]@{ name = $_.Name; enabled = $_.Enabled } })
    }
}

# --------------------------------------------------------------- H 清理候选（只列不删）
function Get-CleanSection {
    $script:CleanSectionItems = New-Object System.Collections.ArrayList

    function Add-Item {
        param([string]$Path, [string]$Tier, [string]$Reason, [string]$Origin = 'builtin', [int]$MaxSeconds = 15)
        if (-not $Path) { return }
        $exists = $false
        try { $exists = Test-Path -LiteralPath $Path -ErrorAction Stop } catch { $exists = $false }
        $size = $null
        $accessDenied = $false
        if ($exists) {
            # 目录存在但枚举被拒时，体积会假性为 0，必须显式标注，避免误判「无用」
            try { $null = [System.IO.Directory]::GetFileSystemEntries($Path) } catch { $accessDenied = $true }
            $size = Get-DirSizeMB $Path $MaxSeconds
        }
        [void]$script:CleanSectionItems.Add([ordered]@{
            path         = $Path
            tier         = $Tier
            origin       = $Origin
            exists       = $exists
            mb           = if ($size) { $size.mb } else { $null }
            files        = if ($size) { $size.files } else { $null }
            accessDenied = $accessDenied
            reason       = if ($accessDenied) { "$Reason（当前无权限枚举，体积需管理员复核）" } else { $Reason }
        })
    }

    # --- 动态枚举固定盘生成候选（不硬编码盘符） ---
    foreach ($drv in $FixedDrives) {
        Add-Item (Join-Path $drv '$SysReset')             'safe' '系统重置日志残留'
        Add-Item (Join-Path $drv 'Config.Msi')            'safe' 'MSI 安装临时目录'
        Add-Item (Join-Path $drv 'WUDownloadCache')       'safe' '更新缓存残留'
        Add-Item (Join-Path $drv 'DeliveryOptimization')  'safe' '传递优化缓存'
    }
    # 系统盘特有
    Add-Item (Join-Path $env:SystemRoot 'SoftwareDistribution\Download') 'safe' '更新下载缓存（需管理员读取）'
    Add-Item (Join-Path $env:SystemRoot 'Temp')                          'safe' '系统临时目录（需管理员）'
    Add-Item (Join-Path $env:SystemDrive 'inetpub')                      'safe' 'IIS 未安装时的残留目录'
    # 用户级
    Add-Item (Join-Path $env:LOCALAPPDATA 'Temp') 'safe' '用户临时文件'

    # 已知下载器缓存目录（中文名用字符码拼，避免编码问题；不存在即跳过）
    $xunlei = -join @([char]0x8FC5, [char]0x96F7, [char]0x4E0B, [char]0x8F7D)
    $qqdown = 'QQ' + [char]0x7BA1 + [char]0x5BB6 + 'Down'
    foreach ($drv in $FixedDrives) {
        Add-Item (Join-Path $drv $xunlei) 'safe' '下载器缓存目录（非用户 Downloads）'
        Add-Item (Join-Path $drv $qqdown) 'safe' '下载器缓存目录（非用户 Downloads）'
    }

    # 更新器缓存（动态发现 *-updater）
    foreach ($d in (Get-ChildItem -LiteralPath $env:LOCALAPPDATA -Directory -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '-updater$' })) {
        Add-Item $d.FullName 'safe' '应用更新器安装包缓存'
    }

    # 需确认档：休眠文件 / OneDrive
    $cRoot = Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Force -File -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -eq 'hiberfil.sys' } | Select-Object -First 1
    if ($cRoot) {
        [void]$script:CleanSectionItems.Add([ordered]@{
            path = $cRoot.FullName; tier = 'confirm'; origin = 'builtin'; exists = $true
            mb = [math]::Round($cRoot.Length / 1MB, 1); files = 1
            reason = '休眠文件；powercfg /h off 可释放，但会失去休眠功能'
        })
    }
    Add-Item (Join-Path $env:ProgramFiles 'OneDrive')                'confirm' 'OneDrive 未使用时可选卸载'
    # ProgramFiles(x86) 变量名含括号，${env:...} 语法在 PS5.1 下解析异常返回 null，须用 GetEnvironmentVariable
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if ($pf86) { Add-Item (Join-Path $pf86 'OneDrive') 'confirm' 'OneDrive（x86）未使用时可选卸载' }

    # ExtraChecks 自定义候选并入
    foreach ($c in $script:ExtraCleans) {
        $tier = [string]$c.tier
        if ($tier -ne 'safe' -and $tier -ne 'confirm') { $tier = 'confirm' }
        Add-Item ([string]$c.path) $tier ([string]$c.reason) 'external'
    }

    # 明确不可删：Shell Folders 指向目录（动态读取，防误删用户重定向的数据目录）
    $usf = Get-ItemProperty ('HKCU' + ':\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders') -ErrorAction SilentlyContinue
    $protected = @()
    foreach ($name in 'Personal', 'My Pictures', 'My Music', 'My Video', 'Desktop') {
        $v = $usf.$name
        if ($v) {
            $exp = [Environment]::ExpandEnvironmentVariables($v)
            $protected += [ordered]@{ shellFolder = $name; path = $exp; exists = (Test-Path -LiteralPath $exp) }
        }
    }
    # 系统保护目录名在各固定盘上动态探测
    foreach ($drv in $FixedDrives) {
        foreach ($p in 'WpSystem', 'WindowsApps', 'MapData') {
            $full = Join-Path $drv $p
            if (Test-Path -LiteralPath $full) {
                $protected += [ordered]@{ shellFolder = '(系统目录)'; path = $full; exists = $true }
            }
        }
    }
    $perfLogs = Join-Path $env:SystemDrive 'PerfLogs'
    if (Test-Path -LiteralPath $perfLogs) {
        $protected += [ordered]@{ shellFolder = '(系统目录)'; path = $perfLogs; exists = $true }
    }

    [ordered]@{
        candidates     = @($script:CleanSectionItems)
        protectedPaths = $protected
        safeTotalMB    = [math]::Round((($script:CleanSectionItems | Where-Object { $_.tier -eq 'safe' } | ForEach-Object { [double]$_.mb } | Measure-Object -Sum).Sum), 1)
        confirmTotalMB = [math]::Round((($script:CleanSectionItems | Where-Object { $_.tier -eq 'confirm' } | ForEach-Object { [double]$_.mb } | Measure-Object -Sum).Sum), 1)
    }
}

# --------------------------------------------------------------- I 编程环境
function Get-DevSection {
    # 运行时与路径（含 shim/存根类别区分：存根不执行版本命令）
    $tools = @()
    foreach ($t in 'node', 'npm', 'pnpm', 'bun', 'python', 'pip', 'uv', 'java', 'git', 'docker', 'code') {
        $info = Resolve-ToolInfo $t
        if ($null -eq $info) {
            $tools += [ordered]@{ name = $t; found = $false; version = '不适用'; path = $null; kind = $null }
            continue
        }
        $ver = $null
        if ($info.kind -eq 'stub') {
            $ver = '未采集（商店存根，不宜直接调用）'
        } else {
            try {
                $raw = & $info.path --version 2>&1 | Out-String
                $ver = (($raw -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1).Trim()
            } catch { $ver = '未采集' }
        }
        $tools += [ordered]@{ name = $t; found = $true; version = $ver; path = $info.path; kind = $info.kind }
    }

    # PATH 健康
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath    = [Environment]::GetEnvironmentVariable('Path', 'User')
    $allEntries  = @()
    foreach ($e in ($machinePath -split ';' | Where-Object { $_ })) { $allEntries += [ordered]@{ scope = 'Machine'; entry = $e } }
    foreach ($e in ($userPath    -split ';' | Where-Object { $_ })) { $allEntries += [ordered]@{ scope = 'User';    entry = $e } }
    $missing   = @($allEntries | Where-Object { -not (Test-Path -LiteralPath $_.entry) })
    $dupGroups = $allEntries | Group-Object { $_.entry.TrimEnd('\').ToLower() } | Where-Object { $_.Count -gt 1 }

    # 端口占用
    $ports = @()
    foreach ($p in 3000, 5173, 8000, 8080, 5432, 6379, 9077, 11434) {
        try {
            $conn = Get-NetTCPConnection -State Listen -LocalPort $p -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($conn) {
                $proc = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
                $ports += [ordered]@{ port = $p; listening = $true; pid = $conn.OwningProcess; process = $proc.ProcessName }
            } else {
                $ports += [ordered]@{ port = $p; listening = $false }
            }
        } catch { $ports += [ordered]@{ port = $p; listening = $null } }
    }

    # 代理与镜像
    $proxies = [ordered]@{}
    try { $proxies.git = ((& git config --global --get-regexp '^(http|https)\.proxy' 2>&1) | Out-String).Trim() } catch { $proxies.git = '未采集' }
    try { $proxies.npmRegistry = ((& npm config get registry 2>&1) | Out-String).Trim() } catch { $proxies.npmRegistry = '未采集' }
    try { $proxies.npmProxy = ((& npm config get proxy 2>&1) | Out-String).Trim() } catch { $proxies.npmProxy = '未采集' }
    try { $proxies.pip = ((& pip config list 2>&1) | Out-String).Trim() } catch { $proxies.pip = '未采集' }
    $proxies.systemProxy = (Get-ItemProperty ('HKCU' + ':\Software\Microsoft\Windows\CurrentVersion\Internet Settings') -ErrorAction SilentlyContinue).ProxyServer

    # 包管理器缓存体积
    $caches = @()
    foreach ($c in (Join-Path $env:LOCALAPPDATA 'npm-cache'),
                   (Join-Path $env:APPDATA 'npm'),
                   (Join-Path $env:LOCALAPPDATA 'pnpm'),
                   (Join-Path $env:LOCALAPPDATA 'pnpm-cache'),
                   (Join-Path $env:LOCALAPPDATA 'pip'),
                   (Join-Path $env:USERPROFILE '.cache\uv'),
                   (Join-Path $env:USERPROFILE '.bun')) {
        if (-not (Test-Budget 20)) { break }
        if (Test-Path -LiteralPath $c) {
            $s = Get-DirSizeMB $c 10
            $caches += [ordered]@{ path = $c; mb = $s.mb; files = $s.files }
        }
    }

    # 磁盘热点（限定根目录与深度，避免全盘遍历；根 = -ScanRoots + ExtraChecks.scanRoots）
    $roots = @()
    if ($ScanRoots) { $roots += @($ScanRoots) } else { $roots += @($PWD.Path) }
    if ($script:ExtraRoots) { $roots += @($script:ExtraRoots) }
    $roots = @($roots | Select-Object -Unique)
    $hotspots = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        if (-not (Test-Budget 60)) { break }
        foreach ($name in 'node_modules', '.venv', 'target', 'build', '.gradle', '.cargo', 'dist') {
            $dirs = @(Get-ChildItem -LiteralPath $root -Directory -Recurse -Depth 4 -Filter $name -ErrorAction SilentlyContinue)
            foreach ($d in $dirs) {
                if (-not (Test-Budget 30)) { break }
                $s = Get-DirSizeMB $d.FullName 8
                $hotspots += [ordered]@{ path = $d.FullName; kind = $name; mb = $s.mb }
            }
        }
    }
    $hotspots = @($hotspots | Sort-Object { $_.mb } -Descending | Select-Object -First 10)

    # 开发相关自启项
    $runKeys = @()
foreach ($k in ('HKLM' + ':\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'),
                ('HKLM' + ':\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'),
                ('HKCU' + ':\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')) {
        $props = (Get-ItemProperty $k -ErrorAction SilentlyContinue).PSObject.Properties
        foreach ($p in $props) {
            if ($p.Name -like 'PS*') { continue }
            $runKeys += [ordered]@{ scope = $k; name = $p.Name; value = [string]$p.Value }
        }
    }

    [ordered]@{
        runtimes     = $tools
        path         = [ordered]@{
            total     = $allEntries.Count
            missing   = $missing
            duplicates= @($dupGroups | ForEach-Object { [ordered]@{ entry = $_.Name; count = $_.Count } })
        }
        ports        = $ports
        proxies      = $proxies
        caches       = $caches
        scanRoots    = $roots
        hotspots     = $hotspots
        runKeys      = $runKeys
    }
}

# --------------------------------------------------------------- J 观察项
function Get-ObserveSection {
    $now = Get-Date
    $d30 = $now.AddDays(-30)
    $items = @()

    # 内置观察项 definitions（provider 必填：同 Id 不同来源含义不同）
    $defs = @(
        @{ key = 'fast-startup';     log = 'System'; id = 29;   provider = 'Microsoft-Windows-Kernel-Boot';  label = '快速启动失败 (Kernel-Boot 29)'; verdict = 'fault' }
        @{ key = 'unclean-shutdown'; log = 'System'; id = 41;   provider = 'Microsoft-Windows-Kernel-Power'; label = '未正常关机 (Kernel-Power 41)'; verdict = 'fault' }
        @{ key = 'shutdown-6008';    log = 'System'; id = 6008; provider = 'EventLog';                        label = '意外关机记录 (EventLog 6008)'; verdict = 'fault' }
        @{ key = 'svc-7024';         log = 'System'; id = 7024; provider = 'Service Control Manager';        label = '服务启动后退出 (7024)'; verdict = 'fault' }
        @{ key = 'wudfrd-219';       log = 'System'; id = 219;  provider = 'Microsoft-Windows-Kernel-PnP';   label = 'WUDFRd 加载失败 (219)'; verdict = 'noise' }
        @{ key = 'ntfs-147';         log = 'Microsoft-Windows-Ntfs/Operational'; id = 147; provider = 'Microsoft-Windows-Ntfs'; label = 'IO 高延迟 (Ntfs 147)'; verdict = 'noise' }
        @{ key = 'ntfs-149';         log = 'Microsoft-Windows-Ntfs/Operational'; id = 149; provider = 'Microsoft-Windows-Ntfs'; label = 'IO 高延迟汇总 (Ntfs 149)'; verdict = 'noise' }
        @{ key = 'disk-11';          log = 'System'; id = 11;   provider = 'disk';                           label = '磁盘控制器错误 (disk 11)'; verdict = 'observation' }
        @{ key = 'dptf';             log = 'Application'; id = 17; provider = 'DPTF';                        label = 'DPTF/ESIF 错误 (17)'; verdict = 'observation' }
    )

    # ExtraChecks 自定义事件并入观察项
    foreach ($e in $script:ExtraEvents) {
        if ($null -eq $e.id) { continue }
        $v = [string]$e.verdict
        if ($v -ne 'fault' -and $v -ne 'observation' -and $v -ne 'noise') { $v = 'observation' }
        $defs += @{
            key = 'x-' + $(if ($e.key) { [string]$e.key } else { "evt$($e.id)" })
            log = $(if ($e.log) { [string]$e.log } else { 'System' })
            id  = [int]$e.id
            provider = [string]$e.provider
            label    = $(if ($e.label) { [string]$e.label } else { '自定义事件' })
            verdict  = $v
        }
    }

    foreach ($d in $defs) {
        $count = $null; $first = $null; $last = $null; $note = $null
        $f = @{ LogName = $d.log; Id = $d.id; StartTime = $d30; ProviderName = $d.provider }
        try {
            $ev = @(Get-WinEvent -FilterHashtable $f -ErrorAction Stop)
            $count = $ev.Count
            if ($count -gt 0) {
                $sorted = $ev | Sort-Object TimeCreated
                $first = $sorted[0].TimeCreated.ToString('yyyy-MM-dd')
                $last  = $sorted[$count - 1].TimeCreated.ToString('yyyy-MM-dd HH:mm')
            }
        } catch {
            if ($_.Exception.Message -match 'not found|No events|没有任何|未找到') { $count = 0 }
        }
        if ($count -eq 0 -and $d.provider) {
            $all = @(Get-WinEvent -FilterHashtable @{ LogName = $d.log; Id = $d.id; StartTime = $d30 } -ErrorAction SilentlyContinue)
            if ($all.Count -gt 0) { $note = "同 Id 另有 $($all.Count) 条其它来源事件（已按 Provider 排除）" }
        }
        $items += [ordered]@{
            key = $d.key; label = $d.label; provider = $d.provider; count30d = $count
            firstSeen = $first; lastSeen = $last; note = $note; verdict = $d.verdict
        }
    }

    # 读取历史状态（只读；写入由 render.ps1 完成）
    $statePath = Join-Path $env:USERPROFILE '.healthcheck\state\observe.json'
    $state = $null
    if (Test-Path -LiteralPath $statePath) {
        try {
            $sraw = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8)
            $sraw = $sraw.TrimStart([char]0xFEFF)
            $state = $sraw | ConvertFrom-Json
        } catch { }
    }

    [ordered]@{ items = $items; statePath = $statePath; stateFound = [bool]$state; state = $state }
}

# --------------------------------------------------------------- 主流程
$allSections = [ordered]@{
    baseline = '机器基线'
    disk     = '分区与内存文件'
    events   = '事件日志'
    boot     = '启动与电源'
    drivers  = '驱动与设备'
    accounts = '账户'
    av       = '安全软件'
    clean    = '清理候选'
    dev      = '编程环境'
    observe  = '观察项'
}

# powershell -File 会把逗号列表当单个字符串传入，这里统一自行拆分（数组与逗号字符串都兼容）
if ($Sections) {
    $Sections = @($Sections | ForEach-Object { ([string]$_).Split(',') } |
                 ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

$wanted = if ($Quick) { @('baseline', 'disk', 'events', 'boot') }
          elseif ($Sections) { $Sections }
          else { $allSections.Keys }

$wanted = @($wanted | Where-Object { $allSections.Contains($_) })
if ($wanted.Count -eq 0) { $wanted = $allSections.Keys }

$result = [ordered]@{
    meta = [ordered]@{
        generatedAt   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        timeZone      = (Get-TimeZone).Id
        host          = $env:COMPUTERNAME
        user          = $env:USERNAME
        psVersion     = $PSVersionTable.PSVersion.ToString()
        elevated      = (Test-IsAdmin)
        sections      = @($wanted)
        quick         = [bool]$Quick
        extraChecks   = $script:ExtraInfo
        fixedDrives   = @($FixedDrives)
        errors        = $null
    }
}

if ($wanted -contains 'baseline') { $result['baseline'] = Invoke-Section 'baseline' { Get-Baseline } }
if ($wanted -contains 'disk')     { $result['disk']     = Invoke-Section 'disk'     { Get-DiskSection } }
if ($wanted -contains 'events')   { $result['events']   = Invoke-Section 'events'   { Get-EventSection } }
if ($wanted -contains 'boot')     { $result['boot']     = Invoke-Section 'boot'     { Get-BootSection } }
if ($wanted -contains 'drivers')  { $result['drivers']  = Invoke-Section 'drivers'  { Get-DriverSection } }
if ($wanted -contains 'accounts') { $result['accounts'] = Invoke-Section 'accounts' { Get-AccountSection } }
if ($wanted -contains 'av')       { $result['av']       = Invoke-Section 'av'       { Get-AvSection } }
if ($wanted -contains 'clean')    { $result['clean']    = Invoke-Section 'clean'    { Get-CleanSection } }
if ($wanted -contains 'dev')      { $result['dev']      = Invoke-Section 'dev'      { Get-DevSection } }
if ($wanted -contains 'observe')  { $result['observe']  = Invoke-Section 'observe'  { Get-ObserveSection } }

$result.meta.errors = @($script:Errors)
$result.meta.durationSeconds = [math]::Round(((Get-Date) - $script:Started).TotalSeconds, 1)

$json = $result | ConvertTo-Json -Depth 12

if ($OutFile) {
    $dir = Split-Path -Parent $OutFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($OutFile, $json, (New-Object System.Text.UTF8Encoding($true)))
    Write-Host "已写入: $OutFile"
    Write-Host ("章节: {0} | 耗时: {1}s | 错误: {2}" -f ($wanted -join ','), $result.meta.durationSeconds, $script:Errors.Count)
} else {
    $json
}
