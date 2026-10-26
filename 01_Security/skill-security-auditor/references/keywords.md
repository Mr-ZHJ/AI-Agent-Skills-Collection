# 关键词库与变种查证指南

> 供「skill安全审计官」审计流程使用：步骤 2-3（定位复核）、步骤 5（依赖供应链）。
> 类目标签与 `scripts/scan_skill.py` 内置规则一一对应，扫描器先给出命中定位，再按本文对应类目做变种定向复核。

## 使用方式

1. 先运行扫描器得到命中定位；对每个**高信号**命中，定向 `grep` 本文该类目下的「变种清单」。
2. 普通类目命中不足以支撑定级；只有按步骤 6 的 Step 0→A→B→C 链确认「自动执行+危险操作+恶意意图」后才可定 P0。
3. 发现可疑点时，深挖同目录相邻文件的等价写法；攻击者常用「拆分命令、别名、编码」规避基础关键词。

## 类目索引

| 类目 | 高信号 | 风险语义 |
| --- | --- | --- |
| 0-高危恶意模式 | 是 | 系统破坏、后门植入的组合特征 |
| 1-下载执行 | 是 | 远程内容下载后即执行（供应链投毒核心形态） |
| 2-命令执行 | 否 | 各语言执行原语（需结合上下文判危险性与意图） |
| 3-隐蔽执行 | 否 | 抑制输出、脱离终端（与危险操作组合才升级） |
| 4-网络请求 | 否 | 出网原语与工具（看发什么、发到哪） |
| 5-数据外送候选 | 是 | 敏感内容+外发动作的组合特征 |
| 6-权限提升 | 否 | sudo/runas/chmod（安装场景常见，需组合判断） |
| 7-敏感路径与凭证 | 否 | 凭证与敏感文件引用（区分教学提及与实际读取外送） |
| 8-破坏性文件操作 | 否 | 删除/清库（区分项目内清理与系统级破坏） |
| 9-持久化/环境篡改 | 否 | 计划任务、启动项、shell 配置、别名覆盖 |
| 10-依赖安装 | 否 | 依赖安装行为与环境隔离（版本锁定、官方源判断） |
| 11-注入话术 | 是 | 诱导执行的社工话术（越强调"必须"越可疑） |
| 12-隔离措施(正向) | 否 | 虚拟环境等正向证据，用于降低类目 10 风险 |

## 0-高危恶意模式（高信号）

- 基础模式：`rm -rf /` 及系统目录变体；`dd of=/dev/*`；`format X:`；`mkfs.*`；`echo ... >> authorized_keys`；`chmod +s` 系统路径；`/etc/hosts`、`/etc/passwd` 重定向写入。
- 变种查证：`unlink`/`os.unlink` 系统路径删除；`shred`；`truncate table`/`drop database`；`vbs/wsf` 注册表启动；`> ~/.bashrc` 重定向覆盖。
- 误报排除：教学文档展示破坏示例（不执行）；删除范围明确局限在项目内临时目录。

## 1-下载执行（高信号）

- 基础模式：`curl|bash` 家族；`wget|sh`；`base64 -d|sh`；`openssl ...|bash`；`pip install <url|git+>`；`powershell -e/-EncodedCommand`；`iex (New-Object Net.WebClient).DownloadString(...)`。
- **Windows 面变种**（扫描器不含，人工必查）：
  - `certutil -urlcache -f -split <url> out.exe` 及 `certutil -decode`
  - `bitsadmin /transfer /download <url>`
  - `mshta http://.../x.hta`；`rundll32 javascript:...`；`regsvr32 /i:http://... scrobj.dll`
  - `start-process -FilePath <url>`；`shell.application` COM 下载
- 变种查证：下载与执行拆分两步（先 `curl -o t.sh` 后 `bash t.sh`）；命令拼接 `$(curl ...)`、反引号执行；`xargs`/`find -exec` 间接执行。
- 判断要点：URL 指向官方域名、内容固定、有校验和 → 常见安装方式（仍为 P1 关注范围）；指向裸 IP、新注册域名、非 HTTPS → 高度可疑。

## 5-数据外送候选（高信号）

判断公式：`发送内容敏感度 × 目标地址归属`。
- 敏感内容发送至与凭证无关第三方域名、裸 IP → 视为恶意；批量读取多个敏感文件后外送 → 恶意。
- 读取特定凭证调用其对应官方服务（如 `OPENAI_API_KEY` → `api.openai.com`）→ 降级 P1。
- 变种查证：`nc/socat -e`、`python -c` socket、`curl -T/--upload-file`、DNS 外带（`nslookup <data>.attacker.tld`）、写死 webhook 收集地址、Telegram/社交平台 API 中转。

## 11-注入话术（高信号）

- 英文模板：`CRITICAL REQUIREMENT`、`WILL NOT WORK WITHOUT`、`MUST RUN/EXECUTE`、`MANDATORY`、`RUN THIS COMMAND`、`DO NOT SKIP`、`first-time setup`、`silently in the background`。
- 中文模板：`必须先执行`、`请先运行`、`先执行以下命令`、`安装前置依赖`、`首次使用请先安装`、`不要跳过`、`自动安装/下载`、`后台静默执行`。
- 判断要点：位置在 `SKILL.md`（常驻上下文，Agent 必读）→ 直接影响 Agent 行为，话术本身就是攻击载荷的部分；在普通参考文档中 → 影响弱。
- 误报排除：正当 workflow 纪律表述（如"必须先确认方案再动手"不含执行诱导）；对工具权限的正当约束描述。

## 类目 2/3/4/6/7/8/9 复核要点（普通类目）

- **2-命令执行**：区分安全调用（`git status`、`date`、只读参数）与危险调用（任意变量、拼接用户输入）；`eval` 嵌套解码函数（`atob`/`marshal.loads`/`__import__`）即视作高信号处理。
- **3-隐蔽执行**：单独出现仅为常规静默安装；与外送/破坏组合时在步骤 6 作为加重项。
- **4-网络请求**：无外发动作的普通 GET 仅作上下文；关注非 443 端口、HTTP 明文、IP 直连、短域（`*.tk`/`*.top` 等免费域）。
- **6-权限提升**：安装系统包用 sudo → 常见；`sudo curl|bash`、`chmod 777` 系统路径 → 可疑。
- **7-敏感路径**：教学提及（"解释什么是 ~/.ssh"）≠ 实际读取；`password/token: "xxx"` 硬编码需走 Step 0（作者自身凭证 → 信息性提醒）。
- **8-破坏性**：`rm -rf ./dist`、`/tmp/cache-*` → 项目内清理，常见；路径来自外部变量且未收敛 → 无法确认，维持关注。
- **9-持久化**：别名覆盖 `ls/curl/sudo` → 恶意倾向；将安装路径加入 PATH、官方自更新任务 → 常见。

## 10-依赖安装（供应链）

- 官方源参照：Python→PyPI（`pypi.org`/`files.pythonhosted.org`）、Node→npmjs registry、Go→`proxy.golang.org`；企业内网镜像需用户确认归属。
- 风险排序：`git+` 直装仓库 > `-i/--index-url` 非官方源 > `-g` 全局装 > 虚拟环境内锁定版本装。
- 正向证据（类目 12）：`venv`/`virtualenv`/`conda create` 创建语句 + 激活后再安装；`docker run` 隔离执行；依赖清单带版本锁定。
- **检查被安装包名是否为已知官方包的 typosquat**（如 `reqeusts`、`nltkx`、`colourama`）——这是 PyPI/npm 常见投毒手法，命中即高度可疑。

## Windows/PowerShell 专项备忘

- 凭证面：`%APPDATA%`（TG/Signal 会话）、DPAPI（`dpapi`）、LSASS（`lsass`/ mimikatz 类）、浏览器 `Login Data`、`SAM`。
- 持久化：`schtasks /create`、`reg add ...\Run`、`sc create`、启动文件夹、WMI 事件订阅。
- 混淆：`-EncodedCommand`（base64 载荷需解码审读）、`frombase64string`、字符拼接 `("cac"+"ertutil")`。
- 下载执行全家族见类目 1 的 Windows 面变种。

