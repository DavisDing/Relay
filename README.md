<p align="center">
  <img src="Resources/AppIcon.png" width="96" alt="Relay 应用图标">
</p>

<h1 align="center">Relay · 驿站</h1>

<p align="center">
  在 Mac 菜单栏查看多个 AI 账户的余额、今日消费和 Token 用量。<br>
  macOS 27.0 及以上 · Apple Silicon · SwiftUI + AppKit
</p>

<p align="center">
  <a href="https://github.com/DavisDing/Relay/releases">下载发布包</a> ·
  <a href="#安装与更新">安装与更新</a> ·
  <a href="#接入供应商">接入供应商</a> ·
  <a href="#数据与隐私">数据与隐私</a> ·
  <a href="#开发与验证">开发与验证</a>
</p>

<p align="center">
  <img src="docs/screenshots/home.png" width="320" alt="浅色首页，三个计费账户今日共消费 42.86 元，网关积分单独显示">
  &nbsp;
  <img src="docs/screenshots/detail.png" width="336" alt="深色账户详情，展示今日消费、月预算进度、近七日趋势和模型用量">
</p>

Relay 直接读取供应商接口，在本机保存快照和每日汇总。打开面板即可看上次成功的数据，某个账户刷新失败时，其他账户仍能继续更新。Relay 不代理模型请求、不充值，也不在远端启停账号。

上图中，DeepSeek 的 ¥19.22 和 Pipio 的 ¥23.64 合计为 **¥42.86**。本地网关的积分单独列出。本文配图均用当前 SwiftUI 页面和离线示例数据渲染，实际内容取决于账户权限与供应商返回值。

## 安装与更新

1. 在 [GitHub Releases](https://github.com/DavisDing/Relay/releases) 选择一个版本，下载 `Relay-<版本>-macos-arm64.dmg` 或同版本的 ZIP。两种格式包含同一个应用。
2. 核对文件后打开 DMG，将 **Relay.app** 拖到「应用程序」。使用 ZIP 时先解压，再移动应用。
3. 启动 Relay，点击菜单栏的闪电图标。应用常驻菜单栏，默认没有 Dock 图标。
4. 点击「添加账户」，填写名称和供应商信息。可先点「测试连接」，再点「保存」。连接测试不会保存账户。

> **安装前请注意**　发布包使用 ad-hoc 签名，未经 Developer ID 签名或 Apple 公证。首次打开可能被 macOS 拦截。请先确认来源与文件完整性，只在信任该版本时按系统「隐私与安全性」提示操作。

<details>
<summary>如何核对下载文件的 SHA-256</summary>

从同一条 Release 下载 `Relay-<版本>-sha256.txt`。在下载目录执行下面的命令，将文件名替换为实际下载的名称。使用 ZIP 时改为对应的 ZIP 文件名。

```bash
cd ~/Downloads
shasum -a 256 'Relay-<版本>-macos-arm64.dmg'
```

对照校验文件中**同名文件**的摘要。若不一致，请停止安装。这个校验文件同时列出 ZIP 和 DMG，只下载一个包时只需核对对应行。同源摘要用于检查完整性，无法独立认证发布者身份。

</details>

### 更新已有版本

在「设置 → 关于」检查版本并确认下载。Relay 核对仓库、版本、文件名和 SHA-256，通过后将安装包保存到「下载」。退出 Relay，再手动替换「应用程序」中的旧版。如果 GitHub API 限流，Relay 会尝试从同一仓库的公开发布页获取版本和校验文件。校验失败会停止下载，应用不会自动替换自身。

**旧库提示**　当前本地业务库只接受 schema 3。0.1.80 提供的一次性迁移已结束。遇到不支持的版本时会保留原文件并停止写入。升级前请在可用版本中做好备份，勿删除原文件或把版本不支持当作文件损坏处理。

## 接入供应商

| 供应商 | 添加账户时填写 | 可查看的数据 |
|---|---|---|
| **Pipio** | HTTPS 站点、管理 Token、数值 User ID | 余额、看板今日消费、月消费、请求、日趋势与模型明细 |
| **DeepSeek** | 官方 API Key。用量查询可另填平台 `userToken` | API Key 可查余额。平台用量可用时增加日/月消费、Token 与模型明细 |
| **WorkBuddy2API Panel** | 网关地址与 API Key。本机示例 `http://localhost:7863` | 网关、区域和子账户的可用积分、扣费样本、请求尝试、Token 与状态 |
| **Agent2API** | 网关地址与有管理接口读取权限的 API Key。本机示例 `http://127.0.0.1:3065` | 可见账号、缓存额度、当日消耗、网关请求、Token、成功率、缓存占比与美元估算 |

Pipio 与 DeepSeek 仅支持 HTTPS。两种网关仅对 `localhost`、`127.0.0.1` 和 `::1` 接受 HTTP，局域网和公网地址均须用 HTTPS。网关地址只保留协议、主机和端口，使用反向代理时请让下列接口在站点根路径可用。换站后需要重新填写 Key。

<details>
<summary>Pipio 与 DeepSeek 的凭据和统计口径</summary>

- **Pipio** 可以填写 `https://pipio.io` 或带 `/v1` 的站点地址。请使用管理 Token 和数字 User ID。模型调用 Key 无法代替管理 Token。Relay 通过 `/api/status` 读取计价参数，通过 `/api/user/self` 读取账户，通过 `/api/data/self` 读取今日看板与模型，通过 `/api/log/self/stat` 读取月度及历史统计。当前按站点的人民币展示配置计算，缺少必要参数时不使用旧美元字段推算。
- **DeepSeek** 的余额固定读取 `https://api.deepseek.com/user/balance`。平台用量依赖用户手填的可选令牌和平台内部接口，按北京时间统计。平台接口变化或令牌失效时，余额仍可独立更新。Relay 不读取浏览器 Cookie。

</details>

<details>
<summary>WorkBuddy2API Panel 的接口与积分</summary>

- `GET /healthz` 识别服务。面板返回 503 时仍会核实服务身份和账户状态，空池也可保存。
- `GET /status` 提供可用积分、到期、停用、暂停选号、认证、限额、冷却和连续失败状态。
- `GET /panel/api/usage` 提供今日、当月和历史日用量。统计不可用时仍可更新状态和可用积分。

首页按网关、区域、账号展开。请求数包含重试和失败尝试。没有扣费样本时积分未知，有样本且扣费为零时才显示零。积分单价按有扣费样本的 Token 计算。子账户按 UID 显示自己的用量，网关模型表覆盖全部账号。

</details>

<details>
<summary>Agent2API 的接口、额度快照与估算</summary>

- `GET /api/panel/status` 识别面板，`GET /api/stats/summary` 读取报表。若报表返回 403，请核对管理接口访问控制和 Key 权限。
- `GET /api/accounts` 补齐尚未产生请求的可见账号。目录返回 403 或 404 时只能展示报表中可识别的账号。
- `GET /api/accounts/usage/snapshot` 只读已有额度。提示暂无快照时，先在 Agent2API 查询对应账号额度，再刷新 Relay。Relay 不主动向上游查询余额。

首页按网关、渠道、账号展开。同站多个 Key 只统计一次。仅在额度读数齐全且单位一致时合计。余额和消耗的采样时间分别标注，可悬停查看。报表只统计网关流量，排除本机直连。网关和 Mac 的报表日期应一致。美元估算仅供参考，定价不全时保留用量，费用留空。

</details>

## 日常使用

<p align="center">
  <img src="docs/screenshots/overview.png" width="300" alt="消费总览，按个人、工作分组显示当日金额、覆盖账户数和账户明细">
  &nbsp;
  <img src="docs/screenshots/accounts.png" width="300" alt="设置的账户页，支持多选、排序和管理已隐藏账户">
</p>

| 想做什么 | 操作 |
|---|---|
| 查看当日和月度消费 | 点击首页「今日消费」，切换「当日消费」和「月度消费」。按分组、账户和原币种查看已记录金额与覆盖范围。 |
| 找到某个账号 | 单账户站点直接打开详情，多账户站点点击展开。搜索和分组只筛选列表，站点合计保持完整范围。 |
| 查看某日模型用量 | 在详情中点选或拖动近 7 日趋势。网关子账户只展示自己的数据，右键选择「查看网关详情」可看网关模型。 |
| 补齐历史 | 在「设置 → 账户」打开账号右侧菜单，点「编辑账号」，再选择「回填近 7 日」或「回填近 30 日」。先保存地址或凭据修改。范围包含今天，回填只查此前 6 或 29 天，今天由正常刷新更新。 |
| 刷新与取消 | 首页右下角刷新全部账户与汇率，刷新时可取消。右键账号选「立即刷新」可单独更新。 |
| 整理账户 | 「设置 → 账户」可上下移动或多选分组、隐藏、启停。排序立即保存，首页置顶优先。隐藏后仍刷新，停用后停止采集。删除需要单独确认，启用同步后删除标记会传到其他设备。 |
| 隐藏金额 | 点击首页眼睛按钮隐藏金额、积分和概览趋势。共享屏幕前还可在「设置 → 常规」关闭菜单栏的「显示今日消耗」。 |

### 刷新与提醒

- **数据**　自动刷新默认每 5 分钟，可输入 1～1440 的整数分钟。额度与汇率默认每周刷新，可选每天、每周、每月或仅手动。历史默认保留一年，可选一个月、半年、一年或永久。缩短保留期会清理更早记录。
- **常规**　设置外观、菜单栏、基准币种和低余额提醒。低余额初始阈值为 20，更改默认值只影响新建的同币种账户。可在编辑账户时单独调整阈值。美元账户可手动设置 USD→CNY 汇率，留空恢复自动。
- **月预算**　在添加或编辑计费账户时按原币设置，留空关闭。到「数据」开启预算通知，消费达到 80% 和 100% 时提醒。网关积分、额度和估算不参与月预算。
- **快捷键**　在这里检查通知授权、发送测试通知、设置登录启动、授权同步及备份目录。可分别绑定「显示/隐藏面板」和「刷新全部账户」。

## 数据与隐私

**凭据以明文 JSON 存在本机。** Relay 使用文件权限保护凭据，目录为 `0700`，文件为 `0600`，没有使用 Keychain 或额外的文件加密。不要共享凭据文件，也不要把整个应用支持目录放进云盘。Relay 自身的同步、备份、配置导出、CSV 和诊断都排除凭据正文。

| 目的 | 入口 | 数据范围与影响 |
|---|---|---|
| 在两台 Mac 间同步 | 两台设备分别在「快捷键」选择同一个 iCloud Drive「文稿/Relay」目录，再到「同步」启用文件同步 | 当前代码将账户配置、设置、快照、日/模型汇总和删除标记写入 `relay-sync-v1.json`。新设备需重新填写凭据。 |
| 只迁移配置 | 「同步 → 配置迁移」导出或导入 JSON | 仅账户配置和设置，不含历史。导入前预览差异，文件中没有的本机账户会保留。 |
| 恢复到备份状态 | 「同步 → 本机备份」立即备份或预览恢复 | 包含配置、设置、快照、历史与删除记录。常规恢复替换当前非秘密数据，确认前请核对备份时间。运行期间每日自动备份，正常保留最近 5 份。 |
| 用表格分析消费 | 「同步 → 消费记录 → 导出 CSV」选择账户和起止日期 | 仅导出有记录的货币消费日，保留原币。未知金额留空并标为 `unknown`，实际零值为 `0`。不导出网关积分和估算。 |
| 反馈问题 | 「关于」预览并导出脱敏诊断 | 只包含版本、分类、数量等信息，排除账户标识、站点、路径、原始错误和凭据。由用户保存，不自动上传。 |

配置、备份和同步文件中仍可能有账户名、站点或用量信息，请妥善保管。导入和常规恢复前会先备份当前数据。只有账户 ID、供应商、站点来源均一致时才复用本机凭据。导入、恢复不会替另一台 Mac 开启同步或授予目录权限。

<details>
<summary>本地路径、同步冲突与损坏库恢复</summary>

- 业务数据与凭据分别位于 `~/Library/Application Support/cloud.dinghao.relay/` 下的 `relay-local-v1.json` 和 `relay-credentials-v1.json`。
- 默认备份目录为 `~/Library/Application Support/Relay/Backups`。在「快捷键」更换目录时，Relay 在所选目录中创建 `RelayBackups` 子目录，复制并校验后才清理旧备份。搬移未完成时，请按提示重新授权，再到「同步」重试。
- iCloud 不可用时仍可使用本机数据。发生冲突后，先核对候选内容，再选择「保留本机」「保留远端」或可用的「接受合并结果」。冲突副本不会自动删除。
- 本地库加载失败时先尝试重新读取。若确认文件已损坏，可从故障提示进入备份恢复。Relay 会保留损坏原件，恢复后关闭同步并要求重填凭据。不可读文件和未知版本不走此恢复流程。

</details>

## 常见问题

**有余额，为什么首页的今日消费显示「—」？**

余额和消费分别判断。只要有一个启用且未隐藏的计费账户缺少今日金额、快照过期或无法可靠换算，首页就不显示部分合计。只填写 DeepSeek API Key 是常见原因。点「今日消费」仍可查看已有记录和覆盖范围。仅添加网关时不展示货币消费卡片。

**为什么有的日期断线，或显示「今日已记录」？**

断线表示缺少可核实的日记录。可在编辑账户时尝试回填，供应商未保留的数据无法补出。「今日已记录」表示样本或时间窗口不完整，例如网关从中午才开始记录。悬停可查看采样时间和覆盖情况。

**通知开关已打开，为什么没有收到提醒？**

先在「快捷键」检查系统授权并发送测试通知，再检查「常规」或「数据」里的业务开关。隐藏、停用、数据过期或币种不符时不会触发对应提醒。低余额按账户每天去重，预算按账户、月份、预算值、币种和阈值去重。

**可以添加任意兼容 OpenAI 的站点吗？**

目前只能选择上表中的四种供应商。不同站点的余额和用量接口各不相同，只有模型调用兼容性无法保证能查到账单。

## 开发与验证

项目使用 Swift Package Manager，最低部署目标为 macOS 27.0，无第三方 Swift Package 依赖。在仓库根目录使用能编译本项目的 macOS Swift 工具链执行以下命令。

```bash
swift build
swift run Relay
```

`swift run Relay` 启动实际应用，会使用本机数据。只想查看界面时，运行下面的独立预览。它使用内存账户和示例数据，不连接供应商，可切换页面及深浅外观。

```bash
bash scripts/preview-ui.sh --run
```

如果本机 Command Line Tools 默认 SDK 报 `SwiftUIMacros` 缺失，且已安装项目验证过的 26.5 SDK，可为单次命令指定 SDK。部署目标仍为 macOS 27。隔离缓存的构建命令见[项目上下文](docs/AI_CONTEXT.md#构建与验证)。

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk bash scripts/preview-ui.sh --build-only
```

### 常用检查

| 命令 | 覆盖范围 |
|---|---|
| `scripts/test-regressions.sh` | 供应商样例、刷新调度、历史与预算、同步、存储恢复、导入导出、更新及图表 |
| `scripts/test-contracts.sh` | DeepSeek 用量、全局快捷键、同步冲突与图形会话判断 |
| `scripts/test-provider-redirects.sh` | 本机回环服务上的供应商重定向与认证边界 |
| `scripts/test-window-navigation.sh --build-only` | 只编译窗口检查。已登录图形会话使用 `--run`，退出码 77 表示跳过 |
| `scripts/verify-icloud-sync.sh --mode deterministic` | 验证同步样例。退出码 2 表示缺少真实第二台 Mac 的证据 |
| `scripts/package-app.sh` | 在 `.build/package/` 生成 arm64 应用、DMG、ZIP、构建信息和 SHA-256 文件 |

检查使用独立 Swift 程序和脚本。真实供应商对账、系统授权、双 Mac 同步、发布下载和安装升级需在相应环境单独验收。发布流程与版本规则见 [CI 与发布](docs/CI_RELEASE.md) 和 [GitHub Actions 配置](.github/workflows/build.yml)。

### 代码与文档

- [应用入口](Sources/Relay/main.swift) · [界面](Sources/Relay/UI) · [业务与供应商适配](Sources/Relay/Services) · [数据模型](Sources/Relay/Models) · [本地存储](Sources/Relay/Persistence) · [测试](Tests)
- [需求与验收](docs/REQUIREMENT.md) · [技术设计](docs/DESIGN.md) · [项目上下文](docs/AI_CONTEXT.md) · [iCloud 双机验证](docs/verification/icloud-multidevice.md)
