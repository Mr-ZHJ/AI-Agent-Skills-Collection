# 风险分类矩阵与源信号

> 供「MCP安全审查」门控流程使用：步骤1（来源识别）、步骤2（风险分类）、步骤3（审计整改）。
> 扫描器输出为定位信号；本矩阵是最终判定的准绳。

## 一、来源六类分级处置表（步骤2核心）

| 分类 | 信号特征 | 处置 |
| --- | --- | --- |
| **供应商托管** | 在供应商自有域名上运行（mcp.atlassian.com、app.pendo.io 等） | 直接安装，低风险 |
| **供应商发布** | npm/PyPI 上由供应商组织发布（@salesforce/、@figma/ 等官方 scope） | 安装，**固定版本** |
| **MCP 组织** | `@modelcontextprotocol/` 范围下发布 | 安装，**固定版本** |
| **内部** | 本团队构建，代码已评审 | 直接安装 |
| **社区-已建立** | 500+ GitHub 星、活跃维护、宽松许可证、有审计痕迹 | **固定版本 + 审计源码 + 记台账** |
| **社区-未知** | 低星、单一维护者、无 scope/无发布者、无可追溯审计 | **禁止安装**；找官方替代或自建 |

## 二、来源信号识别顺序（步骤1）

1. **npm scope**：`@modelcontextprotocol/`、`@salesforce/`、`@anthropic/` → 官方/供应商；`@个人名/` → 社区；**无范围（裸包名）** → 社区
2. **PyPI 发布者**：查包详情页 maintainer 归属
3. **GitHub 仓库**：组织账户（github.com/aws/、github.com/figma/）→ 供应商；个人账户 → 社区；星标数、最近提交时间、contributors 数
4. **托管/注册 URL**：供应商域名 → 供应商托管；第三方域名 → 社区
5. **publishConfig.registry**：非官方 registry（扫描器会在备注区输出）→ 视为社区-未知
6. **typosquat 比对**：包名与知名包近似但不一致（`lodahs`≠lodash、`reqeusts`≠requests、`nltkx`≠nltk、`python-dotenv`仿冒 `dot-env` 类）→ 高度可疑，按社区-未知处置

**官方 scope 参照清单**（遇新厂商按此模式类推）：
`@modelcontextprotocol/`、`@anthropic/`、`@salesforce/`、`@figma/`、`@microsoft/`、`@google/`、`@aws/`、`@atlassian/`、`@slack/`、`@notionhq/`、`@linear/`、`@zillow/`、`@pendo/`

## 三、版本固定规范（步骤3整改标准）

| 面向 | 合规形式 | 违规形式 |
| --- | --- | --- |
| npm 安装 | `包@1.2.3` | `包`、`包@latest`、`包@^1.2.3`、`包@~1.2.3` |
| npm 别名 | `npm:原名@1.2.3` | `npm:原名@^1.2.3` |
| uvx/PyPI | `包==1.2.3` | `包`、`包>=1`、`包~=1.2` |
| 配置文件 | 各 Agent 平台 MCP 配置 / ~/.claude.json / 项目 MCP 配置 + lockfile 双保险 | 无 lockfile 的浮动版本 |
| 依赖来源 | 官方 registry | `git+https://`、tarball URL、第三方 registry（扫描器标 external） |

**版本判读**（扫描器 M4 状态字段）：
- `pinned` → 合规
- `range` → 未固定，走整改
- `external` → 非注册表源，额外警示（供应链不可审计）
- `empty` → 空规格，同未固定

## 四、社区包四查（步骤3必做）

| 查项 | 关注点 | 判读 |
| --- | --- | --- |
| **外联地址** | 扫描器 URL 清单（M2）逐个归属：官方文档/CDN/Sentry 等遥测 vs 未知裸 IP、免费短域、非 443 端口 | 广告/Badge 类噪音排除；未知域名 → 数据外送面 |
| **凭证接触** | M3 命中：环境变量名（SLACK_TOKEN、AWS_SECRET_ACCESS_KEY、GITHUB_TOKEN 类）、`~/.aws/credentials`、`~/.ssh/id_rsa`、keytar/netrc | 合法消费（用 token 调对应官方 API）vs 私钥/凭证文件内容被读取转发 |
| **混淆与执行** | M5/M1 命中：atob/Buffer.from 长 base64、String.fromCharCode 拼装、eval(new Function、curl\|bash、EncodedCommand | 正常压缩代码（合法包发布前都过压缩，特征是高密度但不含函数级解密执行链）vs 解密即执行链 |
| **依赖链** | 传递性安装钩子：直接依赖里**包名本身是安装期动作包**（`pre-commit` 类：安装时写 git 钩子）、install 脚本型包（node-gyp 类） | 逐个核对用途正当性；扫描器不展开 node_modules，需人工列 `npm ls` 或查 lockfile |

## 五、凭证暴露映射清单（步骤3输出物）

审计社区包时逐项填写，接入后用于失陷应急：

| 暴露面 | 记录字段 |
| --- | --- |
| OAuth 令牌 | 提供方、授权范围（scope） |
| AWS 凭证 | 访问密钥、假设角色、profile 名 |
| API 密钥 | 服务名、权限级别 |
| 文件系统 | 读路径、写路径 |
| 环境变量 | 变量名清单 |
| Shell 继承 | stdio 启动继承的全部 env（stdio MCP 默认继承宿主环境） |

## 六、判定纪律（与「skill安全审计官」同源）

1. **命中≠风险**：M0-M7 任何命中只是定位；走来源分类 → 处置表才是结论。真实发布包扫描常自然携带范围依赖、URL 等噪音（实测 docx@9.7.1：0 高信号、72 URL、40 range 依赖，全部为正常库基线）。
2. **不运行被审目标**：纯静态只读；克隆仓库审计不执行任何安装脚本。
3. **降级透明**：若某疑点经复核排除，须在台账状态里写明排除原因，不留悬念。
4. **禁止安装即结论**：社区-未知一律先拒绝；用户坚持时按步骤5失陷预案告知风险后果再执行。

