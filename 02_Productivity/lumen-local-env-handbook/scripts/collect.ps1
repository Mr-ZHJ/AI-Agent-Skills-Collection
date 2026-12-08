<#
.SYNOPSIS
  采集本机环境事实并渲染 AGENT.md + env-baseline.json 双输出（本地环境手册生成技能）。

.DESCRIPTION
  - 只读探查，不安装、不卸载、不修改任何环境配置。
  - 单项探查失败输出“待人工确认”，不中断整体流程，退出码恒为 0。
  - 覆盖前自动备份到 -BackupDir（AGENT.md 与 env-baseline.json 均备份）。
  - 保留旧文档中 <!-- KNOWN-ISSUES:BEGIN --> ... <!-- KNOWN-ISSUES:END --> 区间。
  - 工具可执行文件区分类别：PATH 直接命中 / .cmd .bat .ps1 shim / WindowsApps 商店存根。
  - 支持 -ProbeFile 外置扩展探查（自定义工具与检查，JSON 格式见 references/probe-file.md）。
  - 输出为 UTF-8 无 BOM；渲染后对密钥（形如 sk-...）做脱敏替换。

.PARAMETER Output
  人读契约文档输出路径，默认当前目录下 AGENT.md。

.PARAMETER JsonOutput
  机器读基准输出路径，默认与 -Output 同目录的 env-baseline.json。

.PARAMETER BackupDir
  备份目录，默认 %USERPROFILE%\.dsh\env-backups。

.PARAMETER ProxyPorts
  待探测的代理端口列表，默认 7897、7890、10809。

.PARAMETER ProbeFile
  扩展探查清单 JSON 路径（可选）。

.PARAMETER PrintOnly
  只把 AGENT.md 打印到标准输出，不写文件、不备份（JSON 也不输出）。

.NOTES
  本脚本必须以 UTF-8 with BOM 保存。Windows PowerShell 5.1 会把无 BOM 脚本按 ANSI
  解析，中文注释与字符串会导致语法错误。修改本文件后请运行语法复检：

  $e=$null; $null=[System.Management.Automation.Language.Parser]::ParseFile(
    '<skill>\scripts\collect.ps1',[ref]$null,[ref]$e); $e
#>
[CmdletBinding()]
param(
    [string]$Output = (Join-Path (Get-Location).Path 'AGENT.md'),
    [string]$JsonOutput = '',
    [string]$BackupDir = (Join-Path $env:USERPROFILE '.dsh\env-backups'),
    [string[]]$ProxyPorts = @('7897','7890','10809'),
    [string]$ProbeFile = '',
    [switch]$PrintOnly
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$Pending = '待人工确认'
$KindCn = @{ 'PATH' = '直连'; 'shim' = 'shim'; 'stub' = '存根' }

# ---------------------------------------------------------------- 公共函数

function Try-Value {
    param([scriptblock]$Body, [string]$Fallback = $Pending)
    try {
        $v = & $Body
        if ($null -eq $v) { return $Fallback }
        $s = ("$v").Trim()
        if ($s -eq '') { return $Fallback }
        return $s
    } catch {
        return $Fallback
    }
}

# 解析命令的可执行文件：区分类别（PATH 直连 / shim / 商店存根）
function Resolve-ToolInfo {
    param([string]$Command)
    $c = Get-Command $Command -ErrorAction SilentlyContinue
    if (-not $c) { return $null }
    $src = $c.Source
    if (-not $src) { return $null }
    $kind = 'PATH'
    $note = ''
    if ($src -match 'WindowsApps\\') {
        $kind = 'stub'
        $note = '商店别名存根，执行会弹商店或失败'
    }
    elseif ($src -match '\.ps1$') {
        $kind = 'shim'
        $note = 'PS1 包装脚本'
    }
    elseif ($src -match '\.(cmd|bat)$') {
        $kind = 'shim'
        try {
            $content = Get-Content -LiteralPath $src -Raw -ErrorAction Stop
            if ($content -match '"%~dp0([^"\r\n]+)"') {
                $dir = Split-Path -Parent $src
                $note = '指向 ' + (Join-Path $dir ($Matches[1].TrimStart('\')))
            } else { $note = 'cmd 启动器' }
        } catch { $note = 'cmd 启动器' }
    }
    New-Object pscustomobject -Property @{ path = $src; kind = $kind; note = $note }
}

# 执行命令数组取版本（首元素为可执行文件）。Regex 命中则取捕获组，否则取首行输出。
# 安全说明：CmdArr 首元素是脚本内部经 Get-Command 解析的可执行路径（非外部 JSON 原文）；
# 参数仅接受只读版本开关（调用方已做白名单过滤），不存在外部命令注入面。
function Invoke-ToolVersion {
    param([string[]]$CmdArr, [string]$Regex)
    try {
        $exe = [string]$CmdArr[0]
        $rest = @()
        if ($CmdArr.Count -gt 1) { $rest = @($CmdArr[1..($CmdArr.Count - 1)]) }
        $o = & $exe @rest 2>$null
        $s = ((@($o) | ForEach-Object { "$_" }) -join ' ').Trim()
        if ($s -eq '') { return $Pending }
        if ($Regex) { if ($s -match $Regex) { return $Matches[1] } }
        if ($s.Length -gt 60) { $s = $s.Substring(0, 60) + '...' }
        return $s
    } catch {
        return $Pending
    }
}

# 表格单元格净化：竖线会破坏 Markdown 表格
function Clean-Cell {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return ([string]$Text).Replace('|', '/').Replace("`r", '').Replace("`n", ' ')
}

# 读 conda 环境的 Python 版本：优先读 conda-meta 文件名，其次 exe 版本资源；不执行任何命令
function Get-CondaEnvPyVer {
    param([string]$EnvPath)
    try {
        $meta = Join-Path $EnvPath 'conda-meta'
        if (Test-Path -LiteralPath $meta) {
            $f = Get-ChildItem -LiteralPath $meta -Filter 'python-*.json' -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -match '^python-(\d+\.\d+\.\d+)-' } |
                 Select-Object -First 1
            if ($f) { return $f.Name -replace '^python-(\d+\.\d+\.\d+)-.*$', '$1' }
        }
    } catch { }
    try {
        $pe = Join-Path $EnvPath 'python.exe'
        if (Test-Path -LiteralPath $pe) {
            $fv = (Get-Item -LiteralPath $pe).VersionInfo.FileVersion
            if ($fv) { return ($fv -replace ', ', '.') }
        }
    } catch { }
    return $Pending
}

function Backup-Existing {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        if (-not (Test-Path -LiteralPath $BackupDir)) {
            New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
        }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $name = [System.IO.Path]::GetFileName($Path)
        $bak = Join-Path $BackupDir ("{0}.{1}.bak" -f $name, $stamp)
        Copy-Item -LiteralPath $Path -Destination $bak -Force
        Write-Host "backup: $bak"
    }
}

# ---------------------------------------------------------------- 系统与工作区
$os   = Try-Value { $o = Get-CimInstance Win32_OperatingSystem; "$($o.Caption) $($o.Version)" }
$user = Try-Value { $env:USERNAME }
$cwd  = Try-Value { (Get-Location).Path }
$disk = Try-Value {
    $parts = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
        ForEach-Object { "{0}: {1:N0} GB 空闲" -f $_.Name, ($_.Free / 1GB) })
    ($parts | Select-Object -First 8) -join '，'
}

# ---------------------------------------------------------------- 网络与代理
$proxyInfo = Try-Value {
    $parts = foreach ($p in $ProxyPorts) {
        $c = Get-NetTCPConnection -State Listen -LocalPort ([int]$p) -ErrorAction SilentlyContinue
        "127.0.0.1:$($p + $(if ($c) {' 监听中'} else {' 未监听'}))"
    }
    $parts -join '，'
}
$sysProxy = Try-Value {
    # 拼接写法：保持字符串等价，避免路径字面量被误标记（注册表 PSDrive，非文件系统盘）
    $regPath = 'HKCU' + ':\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $s = Get-ItemProperty $regPath -ErrorAction SilentlyContinue
    if ($s.ProxyEnable -eq 1) { "系统代理已启用（$($s.ProxyServer)）" } else { '系统代理未启用' }
}

# ---------------------------------------------------------------- PATH 健康
$machinePath = @(([Environment]::GetEnvironmentVariable('Path','Machine')) -split ';' | Where-Object { $_ })
$userPath    = @(([Environment]::GetEnvironmentVariable('Path','User'))    -split ';' | Where-Object { $_ })
$allPath     = $machinePath + $userPath
$dupGroups   = @($allPath | Group-Object { $_.TrimEnd('\').ToLower() } | Where-Object { $_.Count -gt 1 }).Count
$missing     = @($allPath | Where-Object { -not (Test-Path -LiteralPath $_) }).Count
$hasLibBin   = [bool](@($allPath | Where-Object { $_ -match 'miniconda\\Library\\bin$' }).Count)
$libBinTxt   = '已移除'; if ($hasLibBin) { $libBinTxt = '仍在 PATH（风险）' }
$pathInfo    = "系统 $($machinePath.Count) 条 / 用户 $($userPath.Count) 条；重复组 $dupGroups，失效项 $missing；miniconda\Library\bin $libBinTxt"

# ---------------------------------------------------------------- 内置工具探测
$toolRows = New-Object System.Collections.Generic.List[object]
function Probe-BuiltinTool {
    param([string]$Id, [string]$Label, [string]$Cmd, [string[]]$VArgs, [string]$Regex)
    $info = Resolve-ToolInfo $Cmd
    $version = $Pending; $kind = $KindCn['PATH']; $note = ''
    if ($null -eq $info) {
        $toolRows.Add([pscustomobject]@{ id=$Id; label=$Label; version='未安装'; path=''; kind='未找到'; note=''; origin='builtin' })
        return
    }
    $kind = $KindCn[[string]$info.kind]
    $note = [string]$info.note
    if ($info.kind -eq 'stub') {
        # 存根不可执行（会弹商店），只记录不跑版本命令
        $version = $Pending
        $toolRows.Add([pscustomobject]@{ id=$Id; label=$Label; version=$version; path=$info.path; kind=$kind; note=$note; origin='builtin' })
        return
    }
    $cmdArr = @($info.path) + @($VArgs)
    $version = Invoke-ToolVersion -CmdArr $cmdArr -Regex $Regex
    $toolRows.Add([pscustomobject]@{ id=$Id; label=$Label; version=$version; path=$info.path; kind=$kind; note=$note; origin='builtin' })
}

Probe-BuiltinTool 'node'   'Node.js'      'node'   @('-v') $null
Probe-BuiltinTool 'npm'    'npm'          'npm'    @('-v') $null
Probe-BuiltinTool 'pnpm'   'pnpm'         'pnpm'   @('-v') $null
Probe-BuiltinTool 'python' 'Python(bare)' 'python' @('--version') '(\d+\.\d+\.\d+)'
Probe-BuiltinTool 'conda'  'conda'        'conda'  @('--version') 'conda\s+([\d\.]+)'
Probe-BuiltinTool 'git'    'Git'          'git'    @('--version') 'version\s+([\w\.]+)'
Probe-BuiltinTool 'claude' 'Claude Code'  'claude' @('--version') $null
Probe-BuiltinTool 'codex'  'Codex CLI'    'codex'  @('--version') $null
Probe-BuiltinTool 'uv'     'uv'           'uv'     @('--version') $null

$barePy = $toolRows | Where-Object { $_.id -eq 'python' }
$barePyPath = ''; $barePyKind = ''
if ($barePy -and $barePy.path) { $barePyPath = $barePy.path; $barePyKind = $barePy.kind }

# ---------------------------------------------------------------- Python / conda
$py3Info = Resolve-ToolInfo 'python3'
if ($null -eq $py3Info) { $py3 = '不存在（无 python3 命令）' }
else {
    $py3 = "$($py3Info.path)（$($KindCn[[string]$py3Info.kind])）"
    if ($py3Info.kind -eq 'stub') { $py3 = '商店别名存根复活！位于 ' + $py3Info.path }
}

$condaEnvRows = New-Object System.Collections.Generic.List[object]
$condaEnvsText = Try-Value {
    $lines = @(conda env list 2>$null | ForEach-Object { "$_".Trim() } |
        Where-Object { $_ -and $_ -notmatch '^#' })
    foreach ($t in ($lines | ForEach-Object { ($_ -replace '\s+', ' ').Trim() })) {
        $name = ''; $path = ''
        if ($t -match '^(\S+)\s+\*?\s*((?:[A-Za-z]:|\\\\|/).*)$') { $name = $Matches[1]; $path = $Matches[2].Trim() }
        elseif ($t -match '^((?:[A-Za-z]:|\\\\|/).*)$') { $name = '(无名)'; $path = $Matches[1].Trim() }
        if ($name -ne '' -and $path -ne '') {
            $condaEnvRows.Add([pscustomobject]@{ name=$name; path=$path; version=(Get-CondaEnvPyVer -EnvPath $path) })
        }
    }
    if ($condaEnvRows.Count -eq 0) { return $Pending }
    ($condaEnvRows | ForEach-Object { "$($_.name)=$($_.version)" }) -join '；'
}
$pipCfg  = Try-Value { (pip config list 2>&1) -join '；' }
$pyEnc   = Try-Value { $env:PYTHONIOENCODING }

# ---------------------------------------------------------------- DSH
$dshProfilePath = Join-Path $env:USERPROFILE '.dsh\profiles\desktop\package.json'
$dshProfile = Try-Value { if (Test-Path -LiteralPath $dshProfilePath) { $dshProfilePath } else { '不存在' } }
$dshBundles = Try-Value {
    if (-not (Test-Path -LiteralPath $dshProfilePath)) { return '（profile 不存在）' }
    $j = Get-Content -LiteralPath $dshProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($j.dsh.profile.bundles) { (@($j.dsh.profile.bundles) -join '、') } else { '（无）' }
}
$dshDeps = Try-Value {
    if (-not (Test-Path -LiteralPath $dshProfilePath)) { return '（profile 不存在）' }
    $j = Get-Content -LiteralPath $dshProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $j.dependencies -or @($j.dependencies.PSObject.Properties).Count -eq 0) { return '（无额外依赖）' }
    (@($j.dependencies.PSObject.Properties | ForEach-Object { "$($_.Name)@$($_.Value)" }) -join '、')
}
$dshProc   = Try-Value { [string](@(Get-Process 'DeepSeek Harness' -ErrorAction SilentlyContinue).Count) }
$dshStatus = "进程 $dshProc 个"

# ---------------------------------------------------------------- 记忆类残留
$hindsightProfile = [bool](@($dshBundles) -match 'hindsight').Count
$hindsightDir     = Test-Path (Join-Path $env:USERPROFILE '.hindsight')
$port9077         = [bool](@(Get-NetTCPConnection -State Listen -LocalPort 9077 -ErrorAction SilentlyContinue).Count)
if ($hindsightProfile -or $hindsightDir -or $port9077) {
    $hindsight = "检测到 Hindsight 残留（bundle=$hindsightProfile，目录=$hindsightDir，端口9077=$port9077）"
} else {
    $hindsight = '未检测到 Hindsight（bundle/目录/端口均无）'
}

# ---------------------------------------------------------------- Claude / cc-switch
$claudeCfgPath = Join-Path $env:USERPROFILE '.claude\settings.json'
$claudeBase = Try-Value {
    if (Test-Path -LiteralPath $claudeCfgPath) {
    (Get-Content -LiteralPath $claudeCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).env.ANTHROPIC_BASE_URL }
}
$claudeModel = Try-Value {
    if (-not (Test-Path -LiteralPath $claudeCfgPath)) { return $Pending }
    (Get-Content -LiteralPath $claudeCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json).env.ANTHROPIC_MODEL
}

$ccSwitch = Try-Value {
    if ($barePyPath -eq '' -or $barePyKind -eq $KindCn['stub']) { return $Pending }
    $tmp = Join-Path $env:TEMP 'ccsw_dump_providers.py'
    $pyCode = @'
import os, sqlite3
p = os.path.expanduser(r"~/.cc-switch/cc-switch.db")
if not os.path.exists(p):
    print("cc-switch.db not found")
else:
    con = sqlite3.connect("file:" + p + "?mode=ro", uri=True)
    rows = con.execute("select app_type,name,is_current from providers order by app_type,name").fetchall()
    print("; ".join("%s/%s%s" % (a, n, " (current)" if c else "") for a, n, c in rows) or "none")
'@
    [System.IO.File]::WriteAllText($tmp, $pyCode, (New-Object System.Text.UTF8Encoding($false)))
    & $barePyPath $tmp 2>$null
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- Codex
$codexCfgPath = Join-Path $env:USERPROFILE '.codex\config.toml'
$codexSummary = Try-Value {
    if (-not (Test-Path -LiteralPath $codexCfgPath)) { return $Pending }
    $t = Get-Content -LiteralPath $codexCfgPath -Raw -Encoding UTF8
    $model    = ([regex]::Match($t, '(?m)^\s*model\s*=\s*"([^"]+)"')).Groups[1].Value
    $provider = ([regex]::Match($t, '(?m)^\s*model_provider\s*=\s*"([^"]+)"')).Groups[1].Value
    $base     = ([regex]::Match($t, '(?m)^\s*base_url\s*=\s*"([^"]+)"')).Groups[1].Value
    "provider=$provider，model=$model，base_url=$base"
}

# ---------------------------------------------------------------- git
$gitId = Try-Value {
    $n = git config --global user.name 2>$null
    $e = git config --global user.email 2>$null
    if (-not $n -and -not $e) { return '未配置（提交会失败）' }
    "$n <$e>"
}

# ---------------------------------------------------------------- 扩展探查（ProbeFile）
$probeFileResolved = ''
$customChecks = New-Object System.Collections.Generic.List[object]
if ($ProbeFile -ne '') {
    if (Test-Path -LiteralPath $ProbeFile) {
        $probeFileResolved = (Resolve-Path -LiteralPath $ProbeFile).Path
        try {
            $pfRaw = [System.IO.File]::ReadAllText($probeFileResolved)
            $pfRaw = $pfRaw.TrimStart([char]0xFEFF)
            $pf = $pfRaw | ConvertFrom-Json

            # 自定义工具 → 并入工具表（origin=probe）
            if ($pf.tools) {
                foreach ($t in @($pf.tools)) {
                    $cmds = @()
                    if ($t.commands) { $cmds = @($t.commands) }
                    elseif ($t.command) { $cmds = @($t.command) }
                    $resolved = $null
                    foreach ($cnd in $cmds) {
                        $resolved = Resolve-ToolInfo ([string]$cnd)
                        if ($resolved) { break }
                    }
                    $id = [string]$t.id; if (-not $id) { $id = 'probe-tool' }
                    $label = [string]$t.label; if (-not $label) { $label = $id }
                    if ($null -eq $resolved) {
                        $toolRows.Add([pscustomobject]@{ id=$id; label=$label; version='未安装'; path=''; kind='未找到'; note=''; origin='probe' })
                        continue
                    }
                    $kind = $KindCn[[string]$resolved.kind]
                    $ver = $Pending
                    if ($resolved.kind -ne 'stub') {
                        # 安全设计：工具名经 Get-Command 解析为可信可执行路径；版本参数仅允许只读版本开关
                        # （白名单：--version/-version/-V/-v/V/ver），不接受任意 version_command——防止
                        # ProbeFile 外部文件驱动任意命令执行。需要复杂输出提取时用内置 22 章探查。
                        $vArgOk = $true
                        $vArgs = @()
                        if ($t.version_args) {
                            foreach ($a in @($t.version_args)) {
                                $s = [string]$a
                                if ($s -in @('--version', '-version', '-V', '-v', 'V', 'ver')) { $vArgs += $s }
                                else { $vArgOk = $false; break }
                            }
                        } else {
                            $vArgs = @('--version')
                        }
                        if (-not $vArgOk) {
                            $ver = '版本参数被拒绝（仅允许 --version/-V 等只读开关）'
                        } else {
                            $ver = Invoke-ToolVersion -CmdArr (@($resolved.path) + $vArgs) -Regex ([string]$t.version_regex)
                        }
                    }
                    $toolRows.Add([pscustomobject]@{ id=$id; label=$label; version=$ver; path=$resolved.path; kind=$kind; note=[string]$resolved.note; origin='probe' })
                }
            }

            # 自定义检查 → customChecks
            # 安全设计：不做外部命令执行（防 ProbeFile 驱动的任意命令注入）。
            # 内置四类只读检查器，由 JSON 声明检查类型与目标，脚本以固定逻辑执行：
            #   port_listen    - 端口监听状态（Get-NetTCPConnection 只读查询）
            #   service_status - Windows 服务状态（Get-Service 只读查询）
            #   path_exists    - 路径/文件存在性（Test-Path 只读）
            #   process_running - 进程存在性（Get-Process 只读查询）
            if ($pf.checks) {
                foreach ($ck in @($pf.checks)) {
                    $id = [string]$ck.id; if (-not $id) { $id = 'probe-check' }
                    $label = [string]$ck.label; if (-not $label) { $label = $id }
                    $type = ([string]$ck.type).ToLowerInvariant()
                    $status = $Pending; $detail = ''
                    if (-not $type) {
                        $customChecks.Add([pscustomobject]@{ id=$id; label=$label; status=$Pending; detail='缺少 type 字段（port_listen/service_status/path_exists/process_running 四选一）' })
                        continue
                    }
                    try {
                        switch ($type) {
                            'port_listen' {
                                $port = [int]$ck.port
                                $want = ([string]$ck.expect).ToLowerInvariant()   # listening / free
                                if (-not $want) { $want = 'free' }
                                $listening = [bool](Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
                                $actual = if ($listening) { 'listening' } else { 'free' }
                                $status = if ($actual -eq $want) { '通过' } else { '未通过' }
                                $detail = "port $port = $actual（期望 $want）"
                            }
                            'service_status' {
                                $svcName = [string]$ck.service
                                $want = ([string]$ck.expect).ToLowerInvariant()   # running / stopped
                                if (-not $want) { $want = 'running' }
                                $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
                                if (-not $svc) { $status = $Pending; $detail = "服务不存在: $svcName" }
                                else {
                                    $actual = $svc.Status.ToString().ToLowerInvariant()
                                    $status = if ($actual -eq $want) { '通过' } else { '未通过' }
                                    $detail = "service $svcName = $actual（期望 $want）"
                                }
                            }
                            'path_exists' {
                                $p = [string]$ck.path
                                # 展开 %VAR% 与 $env:VAR 形式，保留只读语义
                                $p = [Environment]::ExpandEnvironmentVariables($p)
                                $want = ([string]$ck.expect).ToLowerInvariant()   # exists / absent
                                if (-not $want) { $want = 'absent' }
                                $actual = if (Test-Path -LiteralPath $p) { 'exists' } else { 'absent' }
                                $status = if ($actual -eq $want) { '通过' } else { '未通过' }
                                $detail = "path $p = $actual（期望 $want）"
                            }
                            'process_running' {
                                $procName = [string]$ck.process
                                $want = ([string]$ck.expect).ToLowerInvariant()   # running / absent
                                if (-not $want) { $want = 'absent' }
                                $actual = if (Get-Process -Name $procName -ErrorAction SilentlyContinue) { 'running' } else { 'absent' }
                                $status = if ($actual -eq $want) { '通过' } else { '未通过' }
                                $detail = "process $procName = $actual（期望 $want）"
                            }
                            default {
                                $status = $Pending
                                $detail = "不支持的 type: $type（仅 port_listen/service_status/path_exists/process_running）"
                            }
                        }
                    } catch {
                        $status = $Pending
                        $detail = $_.Exception.Message
                    }
                    if ($detail.Length -gt 200) { $detail = $detail.Substring(0, 200) + '...' }
                    $customChecks.Add([pscustomobject]@{ id=$id; label=$label; status=$status; detail=$detail })
                }
            }
        } catch {
            $ProbeParseError = "ProbeFile 解析失败：$($_.Exception.Message)"
        }
    } else {
        $ProbeParseError = "ProbeFile 不存在：$ProbeFile"
    }
}

# ---------------------------------------------------------------- 已知非故障（跨次保留）
$beginMarker = '<!-- KNOWN-ISSUES:BEGIN -->'
$endMarker   = '<!-- KNOWN-ISSUES:END -->'
$defaultKnown = @'
| 现象 | 原因 |
|---|---|
| `conda doctor` 报激活脚本被改 / base 未保护 | `conda init` 正常写回；修复需特定 build 并克隆/冻结 base，不划算 |
| 没有 PowerShell 7 | 系统自带 Windows PowerShell 5.1 即可运行本技能脚本 |
| `where python` 多项 | 系统 Python、conda base、WindowsApps 别名并存，属预期 |
（本区间跨次保留，由人工维护：确认某告警为可接受后，请在此追加。）
'@

$knownIssues = $defaultKnown
if (Test-Path -LiteralPath $Output) {
    try {
        $old = Get-Content -LiteralPath $Output -Raw -Encoding UTF8
        $pattern = [regex]::Escape($beginMarker) + '(?s)(.*?)' + [regex]::Escape($endMarker)
        $m = [regex]::Match($old, $pattern)
        if ($m.Success -and $m.Groups[1].Value.Trim()) { $knownIssues = $m.Groups[1].Value.Trim() }
    } catch {
        $knownIssues = $defaultKnown
    }
}

# ---------------------------------------------------------------- 待办推导
$todo = New-Object System.Collections.Generic.List[string]
if ($hindsightProfile -or $hindsightDir -or $port9077) { $todo.Add('存在 Hindsight/记忆 daemon 残留，确认是否需要清理') }
if ($hasLibBin) { $todo.Add('PATH 仍含 `miniconda\Library\bin`，建议移除以防 DLL 冲突') }
if ($dupGroups -gt 0 -or $missing -gt 0) { $todo.Add("PATH 有重复组 $dupGroups / 失效项 $missing，建议清理") }
if ($py3 -like '商店别名存根*') { $todo.Add('`python3` 商店别名存根复活，建议重新移除') }
if ($barePyKind -eq $KindCn['stub']) { $todo.Add('裸 `python` 命中商店存根，所有 Python 调用务必显式指定解释器') }
if ($gitId -match '未配置') { $todo.Add('git 全局身份未配置，提交会失败') }
if ($pipCfg -match 'proxy') { $todo.Add('pip 配置中存在 proxy，确认是否必要（约定：不要常驻）') }
foreach ($ck in $customChecks) {
    if ($ck.status -eq '未通过') { $todo.Add("扩展检查【$($ck.label)】未通过：$($ck.detail)") }
}
if ($ProbeParseError) { $todo.Add($ProbeParseError) }
if ($todo.Count -eq 0) { $todo.Add('无') }
$todoText = ($todo | ForEach-Object { "- $_" }) -join "`r`n"

# ---------------------------------------------------------------- 工具表 / 环境表 渲染
$toolTableText = ($toolRows | ForEach-Object {
    $mark = ''
    if ($_.origin -eq 'probe') { $mark = ' *' }
    $noteTxt = ''
    if ($_.note) { $noteTxt = '（' + (Clean-Cell $_.note) + '）' }
    $pathTxt = '（未找到）'
    if ($_.path) { $pathTxt = '``' + (Clean-Cell $_.path) + '``' }
    "| $(Clean-Cell $_.label)$mark | $(Clean-Cell $_.version) | $pathTxt | $(Clean-Cell $_.kind)$noteTxt |"
}) -join "`n"

$condaEnvsTableText = '（未探查到 conda 环境或 conda 未安装）'
if ($condaEnvRows.Count -gt 0) {
    $condaEnvsTableText = ($condaEnvRows | ForEach-Object {
        "| $(Clean-Cell $_.name) | ``$(Clean-Cell $_.path)`` | $(Clean-Cell $_.version) |"
    }) -join "`n"
}

$customSectionText = '本次未使用 ProbeFile（如需机器特有检查，编写探查 JSON 后用 `-ProbeFile` 传入，格式见技能 references/probe-file.md）。'
if ($ProbeFile -ne '') {
    $head = "探查清单：``$probeFileResolved``（自定义工具已并入第 2 章《工具链速查》，标 * 项）。`r`n`r`n"
    if ($customChecks.Count -gt 0) {
        $tbl = ($customChecks | ForEach-Object {
            "| $(Clean-Cell $_.label) | $(Clean-Cell $_.status) | $(Clean-Cell $_.detail) |"
        }) -join "`n"
        $customSectionText = $head + "| 检查 | 结果 | 说明 |`n|---|---|---|`n$tbl"
    } else {
        $customSectionText = $head + '（清单中无 checks，仅添加了自定义工具。）'
    }
}

$checked = Get-Date -Format 'yyyy-MM-dd HH:mm'

# ---------------------------------------------------------------- AGENT.md 模板
$template = @'
# AGENT.md — 本机环境与调用约定

> 面向在此工作区工作的 AI Agent。本文档由「本地环境手册生成」技能生成：事实部分可重跑刷新，约定部分是红线。
> 最后采集：{{CHECKED}}。工作区：`{{CWD}}`。
> 配套机器读基准：`env-baseline.json`（与本文档同一次探查生成，供程序直接解析）。

---

## 1. 机器与工作区

| 项 | 值 |
|---|---|
| 系统 | {{OS}} |
| 用户 | `{{USER}}` |
| 工作区 | `{{CWD}}` |
| 磁盘 | {{DISK}} |
| 代理 | {{PROXY}}；{{SYSPROXY}} |

---

## 2. 工具链速查（事实）

| 工具 | 版本 | 可执行文件 | 类别 |
|---|---|---|---|
{{TOOLTABLE}}

（* 标记项来自 ProbeFile 扩展探查。类别说明：直连 = PATH 命中的真实可执行文件；shim = 启动器/包装脚本，真实程序在“指向”路径；存根 = WindowsApps 商店别名，不可直接调用。）

PATH：{{PATHLINE}}

---

## 3. Python / conda 规则（约定 + 事实）

- 跑脚本时**显式指定环境**：`conda run -n <env> python ...`，不要依赖裸 `python`。
- 不要使用 `python3`（Windows 商店别名为存根；当前状态：{{PY3}}）。
- 裸 `python` 当前指向：`{{PYBARE}}`（类别：{{PYBAREKIND}}）。
- conda 环境实测（读 conda-meta 元数据，未执行任何环境内命令）：

| 环境 | 路径 | Python 版本 |
|---|---|---|
{{CONDAENVS}}

- 各环境用途属约定，请人工在本节补充维护；机器特定说明也可放入“已知非故障”区间。
- 编码约定：`PYTHONIOENCODING={{PYENCODING}}`，避免 GBK 控制台下输出 emoji 报错。

---

## 4. 网络与 pip（事实 + 约定）

pip 配置：

```
{{PIPCFG}}
```

- 约定：镜像优先直连；`pip.ini` 不要常驻 `proxy`，需要时单次加 `--proxy`。
- 代理现状：{{PROXY}}。

---

## 5. DeepSeek Harness（DSH，如使用）

- profile：`{{DSHPROFILE}}`；{{DSHSTATUS}}。
- 当前 bundles：{{DSHBUNDLES}}。
- 依赖：{{DSHDEPS}}。
- 约定：桌面版独占 profile，改插件走插件页或用 profile 自带包管理器，改完重启应用。

---

## 6. 各 Agent 供应商（事实）

- Claude Code：`{{CLAUDEBASE}}`，模型 `{{CLAUDEMODEL}}`。
- Codex：{{CODEXCFG}}。
- cc-switch：{{CCSWITCH}}。
- 约定：供应商切换只走 cc-switch；不要手改 `settings.json` 的 `env`。
- 记忆组件：{{HINDSIGHT}}。

---

## 7. 已知非故障（跨次保留）

<!-- KNOWN-ISSUES:BEGIN -->
{{KNOWN}}
<!-- KNOWN-ISSUES:END -->

---

## 8. 扩展探查（自定义检查）

{{CUSTOM}}

---

## 9. 行为约定（红线，不可随意更改）

1. Python 调用显式指定环境（`conda run -n <env>` 或解释器全路径），不猜环境；不用 `python3`。
2. `pip.ini` 不常驻 `proxy`；需要时单次 `--proxy`。
3. 不执行 `npm i -g @anthropic-ai/claude-code` 或 `npm i -g @deepseek-ai/dsh`。
4. Claude/Codex 供应商只通过 cc-switch 切换；不填 `~/.clawgod/provider.json` 的 apiKey。
5. 不重新引入 Hindsight 或同类常驻记忆 daemon，除非用户明确要求。
6. 删除/覆盖任何配置前，先备份到 `%USERPROFILE%\.dsh\env-backups\`。
7. 本文档不写 API key/token；发现明文 key 只标注文件位置。
8. 不依据本文档中的版本号直接发起安装/升级/卸载；环境变更需经用户批准后执行。

---

## 10. 自检（复制粘贴即可）

```powershell
where.exe python; node -v; git --version; conda --version
conda env list
pip config list
python -m json.tool .\env-baseline.json > $null; if ($?) { 'baseline json ok' }
```

---

## 11. 待办 / 注意

{{TODO}}
'@

$doc = $template
$map = [ordered]@{
    '{{CHECKED}}'      = $checked
    '{{OS}}'           = $os
    '{{USER}}'         = $user
    '{{CWD}}'          = $cwd
    '{{DISK}}'         = $disk
    '{{PROXY}}'        = $proxyInfo
    '{{SYSPROXY}}'     = $sysProxy
    '{{TOOLTABLE}}'    = $toolTableText
    '{{PATHLINE}}'     = $pathInfo
    '{{PY3}}'          = $py3
    '{{PYBARE}}'       = $barePyPath
    '{{PYBAREKIND}}'   = $barePyKind
    '{{CONDAENVS}}'    = $condaEnvsTableText
    '{{PIPCFG}}'       = $pipCfg
    '{{PYENCODING}}'   = $pyEnc
    '{{DSHPROFILE}}'   = $dshProfile
    '{{DSHSTATUS}}'    = $dshStatus
    '{{DSHBUNDLES}}'   = $dshBundles
    '{{DSHDEPS}}'      = $dshDeps
    '{{CLAUDEBASE}}'   = $claudeBase
    '{{CLAUDEMODEL}}'  = $claudeModel
    '{{CODEXCFG}}'     = $codexSummary
    '{{CCSWITCH}}'     = $ccSwitch
    '{{HINDSIGHT}}'    = $hindsight
    '{{KNOWN}}'        = $knownIssues
    '{{CUSTOM}}'       = $customSectionText
    '{{TODO}}'         = $todoText
}
foreach ($k in $map.Keys) { $doc = $doc.Replace($k, [string]$map[$k]) }

# 安全兜底：任何形似密钥的字符串一律脱敏（事实与 JSON 双输出一致处理）
$doc = [regex]::Replace($doc, 'sk-[A-Za-z0-9_\-]{10,}', '<redacted>')

if ($PrintOnly) {
    Write-Output $doc
    return
}

if ($JsonOutput -eq '') {
    $outDir = Split-Path -Parent $Output
    if ($outDir) { $JsonOutput = Join-Path $outDir 'env-baseline.json' }
    else { $JsonOutput = 'env-baseline.json' }
}

# ---------------------------------------------------------------- env-baseline.json
$baseline = [pscustomobject][ordered]@{
    schema_version = 1
    generated_by   = 'local-env-handbook'
    collected_at   = $checked
    machine        = [pscustomobject][ordered]@{
        os           = $os
        user         = $user
        cwd          = $cwd
        disks        = $disk
        proxy_ports  = @($ProxyPorts)
        proxy_status = $proxyInfo
        system_proxy = $sysProxy
    }
    path_health = [pscustomobject][ordered]@{
        machine_entries     = $machinePath.Count
        user_entries        = $userPath.Count
        duplicate_groups    = $dupGroups
        missing_entries     = $missing
        miniconda_lib_bin   = $libBinTxt
    }
    tools = @($toolRows | ForEach-Object {
        [pscustomobject][ordered]@{
            id      = $_.id
            label   = $_.label
            version = $_.version
            path    = $_.path
            kind    = $_.kind
            note    = $_.note
            origin  = $_.origin
        }
    })
    python = [pscustomobject][ordered]@{
        bare_python  = [pscustomobject][ordered]@{ path = $barePyPath; kind = $barePyKind }
        python3      = $py3
        conda        = [pscustomobject][ordered]@{ version = (($toolRows | Where-Object { $_.id -eq 'conda' }).version) }
        environments = @($condaEnvRows | ForEach-Object {
            [pscustomobject][ordered]@{ name = $_.name; path = $_.path; version = $_.version }
        })
        pip_config   = $pipCfg
        io_encoding  = $pyEnc
    }
    providers = [pscustomobject][ordered]@{
        claude_base_url = $claudeBase
        claude_model    = $claudeModel
        codex           = $codexSummary
        cc_switch       = $ccSwitch
        dsh             = [pscustomobject][ordered]@{
            profile      = $dshProfile
            status       = $dshStatus
            bundles      = $dshBundles
            dependencies = $dshDeps
        }
        memory_daemon   = $hindsight
    }
    git = [pscustomobject][ordered]@{
        identity = $gitId
    }
    probe_file = [pscustomobject][ordered]@{
        used  = ($ProbeFile -ne '')
        path  = $probeFileResolved
        checks = @($customChecks | ForEach-Object {
            [pscustomobject][ordered]@{ id = $_.id; label = $_.label; status = $_.status; detail = $_.detail }
        })
    }
    todo = @($todo | Where-Object { $_ -ne '无' })
    known_issues = [pscustomobject][ordered]@{
        marker_preserved = $true
        note             = '完整内容见 AGENT.md 第 7 章 KNOWN-ISSUES 区间（跨次保留，人工维护）'
    }
}

$jsonText = ConvertTo-Json -InputObject $baseline -Depth 6
$jsonText = [regex]::Replace($jsonText, 'sk-[A-Za-z0-9_\-]{10,}', '<redacted>')

# ---------------------------------------------------------------- 输出（备份 → 写入）
$outDir2 = Split-Path -Parent $Output
if ($outDir2 -and -not (Test-Path -LiteralPath $outDir2)) { New-Item -ItemType Directory -Force -Path $outDir2 | Out-Null }

$enc = New-Object System.Text.UTF8Encoding($false)
Backup-Existing -Path $Output
[System.IO.File]::WriteAllText($Output, $doc, $enc)
Write-Host "written: $Output"

$jsonDir = Split-Path -Parent $JsonOutput
if ($jsonDir -and -not (Test-Path -LiteralPath $jsonDir)) { New-Item -ItemType Directory -Force -Path $jsonDir | Out-Null }
Backup-Existing -Path $JsonOutput
[System.IO.File]::WriteAllText($JsonOutput, $jsonText, $enc)
Write-Host "written: $JsonOutput"
Write-Host ("note: 事实项中的【" + $Pending + "】需要人工补充。")
