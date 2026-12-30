# Relay 技术设计

**版本**：v2.1
**状态**：当前实现设计
**最近整理**：2026-12-21（workbuddy2api-panel 账户与用量方案）

需求与验收见 [REQUIREMENT](REQUIREMENT.md)，长期事实和构建命令见 [AI_CONTEXT](AI_CONTEXT.md)；原始凭据方案见 [SECURITY_DESIGN](SECURITY_DESIGN.md)；该旧记录的删除顺序不代表现状，账户生命周期以本文和 REQUIREMENT 为准。

本文描述当前代码的职责边界、数据流、持久化、界面入口、异常语义和验证边界。未实现的方案必须标记 `PROPOSED`，未经过目标环境操作的内容标记 `NOT_EXECUTED`。

## 1. 设计约束

- 使用 SwiftUI + AppKit 的 macOS 菜单栏单体应用；不新增远程后端、数据库或第三方依赖。
- 本地优先；业务数据、同步数据和凭据数据分离。
- 已保存凭据仅由 `FileCredentialStore` 读取；UI 可持有用户正在录入的临时草稿，不回显旧值，同步、导出和备份不接触凭据正文。
- 账户失败隔离，刷新和写入采用原子提交；未知值不能被转成零。
- 按已确认 Apple Design 概念重构 UI；保留业务服务和窗口生命周期，不为旧历史数据新增兼容分支。开发阶段允许清空历史数据后重新测试，现存的损坏/未知版本保护仍须避免静默覆盖。

## 2. 模块职责

### UI

`Sources/Relay/UI` 负责输入、展示和页面状态：

- `MainPopoverView`：消费总览、站点折叠、搜索、分组、置顶排序与账户选择。`SiteAccountGroup` 仅做内存投影，不新增存储字段。
- `AccountAddModalView` / `AccountEditModalView`：账户字段、预算、分组、置顶和凭据编辑。
- `AccountDetailContainerView` / `AccountDetailView`：账户实时投影、固定近 7 日趋势、按日模型明细及网关全账户范围标识。
- `SettingsDataPage`：刷新、历史保留、月预算通知。
- `SettingsSyncPage` + `DataTransferPanel`：iCloud 普通文件同步、备份摘要/恢复、配置迁移；备份列表与 CSV 筛选使用折叠区，错误和搬移待处理状态不折叠。
- `SettingsShortcutsPage` + `SettingsBackupDirectoryPanel`：全局快捷键、通知权限/测试、登录项、iCloud 与备份目录选择/重新授权；复用原文件同步/备份服务；常规、数据与同步页不再提供重复的权限跳转按钮。
- `SettingsPageLayout`：正文用系统 `callout`，说明用 `caption2`，每组共用一层正文背景，右侧放置带语义标签的 small 开关，操作按钮最小高度 26pt。设置内快捷键、导入/恢复及诊断 sheet 沿用同一控件体系。
- `RelayMenuBarController`：菜单栏状态、首页锚定和辅助窗口导航。

UI 不拼供应商 URL、不解码供应商 JSON、不持有长期凭据。关闭辅助页返回首页；外部隐藏保留页面状态。

### 业务服务

- `AccountService`：账户验证、凭据事务、首个快照和元数据保存。
- `ProviderAdapter`：供应商 URL、凭据请求、快照、历史和能力适配。
- `RefreshScheduler`：账户请求去重、全局并发、同源串行、手动优先和取消。
- `RefreshCoordinator`：执行单次请求、退避、能力补充、历史批量提交和刷新原子事务。
- `DashboardAggregator`：基于可比较金额和数据完整性生成总览，不将未知视为零。
- `AccountOrganizationService`：搜索、分组筛选、置顶和稳定排序的纯投影；`manualOrder` 按 sortOrder/createdAt/UUID 稳定排列设置列表。`RelayStore.reorderAccounts` 校验完整且唯一的父账户 ID 集合，一次 CAS 保存连续 sortOrder，仅为发生排名变化的账户推进 updatedAt；失败不发布新顺序，首页置顶保留，分组改为供应商与站点 origin。
- `BudgetService`：月预算币种、月份、80/100% 阈值和本机去重状态。
- `ModelAnalysisService`：模型消费、Token、占比、单位成本和未知原因。
- `AccountHealth`：运行期健康摘要，不持久化秘密。
- `UpdateService`：GitHub Release 检查、精确版本/资产绑定、暂存下载和 SHA-256 验证。
- `GlobalShortcutService` / `LaunchAtLoginService`：快捷键事务注册和系统登录项调用，失败报告真实系统错误。

### 持久化与文件服务

- `FileLocalRepository`：`relay-local-v1.json`，版本化 JSON、原子替换、权限校正和恢复前内容比较与交换（compare-and-swap）。
- `RecoverableLocalRepository`：启动读取失败时保持故障态，不创建可写空库；支持重试打开与明确确认的损坏库备份恢复。
- `FileSyncService` / `SyncFileWorker`：iCloud Drive 普通文件、`NSFileCoordinator`、后台准备、冲突合并和最多三次 compare-and-swap 重试。
- `LocalBackupService`：本机备份创建、列表、预览、security-scoped bookmark 和目录迁移；数据恢复事务由 `RelayStore` 执行。
- `FileCredentialStore`：本机私有凭据文件，独立于其他持久化模型。

## 3. 领域模型和版本

- `AccountConfiguration` 必须包含账户 ID、名称、供应商、站点、凭据引用、启用、隐藏、置顶、排序、创建和更新时间。低余额阈值、手动汇率、月预算和分组可为空。
- `ProviderSnapshot` 持久化余额、今日/月消费、请求量、模型使用、能力、数据新鲜度、账户汇率和 workbuddy2api 子账户。
- `DailyUsageRecord` 保存账户级日消费及可选 `modelUsages`，或保存网关日用量 `workBuddy`。nil 表示未知，空数组表示已知无模型。日模型随日记录原子持久化、同步和备份，CSV 仍只导出日消费。
- `RelaySettings` 当前 schema 1，包含数据刷新间隔、额度/汇率刷新周期、菜单栏今日消费、基础币种、默认低余额阈值、历史保留和同步开关。新建设置的额度和汇率刷新周期默认为每周。读取本地库、同步、配置和备份时均要求 `rateRefreshInterval` 存在。
- `FileLocalRepository` 仅读写本地 schema 3。账户、快照、日记录、设置和删除记录均为必填，设置修改时间和待清理凭据引用可省略。只有文件不存在时才初始化空库。同步与备份使用 `RelaySyncData` schema 2，配置使用 `RelayConfigurationArchive` schema 1。
- 本机凭据文件使用 schema 1，每条 `ProviderCredential` 使用 schema 2；读取时额外接受紧邻前一版 schema 1，并在完整解码后把全部条目原子升级为 schema 2。未知版本或缺少必填秘密时拒绝载入和改写文件。DeepSeek 平台令牌仍可省略。便携 UUID 引用不是凭据正文；合并不能覆盖已保存的本机引用。
- `RepositoryPerformanceDiagnostics` 与同步耗时只供运行期使用；本地历史按账户建立读取索引，写入仍全量 JSON 原子替换。
- 本地库打开与损坏库恢复共用 `decodeState`。版本不受支持时禁止覆盖或按损坏库恢复，当前版本缺必填字段时按内容损坏处理。两种情况都保留原件。开发和回归使用新数据。

### 文件边界

| 文件/位置 | 当前格式与版本 | 内容/授权边界 |
|---|---|---|
| `~/Library/Application Support/cloud.dinghao.relay/relay-local-v1.json` | 本地 schema 3 | 账户、快照、日历史、设置、tombstone 和仅本机待清理引用，不含凭据正文 |
| 同目录 `relay-credentials-v1.json` | 凭据 schema 2 | 仅本机秘密，禁止复制到同步/备份 |
| 用户选定同步目录 `relay-sync-v1.json` | RelaySyncData schema 2 | 非秘密投影，credentialReference 重写为便携 UUID，同步开关关闭 |
| 配置导出 JSON | `relay-configuration` schema 1 | 仅账户配置和 RelaySettings，不含历史/凭据/授权 |
| 默认 `Application Support/Relay/Backups` 或所选父目录 `RelayBackups` | RelaySyncData schema 2 | 非秘密备份，创建/恢复前备份使用同一服务 |
| UserDefaults | 各功能自己的本机键 | bookmark、外观、通知开关/去重、快捷键等，不随配置文件授权 |

内部 JSON 日期采用 ISO 8601 编解码；`yyyyMMdd` 只是备份界面的显示格式，不改变 JSON 日期字段、CSV 日期或文件名。同步同一记录取更新时间较新者；时间按秒比较，同秒编辑用规范编码稳定裁决，同秒删除优先于编辑。日记录 ID 使用账户 UUID 与日桶时间戳，不添加旧草案中未实现的 ModelDailyUsage 表或设备写入者字段。

### 账户生命周期

测活只执行网络验证，不写账户或凭据。新增先获取汇率、验证账户并取得快照，再准备可选历史，再保存凭据，一次提交账户、首快照及日历史；失败补偿新凭据，补偿失败明确报告。业务提交原子性不代表两个文件跨文件原子性。

- 编辑以服务收到请求时的完整账户配置为基线。异步读取、获取汇率和验证后复查，`LocalRepository.commitEdit` 在同一主线程执行片段内比较并写入；账户已删除或已变更则拒绝。凭据替换互斥，补偿前核对当前值与引用，不为已删除账户恢复旧凭据。网关换址与移除旧快照、日记录同次提交，同站改名保留数据。
- 删除将账户、快照、日记录移除，同时提交 tombstone 和 `cleanupReferences`，再清理本机凭据。清理失败仍发布删除结果；设置「账户」可在重启后重试。引用仍被使用时跳过删除，凭据已不存在视作完成。待清理集合不属于 `RelaySyncData`，不进入同步、导出或备份。
- 账户与设置的低余额阈值共用 `MoneyValue` 金额范围（含 0 和 10¹²），表单只接受完整数值。新增优先保留显式原币值；未指定时，余额币种（缺失时用账户汇率的原币种）与基准币种相同才应用已保存的默认值。网关不设货币阈值，已有账户不随默认值变更。跨币种暂沿用初始值 20，不自动换算。

账户表单保存/测活持有可取消任务；返回、取消、原生关闭和页面替换取消在途操作，外部隐藏保留页面。编辑在网络验证后及元数据提交前检查取消；凭据写入后取消仍执行原有补偿，汇率缓存只在元数据成功提交后更新。设置在明确关闭或替换前保存，`RelayPageCloseHandler` 将保存失败返回给 AppKit 关闭路径，页面保留草稿并展示错误；不在视图消失后才尝试保存。真实窗口交互仍需图形会话验收。

## 4. 供应商适配与数据流

### Pipio

输入站点可以是站点根地址或 `/v1` 地址。`ProviderURLNormalizer` 派生 origin、`/api` 管理基址和 `/v1` 模型基址。管理请求使用 `Authorization: Bearer` 和 `Pipio-User`，两者来自本机凭据文件的不同字段。

`/api/status` 的余额单位要求 `display_in_currency=true`、`custom_currency_symbol`、`payment_settlement_currency` 和正的 `custom_currency_exchange_rate`。当前产品将展示金额记录为 CNY，余额、看板消费、月度统计和历史记录统一按 CNY 计算；缺少这些字段的旧响应直接返回不兼容，不读取 `credit_currency` 或 `usd_exchange_rate`。缓存的 Pipio 计价参数必须为 CNY 且包含展示倍率，否则重新获取站点状态。

快照路径：

```text
/api/status + /api/user/self
  → 额度、余额、站点换算参数、能力
/api/data/self（看板数据）
  → 当日消费、模型/Token/缓存可选指标
/api/log/self/stat
  → 当前月份消费与今天以前的历史日消费
  → ProviderSnapshot + DailyUsageRecord
```

今日只使用看板口径：成功空数组为零，缺 quota 或失败则未知，不回退旧日志统计；可选模型请求失败不得丢弃可确认的消费总额。

### DeepSeek

余额固定调用 `https://api.deepseek.com/user/balance`。可选平台历史用量访问 `platform.deepseek.com` 的已封装用量接口，按 UTC+8 月份聚合；没有用户手动提供的 `userToken` 时只提供余额能力。

### WorkBuddy2API Panel

仅本机 loopback 允许 HTTP。Relay 只读访问 `/healthz`、`/status` 和 `/panel/api/usage`，按父网关与 UID 展示积分、状态和用量。日模型采用网关范围。详见第 6 节。

## 5. 刷新与原子提交

```text
定时/手动/详情刷新
  → RefreshScheduler 合并账户请求
  → RefreshCoordinator 读取凭据并执行一次尝试
  → 适配器返回快照与可选历史
  → 提交前复核账户仍存在、配置未变、仍有订阅者
  → LocalRepository 原子写入快照和今日记录
  → RelayStore 发布完整投影
  → 健康/预算通知评估
  → FileSyncService 异步合并非秘密数据
```

- 默认全局并发 3，同一 scheme/host/port 的 origin 串行；历史补齐与正常刷新共用请求许可和原点冷却。
- `Retry-After` 支持秒数和 HTTP 日期。等待退避的任务释放执行名额，未结束的非协作请求仍占名额。
- 最后一个订阅者取消、删除、停用或编辑账户后，旧结果不能提交。
- 刷新提交失败不推进快照、历史、已发布完整数据；失败健康状态可更新。
- 自动刷新逐账户投递，每账户最多一个定时订阅者；下一轮不等待长冷却账户结束，睡眠后不回放所有错过的周期。
- `RelayStore` 完整读完账户/快照/详情历史后才发布，读取失败保留上次投影。隐藏/停用与详情存在性分别判断；临时不可用保留窗口，确认移除才返回首页。
- `StorageAvailability` 区分启动故障与短暂供应商错误；故障态暂停刷新/同步并拒绝写入，重新读取成功后恢复。
- `RateService` 从原成功时间计算下一次请求时机，与已有 `AccountRate.expiresAt` 的有效期分开；只有成功请求才按当前周期生成新有效期，缩短周期后请求失败不会改写旧值/有效期。仅手动有缓存时不自动请求，也不擦除有效期；仅手动模式下的新请求使用供应商期限，缺失时在获取成功后写入一周期限。缓存的自动 USD 汇率缺少期限时按过期处理，原币金额和账户手动覆盖仍可用。首次无值或 Pipio 展示参数无效时仍须获取有效参数。`RateResolution.refreshFailed` 与按实际期限判断的 `isStale` 分开；内存重试标记只控制后续自动重试，显式刷新成功后清除。协调器不从快照 stale 推断汇率故障，也不将汇率故障投射为整份快照 stale；跨币种汇总仍单独检查汇率期限。
- 金额汇总排除 stale、超过两倍数据刷新间隔（至少 120 秒）以及超前超过 60 秒的快照；已知可用的 partial 指标仍可独立使用。详情保留旧快照并标记缓存。今日按供应商日历判断，DeepSeek 的今日和月消费投影在 UTC+8 边界失效。
- 刷新间隔 JSON 解码与同步合并校验 60～86400 秒，快照年龄先转为 `TimeInterval` 再倍乘，休眠纳秒计算先限界。`RelayStore.dailyUsage` 在投影边界排序；nil、0 和负 limit 均为不限量。

## 6. 历史、预算和模型分析

回填入口位于 `AccountEditContainerView` / `AccountEditModalView`，观察共享 store 的进度与取消状态；使用已保存凭据，待保存凭据变更时禁用回填。详情保持固定近 7 日，无范围选择器。历史补齐只覆盖今天以前的目标日，过滤无效和跨币种记录，所有目标日处理完后一次性提交；不覆盖正常刷新写入的今日记录。供应商不支持时显示不可用原因。

预算展示校验同月、同币和有效数值；通知另要求 fresh。Pipio 使用本机日历，DeepSeek 使用 UTC+8 公历。80% 和 100% 通知按账户、月份、币种和预算值持久化去重。

`DailyModelUsageService` 按账户 ID 和供应商真实日期选择日模型，初始当天，`DailySpendPoint` 携带稳定记录 ID 和真实 `day`，`AdaptiveLineChart.onSelect` 回传趋势点后切换日期。Pipio 回填同时读取该日看板模型桶；DeepSeek 从平台按日、按模型用量/费用桶归集，今日快照使用当天模型而非月度模型。两者都只读取对应日期最新日记录的模型明细。缺记录或明细为 nil 时保持未知，不从快照补齐。workbuddy2api 按所选日期读取网关模型，子账户合计单独按 UID 读取。

模型面板每行五列为模型名、总 Token、缓存占比、费用/百万 Token、当日消费。表头与数据行共享列宽：沿用 `ModelUsageColumns` 布局，模型名占行宽 32%，右侧四列等宽，指标表头与数值右对齐，列间距统一 4pt；单行截断，悬停与辅助文本保留完整值。保留排序和 Top 5，消费占比移至悬停。模型分析按消费降序、Token 降序或名称稳定排序，同额按名称，未知消费排最后；免费和未知行保留。消费占比要求列表中金额已知、同币种且总额大于零，不将其宣称为未知请求范围的完整占比；混币消费排序先按币种分组，不比较不同币种原始数字。单位成本按各行可确认消费/正 Token 数计算，百万 Token 为单位。总 Token 优先服务商总数，否则按可确认输入、缓存读取/写入和输出计一次；缓存读取率按完整输入组成汇总分子/分母，未满足条件保持未知。显示用 K/M/B/T/P/E 缩写，悬停与辅助功能保留完整数值。

低余额/预算通知需用户开启和系统授权；发送前重查账户启用、可见性、最新快照、阈值和本机去重状态，单账户成功不等待其他账户长退避。

### Agent2API 网关报表（AC-040）

子账号 `enabled=false` 时将停用作为中性状态，同一记录的 `available=false` 不重复告警。需要重新登录和网关异常优先。未明确停用时仍提示不可用。

依据 [上游服务端](https://github.com/aimod-cc/Agent2API/tree/ea45a84f8f46a11a1811a8cfd66745136d0041ec/desktop-tauri/src-tauri/server/src/server) 的 `http.rs`、`api/{panel,stats_api}.rs` 和 `request_stats/{aggregate,report,source_report}.rs`。测活及新凭据验证先匿名 GET `/api/panel/status`，再以 `X-API-Key` 读取 `/api/stats/summary`。用 `view=requestCount` 轻量验证权限，展示和保存的报表固定 `origin=gateway` 排除本机直连。只允许同源、同路径和相同查询的 GET。地址只保留 origin，远端要求 HTTPS。换站须重新填写 Key。

常规刷新分别读取今日和本月报表，按网关返回的公历日期核对本机日界，日期不符拒绝写入。历史用 custom 闭区间批量查询前 6/29 日，有账号维度时对有活动的日期再按单日读取账号用量，跳过上游为缺日填充的无请求空行，跨日复查昨日。按日保留请求、成功数、Token、缓存比率、未知价格请求数及估算费用，模型使用日桶。独立可选网关字段随现有快照和日记录提交，旧供应商无需迁移。禁止把估算写入实际日/月消费。仅完整定价时显示对应估算。首页同站多个 Key 取最近有效网关报表，不相加。不读取对话、请求日志、账号导出或浏览器会话。报表取所选日的模型、总 Token、请求、百万 Token 估算和当日估算，缓存占比仅在日/月摘要展示。真实网关及图形验收为 `NOT_EXECUTED`。

### 首页可选中间层（AC-041）

- SiteAccountGroup 保留站点完整成员与匹配成员。Pipio、DeepSeek 不产生中间层。同一网关多个配置只展示最近启用快照的内部账号。SiteAccountSection 按渠道 ID 或区域标识组织完整成员，并单独保存搜索结果。搜索或分组变化时展开命中路径，后台刷新保留折叠状态。手工分组及搜索继承当前展示快照所属的父配置，最新空池只显示该配置入口。
- workbuddy2api 的 cn、global 分别显示国内、国际，其余归入未知区域。区域可用积分要求所有成员有读数。消耗只合计已测样本，覆盖不足时标记“今日已记录”。网关总量仍取原始网关汇总。
- Agent2API 以 GET `/api/accounts` 补齐无活动账号。按上游 `api/accounts_list.rs` 与 `core/account_store/store_view.rs` 的快照结构读取 `data.accounts` 和 `data.providers` 的渠道名。空账号数组表示空池，字段缺失或结构错误时保留旧快照。目录接口返回 403 或 404 时提示并展示报表可识别的账号。
- 账号身份只保存展示名、渠道、必要状态及父 UUID 与上游账号 ID 的 SHA-256 摘要。详情按摘要解析，不依赖展示名。今日渠道来自今日报表 providers，子账号来自对应区间 accounts，独立解析 totalTokens。仅当请求与 Token 能与网关总量核平，或网关总量为零时，才将未列出的可见账号标为暂无请求。若 Token 完全匹配但存在未匹配请求，未列出的可见账号显示 0 Token 和请求未知，并说明网关未匹配数。实际存在的日记录可在 Token 核平时为遗漏账号展示零 Token，未获取的日期仍保持空白。目录暂时不可用时保持已打开的账号详情。模型和缓存占比不从网关分摊，允许上游合法的大于 100% 的缓存占比。账号原始 ID 可能出现在上游标签或模型名称中，持久化前检查包含关系。
- 依据上游 `core/usage_query.rs` 和 `ui-shared/usage-readings.ts`，目录非空时只读一次 GET `/api/accounts/usage/snapshot`，按原始 ID 在内存关联可见账号。只保存套餐、额度包最近到期时间、带单位的额度、采样时间和有限状态。错误、失效、重复或无读数不使用 lastUsage，不触发上游查询。限流与取消沿用刷新流程，其他额度接口异常独立提示。主额度按 unlimited、totalLeft、available、quotaSources、windows 的顺序解析，显式 null 保留未知语义，钱包快照仅用于明细。dailyBurn 仅展示当日 normal 样本，独立记录 firstAt、currentAt 和 resets。首页延用 workbuddy2api 的布局，左侧显示今日消耗，右侧显示可用额度。仅使用有效的网关快照，当日较早的余额和消耗分别标注缓存，悬停显示各自最早采样时间。渠道和网关各自按完整账号集合汇总，余额要求读数齐全且同单位。同名积分仅按面值相加，异构单位不换算。消耗只合计同单位的实际样本，部分覆盖、当日中途开始、发生重置或消耗缓存时标为今日已记录。未知渠道单列，同站余额总额仍按完整且同单位的账号计算。历史回填不读取额度。

### workbuddy2api-panel 账户与用量（IMPLEMENTED）

**目标与基线**

按 REQUIREMENT 4.2、4.4、AC-012/015/036～039，现有 `workbuddy2api` 供应商切换到新面板，保留父网关配置、子账户只读投影和积分单位。移除进程累计和差分，不采集请求日志。

**接口依据（VERIFIED，仅源码）**

核对 `misakano7545/workbuddy2api-panel` 提交 `da0c8b3351d91511259e7c34c4ac59660ac89c42`。路由和鉴权见 `internal/server/handler.go`、`internal/panel/panel.go`，账户见 `internal/pool/{entry,state}.go`，统计见 `internal/usage/usage.go` 的 `Add`、`SnapshotWindow`、`Rollup` 和 `usage_test.go`。实际部署版本、反代放行范围、时区和数据保留情况未实测。

| 只读请求 | Relay 处理 |
|---|---|
| `GET /healthz` | 测活、保存验证时不带密钥。200 或 503 均须核实 `service=workbuddy2api`，再验证状态接口。暂不可调度、空池均可查看。拒绝错误服务及 HTML 登录页。 |
| `GET /status` | 必需。读取 `accounts` 和顶层 `credits`。面板 `/panel/api/overview` 同样取自 `Pool.List()`，无需重复获取账号。 |
| `GET /panel/api/usage?from=…&to=…` | 可选。显式 Unix 秒区间，每次只取一个窗口。日、月、历史均使用该接口。该版本没有注册 `/v1/stats`，移除旧请求和差分逻辑。 |

`WorkBuddy2APIAdapter` 复用 `workbuddyOrigin`、本机网关 API Key、无缓存请求和同源保护。用户粘贴 `/panel/` 或 `/v1` 地址后只保留 origin，固定根路径。后两项使用同一 Bearer，密钥可能有管理权限，Relay 仅允许上述 GET，在 `ProviderRedirectPolicy` 为网关请求限制每跳沿用原路径与查询，不影响其他供应商。仅 loopback 允许 HTTP，不读取浏览器凭据，不访问配置、账号导出、请求归档、对话、刷新余额或强制落盘接口。只解码白名单字段，原始错误、备注、响应和密钥不进业务文件、诊断或日志。

#### 账户身份、余额与状态

- `ProviderSubAccountSnapshot` 保持父 UUID + `uid` 标识，昵称为空显示 UID，`realm` 用于区分 cn/global。昵称或排序变化不换身份。缺失账户列表、空白或重复 UID 拒绝整份状态，保留上次快照。确认的空数组保留父入口。详情按需展示域、总额度及最近到期时间与剩余积分（`credits_earliest_expiry/credits_earliest_remaining`），忽略无效时间和未知额度。
- 子账户可用量取 `credits`，总额度取正的 `credits_total`。停用号可用为 0，`credits_raw` 仅为历史快照。暂停选号仍可有积分。父网关取 `credits.available`，与非空、完整子项核对，不加 `snapshot` 或 `quota`。上游分别读取列表与汇总，若缺项或不一致，显示有效子项并标记部分可用，站点总数留空，下一轮重取。Relay 读取时间不代表上游余额刚刚刷新。
- `RelayStore.makeSubAccountModel` 优先展示父停用或读取失败，随后为受限/需重新登录/已停用（`auth_state=restricted/reauth/disabled` 或 `disabled`）、达到日限额/触发保留积分（`daily_credit_capped/reserve_blocked`）、冷却、连续失败、会话异常/续期失效（`session_dead/renew_dead`）。仅在子账号和网关均无异常时，暂停选号（`paused`）显示为中性状态。折叠详情保留并发状态和有效到期时间。移除 `manual_disabled` 推断，不从自由文本判断停用原因。保留 `consecutive_fails` 的未知与显式恢复，未知认证枚举不报正常。网关同步成功不清除子账户告警。
- `daily_credit_spent/limit` 仅解释网关的 UTC+8 日限额，限额 0 表示未开启。它与本机日用量分开。余额变动可能含奖励或过期，`credit_history` 有条数限制，不用余额差、`token_usage` 或签到推算消耗与收入。

#### 用量口径

| 单次窗口的字段 | 归属与计算 |
|---|---|
| `totals` | 父网关唯一总量。请求数取 `requests`，包含重试和失败尝试，`errors` 为记录器失败数。输入、输出、总 Token 分别取 `prompt_tokens/completion_tokens/total_tokens`，不重复加缓存。统计只说明面板记录到的用量。 |
| `by_account[].key` | 按 UID 精确关联，双方均有 realm 时须一致。未命中、重复或冲突时对应子项未知，不按昵称、位置或占比分配。已移除账号仍可能计入网关历史，不由用量行创建账号。 |
| `by_model[].key` | 直接采用面板归并后的模型名及同一行指标。没有 UID × 模型交叉明细。`credit_by_model` 另按域与倍率分组，不与模型行拼接。各维度和 `series` 均是同一批数据的不同汇总，禁止相加。 |
| `credits/credit_samples/credit_tokens` | 积分用 Decimal。请求存在而样本为 0 或缺失时积分未知，有样本的 0 为实测零。样本少于尝试数时仅展示“已记录”积分及样本覆盖，首页不报完整合计。积分/百万按面板公式 `credits × 1_000_000 / credit_tokens`，仅在有样本且分母为正时显示。不可用全部 Token 替代。 |
| `cache_hit_tokens/cache_miss_tokens` | 用命中数除以两者之和，分母为零或缺项时未知。命中 0、未命中为正时为 0%。上游 `cache_hit_rate` 已是百分数且可能省略零值，Relay 格式器接收 0～1 的比例。 |

验证非负数、溢出、样本数与错误数不超过请求数。缺项保留未知。非法总量或格式错误拒绝该用量窗口，状态独立更新。区分未提供模型、已知空表与有行但缺积分。非零请求却返回空模型表、重复模型键或行合计与总数矛盾时标记明细不完整，不展示全量占比。

#### 时间窗口、刷新和写入

1. 按 REQUIREMENT 第 5 节冻结本次本机日历和采集时刻。今天和本月分别从当日、当月起点到采集时刻，起点相同只查一次。历史日取当天起点到下一自然日起点减 1 秒，按日历推进，覆盖夏令时。校验 `window_from/window_to` 的 RFC3339 绝对时刻与请求一致，上游忽略非法参数时不能误收默认 72 小时。跨午夜返回的快照按原窗口归档，失效的今日/月值不沿用。
2. 上游按服务器本地小时或日桶的**起点**做闭区间筛选，显式窗口内各维度均已聚合。近 90 天通常为小时桶，桶数压力可提前折日。用回显偏移及 `series.scope/t` 检查边界，跨界粗桶、非整点错位或时区无法判定时按部分覆盖处理，不拆桶。无时区的 `since` 仅为全库最早桶，不能证明连续覆盖。空窗口可显示“无记录”，无覆盖证据的空日、`since` 之前的日期不补零。面板后台定期写 `usage.json`，重启可能丢失未落盘记录。`failed_flushes/last_error` 仅投影保存异常，禁止显示原文或把空库当作历史归零。
3. `AccountService` 测活不写入。新增时复用今日快照，预取前 6 个已结束日期，与首快照、今日及账户一起 `commitNewAccount`。统计不可用则跳过相应查询，历史批次失败整批放弃，仍可保存已验证账户。取消与凭据补偿沿用第 3 节。
4. `RefreshCoordinator.performRefresh` 依次读状态、今日、本月。今日为截至采集时刻的绝对值，重复刷新按父 UUID + 日起点替换，月窗口仅更新快照。沿用提交前账户与订阅复核、`commitRefresh` 同次提交。跨天前最后一次刷新可能遗漏尾段，未复核的昨日只算截至当时的记录，首次跨日刷新成功后复用单日历史查询补查昨日，不在每次刷新重扫整月各日。
5. 在编辑页开放 `historyBackfillControls`，与预算输入分离。未保存的地址或密钥变更、停用和回填期间禁止发起。调整 `startHistoryBackfill` 供应商限制，沿用 `fetchHistoryDay`、`fetchDailyUsage` 和现有请求许可。近 7/30 日包含今天，只查前 6/29 天。每个已结束日期一次请求，一次取得网关、各 UID 和模型，跨日总表无法还原每天的各维度。逐日串行、显示进度、可取消。去掉网关路径的非空 `spend` 门槛，按实际取得的用量和可用积分天数分别说明覆盖。整批复核来源、日期和账户版本后一次 `commitDailyUsage`。补昨日与手动回填重叠时合并或排队，旧结果不得覆盖新记录。
6. 状态请求失败按原健康流程保留上次完整快照。统计接口单独出现 401/403、404/501、超时、5xx、非 JSON 或窗口错误时保留新状态和可用积分，标明对应统计不可用。今日成功、月失败仍写今日。已取得的同月用量保留原时间并标为缓存，跨月不复用。今日失败不覆盖日记录，旧值带原时间标记为缓存。在适配器与协调器间传递可选请求的脱敏错误类别，遇 429 同步登记调度器和历史请求的同源冷却，停止后续请求并遵守 `Retry-After`。取消始终向上传递。显式回填任一请求失败或取消均不落半批。已存非空窗口遇到异常回退或空库时保留原记录并提示核对，不将新旧数相加。

#### 存储与展示入口

- `WorkBuddyReport.healthMessage` 保留用量接口失败、记录回退、保存异常和今日覆盖不足。适配器和缓存展示共用账户健康判断，非空网关还须核实可用积分。仅月窗口 `partial` 时，保留该标记与已记录值，`AccountDetailView` 在本月积分下提示“本月数据不完整”，跨月不沿用。网关、正常子账户、菜单栏与测活不因此告警。子账户自身异常、缓存过期和积分样本说明沿用原规则。无需变更存储格式。
- `WorkBuddyUsage.swift` 用同一种积分用量结构表达窗口总计、按 UID 合计、按模型合计，保留请求/失败、Token、缓存计数、积分、样本数、样本 Token、覆盖和窗口时间。用量快照保存今日和当月，月窗口仅保留网关与 UID 合计。`CreditMetrics.available/consumedToday` 从已核实值投影，`earnedToday` 无来源时为空。能力按实际成功维度声明，货币 `balance/todaySpend/monthSpend` 均为空。
- `DailyUsageRecord` 增加网关日用量字段，每父账户每天一条，嵌入该日各 UID 和网关模型聚合。货币 `spend` 留空，积分不包装成 `MoneyValue`。只保留必要聚合，不在历史复制昵称、原始状态或请求。同步合并、备份校验和恢复按整个日记录处理，校验供应商、父 ID、窗口及键唯一性。换址、删除与保留期裁剪随父账户生效。货币汇总、菜单栏、预算和通知排除积分。`DataTransferService` 按供应商过滤货币 CSV，避免把网关记录导成未知货币消费。保留 Pipio/DeepSeek 规则。
- 启动或重试打开成功后走已有自动刷新。停用账户不采集。网关缺少面板快照用量及历史时，首次成功获取日、月用量并提交后，沿用新建账户的 7 日范围补查前 6 天。网络失败不回滚账户配置，显式回填仍可补查 7/30 日。
- `ProviderKind.displayName` 由 `WordBuddy2Api` 改为 `WorkBuddy2API Panel`，保留枚举原值。添加/编辑沿用地址和密钥。测活分别反馈账户可读与用量能力。`RelayStore.makeAccountModel/makeSubAccountModel` 补齐父子积分投影。`MainPopoverView` 右侧保留可用积分，左侧第二行按当前窗口和各自的扣费样本展示积分。`CreditDashboardTotal` 分开传递实测值和完整性，部分覆盖显示“今日已记录”，悬停与辅助文本展示样本数或窗口提示。无样本、UID 缺失、区域冲突、过期及刷新失败时保持未知。站点按网关总量展示，`creditTotal` 不再累加子行。同一 origin 配置多次时，按站点取最近一次有效的网关总量一次，冲突或过期则提示未知。搜索、隐藏金额、辅助文本与空池入口沿用原规则。
- `RelayStore.accountDetail`、`DailyModelUsageService`、`HistoryCoverage` 和 `AccountDetailView` 按父 ID 取日记录，子账户再按 UID 取数。仪表显示可用、今日与本月已记录积分。近 7 日积分趋势缺日断开，部分样本注明覆盖。点选后请求与 Token 跟随该日和当前账户，顶部今日/月度不变。悬停查看失败、输入输出及缓存计数。子账户右键菜单可打开所属网关详情。没有子项时不借父合计。跨日或所选日期移出窗口后回到今天。
- `ModelAnalysisPanel` 使用日积分范围。网关详情标“网关全部账户 · 日期”，从父日记录取模型。子账户的 `showsModelUsage` 为假，详情数据不返回网关模型，视图不显示模型区、菜单或空状态。沿用五列、排序、Top 5、悬停与辅助操作，末两列为积分/百万、当日积分。`ModelAnalysisService` 按积分样本分母计算，缺少可比完整积分时不显示占比。保留现有窗口尺寸、材质、状态折叠区与导航，不加常驻筛选器。

#### 验收范围（真实环境 NOT_EXECUTED）

| 检查入口 | 新面板预期 |
|---|---|
| `WorkBuddy2APIContractChecks`、重定向专项 | 只发白名单 GET，校验 Bearer 范围、空池 503、UID 重复、停用后 raw 仍有值、暂停号有余额、认证异常和恢复。状态成功但用量 403/404/429 时区分原因，不丢余额或泄漏原始响应。 |
| `RefreshSchedulingChecks`、`HistoryBackfillChecks` | 昨日结束秒和今日零点各计一次，覆盖跨月、夏令时、服务器错位、折日、回显缺失、重启和离线补查。同日 2 → 5 → 5 最终为 5。断网、取消、换址或提交失败无半批。 |
| `AccountDetailRefreshChecks`、`SiteAccountGroupChecks`、模型回归 | 双网关同 UID、同名不同 UID、已移除 UID 和父子切换互不串数。3 次尝试、2 个积分样本、总 Token 2000、样本 Token 1000、积分 0.5 时显示部分覆盖，单价 500 积分/百万。缓存命中 1、未命中 3 显示 25%。另测无样本、实测零、空表与未知。 |
| 存储、同步和导出回归 | 当前格式原子写入及重开、恢复、同日替换与换址清理。本地 schema 2 与未知版本拒绝打开和损坏库恢复，原件内容不变。积分不进入金额汇总或 CSV 金额列。 |
| 真实环境 | 在同一反代、时区和相同查询区间对比面板用量页的网关、两名子账户与模型行，核对空日和已结束历史日。实际菜单栏验证日期联动、范围标签和脱敏。无需触发模型调用或远端管理操作。 |

按第 11 节运行离线回归（含 wb2api 契约）、契约脚本、重定向专项及 GUI 编译。真实对账前核对目标部署的接口可达性，若面板仅在子路径开放或需额外认证，标记 `NEEDS_CONFIRMATION`，不扩大凭据发送范围。

建议同步更新 AI_CONTEXT 的长期事实，包括本地库仅支持 schema 3、同步与备份 schema 2、面板只读接口、UID 合计及随趋势日期切换的网关模型。

## 7. 同步、导入导出与备份

### iCloud 文件同步

- 文件名 `relay-sync-v1.json`，仅存非秘密账户配置、设置、聚合历史和 tombstone。
- 逻辑目录为 `iCloud Drive/Documents/Relay`（中文“文稿/Relay”）；首次启用由系统选择器确认实际目录，保存 security-scoped bookmark，不拼接 Mobile Documents 或本地化路径。同步书签可解析且 stale 时尝试续写；无法解析/访问时重新授权，不改用猜测目录。备份书签的 stale 拒绝策略另见本机备份节。
- `SyncFileWorker` 在后台准备和编码，`NSFileCoordinator` 负责读写；本地版本改变时 compare-and-swap，冲突候选保留。
- 首次启用先导入再写出，避免空本地库覆盖云端；关闭同步只停止读写，不删除本地数据。
- `NSFileCoordinator` 失败或未调用 accessor 时拒绝操作，没有直接写入回退；冲突报告冻结候选，用户明确选择后应用，候选副本不会自动删除。
- 冲突处理先复核报告中的本机和远端候选，再按用户选择采用本机、最新远端候选或报告中的合并结果，不对选定版本再次按时间合并。提交前检查本机基线，异步写回前复查远端文件。若本机已提交但远端写入失败，刷新本机显示并重新取得报告，旧决定不可重放。
- 普通合并先确定账户，再从供应商与 `siteOrigin` 匹配的来源挑选快照及日记录。汇率缓存也按账户 ID 和目的地隔离。相同目的地保留本机 credentialReference；新设备、供应商或 origin 改变使用新引用。本机引用不参与同秒裁决，写出时改为账户 UUID 并关闭同步开关。bookmark、同步授权和通知去重不跨设备传递。

### 配置和 CSV

配置导出采用白名单字段；导入先检查格式、版本、大小、账号数量、地址、预算和敏感字段，再生成预览，确认后在存储层 compare-and-swap 应用。CSV 过滤账户/日期范围，保留原币种和未知状态，并转义危险公式前缀。文件上限 20 MiB、账户 1000、备份历史 200000；导入不删除未列出的本机账户，恢复替换完整非秘密数据。

`RelayStore.applyTransferredData` 阻止账户写入，取消刷新并等待在途同步，再复查预览内容；先创建当前数据备份，成功后原子替换。相同 ID/供应商/origin 保留本机凭据映射；目标改变清除旧快照/历史并分配新引用。导入/恢复保持本机同步开关，结束后恢复定时刷新，不立即强制上传。

### 本机备份

备份创建、摘要、列表/恢复及重试搬移位于同步页；目录选择、恢复默认和搬移重新授权集中于快捷键页。原搬移、校验、书签和失败保护不变。

同步页「备份列表与目录」将路径和右侧「打开目录」按钮放在同一行，路径采用单行中间截断及系统悬停提示显示全文，不展开页面；「导出 CSV」起止日期使用同一行原生日期输入控件，保持现有紧凑窗口和导出筛选逻辑。

`LocalBackupService` 是共享 actor，自动/手动/恢复前备份和目录迁移串行执行。运行期间每日按本机日历检查备份，正常创建保留最近 5 份；默认位于 `~/Library/Application Support/Relay/Backups`。

它只处理 `relay-backup-*.json` 普通文件，不读取凭据。所选父目录内的 `RelayBackups` 子目录获得私有权限；父目录、无关文件和凭据目录不改权限。

目录切换流程：

```text
选择/恢复默认目录
  → 验证父目录、bookmark、目标子目录和可写性
  → 读取源目录全部 Relay 备份
  → 复制到目标并保留新副本修改日期，核对字节和源文件集合
  → 校验成功后提交新 bookmark/路径
  → 再删除已核验旧原件
```

复制或验证失败仅清理仍经双方校验的本次副本并保留旧设置；不匹配副本保留为待处理，不能盲删；同名不同内容拒绝覆盖；删除失败保留两处有效副本并返回清理警告；迁移阶段不执行五代保留裁剪。列表与恢复预览使用 `yyyyMMdd` 主日期和 `HH:mm:ss` 次要时间。备份文件名仍为 `relay-backup-<Unix秒>-<UUID>.json`，无需重命名旧文件；固定 POSIX locale、公历、本机时区，DateFormatter 用 `yyyyMMdd` 而非周年份 `YYYY`。

列表只展示可解码备份，日期目前取文件修改时间（创建时设为备份时间，搬移新副本时保留）；外部改写修改时间可能影响排序与显示，不声称存在独立的不可变日期索引。所选路径拒绝非目录、符号链接及凭据目录/祖先/子目录；不修改用户父目录权限。

同目录重选只续授权；旧 bookmark 无效时先重新授权原目录，不能静默猜测源数据。迁移不是跨目录单次原子事务；本机清单支持重启后复核清理，中断仍可能留下双副本，不据普通回归声称断电恢复。

## 8. UI 与错误

### 8.1 原生界面与交互（IMPLEMENTED，实际菜单栏与辅助功能待验收）

保留已确认的首页与驾驶舱结构，用控件层级、间距和即时反馈区分操作，不增加常驻说明栏。本次调整 SwiftUI 展示、AppKit 窗口承载与验证夹具；沿用 `RelayStore` 的账户、统计和状态投影，不改生产窗口尺寸、供应商请求、同步、持久化或备份逻辑。

**macOS 27 Liquid Glass（AC-020/033）**：首页和辅助页共用无边框 `RelayPanelWindow`（非不透明窗口、背景全透明）。首页不用自带底材与箭头的 `NSPopover`。面板以菜单栏按钮的屏幕坐标定位，限制在当前屏幕的可见区域；首页跟随按钮位置和宽度变化。页面切换尽量保留左上角，隐藏只移出屏幕，重新显示复用原宿主。固定尺寸由窗口管理，避免首次 SwiftUI 布局前按零尺寸定位。

- 页面和内部 sheet 共用 `relayPanelSurface`。仅在面板背景使用 `glassEffect(.clear, in:)`；`ultraThinMaterial` 模糊后方窗口文字，深浅外观分别以低强度明暗调整保护前景对比度。不降低整个窗口或文字的透明度。内部 sheet 的外层仍由系统管理。
- 圆角玻璃背景位于控件后方，参与鼠标命中但不参与辅助导航。页头、边距、正文与底部留白点击不得穿透或收起面板；透明圆角外仍属于窗外。失去应用焦点或点击外部只隐藏窗口，重开保留未提交的草稿。
- 消费摘要、详情仪表、分组和输入框不再用不透明白卡遮住玻璃，改用低强度语义填色与轮廓。分页选中项沿用单个可打断的指示器；按下立即反馈，加载时保留标签占位。批量操作栏在列表下方独占原有空间，避免行文字从下方透出。控件和卡片不再各自叠加玻璃。
- 减少透明度或增强对比度时使用实色与明确边框；减少动态效果时保留静态反馈，不缩放或移动指示器。切换材质不重建表单和初始响应者。窗口尺寸、六个设置页、导航与关闭保护不变。
- 离线预览窗口透明，页面选择控件和预览内容分开呈现，不使用白色画布或模拟壁纸。验收时保持窗口和页面内容不变，切换后方窗口的冷暖色及高对比文字，确认同一区域随背景变化、后方文字被模糊、输入与金额仍清晰。另测浅色压黑底、深色压白底。预览不能替代实际菜单栏与系统辅助功能验收。

### 8.2 首页、详情与消费总览

首页为 320×480，主消费 32pt，在左半区居中，标签、金额和账户说明共用中心线，右半区显示真实近 7 日消费概览；概览共用 `RelaySpendSparkline`，使用单调平滑曲线、淡渐变面积和末点强调，不显示每个点的装饰圆点；任一成员缺日或无可靠汇率时该日断开，隐藏金额同时隐藏概览。普通站点为无框行，仅展开站点使用正文容器；账户行右键提供已有操作。状态与底部操作固定，账户区滚动。`SiteAccountGroup` 按供应商 + 规范化 origin 分组（小写协议/host、移除默认 80/443 端口、忽略路径/查询/用户信息）；非法地址按账户 ID 隔离，地址标签不显示秘密。组序随置顶与账户顺序；网关子账户保留所属父账户关系，无子账户数据则显示父网关入口。展开 ID 仅在视图状态保存，搜索/分组自动展开匹配行，组汇总成员不受搜索影响。站点右侧余额调用 `RelayStore.balanceTotal(forAccountIDs:)`，左侧第二行今日消耗调用 `RelayStore.todaySpendTotal(forAccountIDs:)`；展开账户采用相同位置关系。右侧余额和积分使用 `RelayNumberFormatter.compactMoney/compactDecimal`，按 1000 进制缩写并固定两位小数，四舍五入到 1000 时晋升下一单位；悬停显示完整数值，隐藏金额同时隐藏悬停和辅助文本。汇总沿用全局时钟、汇率、完整性及隐藏/停用规则；网关积分限定同站点父账户 ID，缺少有效来源时不显示总值，扣费样本不足但有实测积分时标为已记录。单账户直接进入详情，多账户原位展开后选择。首页底部移除“管理”，管理功能从右上角设置进入。所有账户操作仍调用已有业务入口。

首页每次渲染复用一份站点筛选结果。工具行计数反映匹配行，站点行显示完整成员数和汇总；同一供应商有多个站点时优先展示去除路径、查询与用户信息的地址，单个网关沿用网关名称。空库只保留底部一个添加主操作，全部隐藏时提供管理入口；刷新时底部进度与取消操作同时可见。

详情为 350×500，采用已确认的账户驾驶舱布局：14pt 水平边距、15pt 账户名与紧凑健康标签；一个淡强调色仪表区展示左侧 32pt 今日消费及有效的较昨日比较，右侧 54pt 月预算环，下排 15pt 余额/月消费分别居中。预算环复用 `BudgetService.progress`，传入展示时间和供应商日历，未设/未知/跨月/混币种保留明确状态；超预算环形弧线封顶但文字显示实际比例并变为橙色，完整预算、剩余/超出和缓存状态在悬停与辅助文本中提供。移除详情顶部重复的迷你趋势，仅保留近 7 日主图；其后请求与 Token 同行，模型五列紧凑排列、数字右对齐，排序与 Top 5 放入同一轻量菜单。预算说明仍在模型后折叠，长列表、异常和展开内容可滚动。workbuddy2api 仪表使用独立积分，不渲染货币或预算环，仅网关展示所选日模型，子账户只读状态折叠区紧随请求与 Token。详情不设置独立底栏，页头保留返回与官网入口，身份行第一行显示账户名称、第二行显示供应商与站点，并显示刷新和异常状态；子账户详情只读显示网关提供的状态。

消费总览从共享缓存读取全部已保留历史，再按各供应商日历筛选本月/上月及同期，不以最近 30 条截断月份。详情请求指标标明 Pipio 账户累计、DeepSeek 当月或网关所选日尝试数；日 Token 为所选日期已获取模型的合计，任一模型缺数、非法或溢出时保持未知，网关及子账户直接使用所选日对应的总 Token。

点击首页“今日消费”打开 320×480 的 `ConsumptionOverviewView`，通过页头返回首页。顶部用分段控件切换当日（默认）和月度；分组与账户行按需加载，长名称与多币种金额横向放不下时改为上下排列。原币、覆盖与环比规则不变。

`AccountDetailView` 将同一批日记录、展示日期和供应商日历交给 `AdaptiveLineChart`。`AdaptiveChartTimeline` 以展示日为第 7 格，按自然日计算位置，不按固定 24 小时或显示字符串推算。缺日留空且折线和填充都断开；孤立的已知点（含零）仍显示。点击、连续拖动与反向拖动只选择最近的已知点，同一记录不重复回调。键盘与辅助调整按已知记录前后移动；选中记录移出窗口后清空选择，日模型回到当天。

### 8.3 表单、设置与窗口状态

添加、编辑和设置均按 AC-020 固定为 320×480，超出内容滚动，不靠增高窗口容纳。它们与详情、消费总览共用 `RelayPageHeader`；添加、编辑与设置保留 `RelayPageFooter` 的内缩分隔线和必要操作。添加页并排放名称与供应商、Pipio 地址与 User ID；编辑页并排放名称与低余额阈值；分组与置顶、预算与币种各自同排。测试、取消、完成用文字按钮，保存为主按钮。

`RelayFormFeedback` 将测试结果或保存错误放在固定操作区上方，错误优先，超过 72pt 的内容独立滚动。添加页测试和保存复用业务层缺项提示，不因名称为空静默禁用保存；修改输入后清除上次测试反馈。六页设置共用分组、控件和单一选中指示器，折叠不隐藏处理中或错误状态。AppKit 主机与 SwiftUI 根视图同尺寸，辅助窗口锚定首页，不重复叠加材质。显式关闭返回首页，外部隐藏保留输入，保存失败留原页，沿用未保存确认和退出保护。

设置窗口保留打开时的基线，导入或恢复后重置。关闭时 `RelayStore.settingsToSave` 比较基线、草稿和最新仓库值：未改动不写入，改动不同字段时只应用本机变更，同一字段被改成不同值时拒绝保存并提示重新核对。未编辑的刷新间隔保留原秒数，避免仅因关闭窗口触发旧保留期裁剪。外观等即时生效的本机偏好不进入此草稿。

`relayPanelSurface` 嵌入 `RelayInitialFocusView` 中性响应者，页面装入窗口时设置初始焦点；设置切换分页重新安装中性响应者，窗口展示后同步确认初始响应者，不用延迟回调抢走用户点击后的焦点。文本框与图表保留点击、Tab 和辅助功能选择能力；图表初始选择为 nil，只在用户操作时回传。

`AdaptiveLineChart` 在趋势较密时限制标签，保留选中点、键盘和辅助功能描述；缺日继续使用未知语义。驾驶舱使用 `AdaptiveLineChart.isCompact`：默认只标注末点，点选后在图内标注所选日期/金额，不新增读数行或改变图高；其余使用方继续保留原有固定读数行与稀疏极值标注；使用 `focusEffectDisabled` 关闭系统外围蓝色焦点框，以点和读数反馈选择，仍保留点击、拖动、键盘与辅助选择。曲线使用单调插值，避免在数据点间出现额外峰值。

页面按实际场景区分 Loading、Empty、Refreshing、Partial、Stale、Error、Success。典型错误包括凭据失效、权限不足、限流、网络、响应不兼容、本地存储不可用、bookmark 失效、同步冲突、配置冲突和备份迁移冲突。

显示规则：未知/未支持不显示 0；今日不完整时隐藏今日总消费；同步或供应商失败时保留本地可用数据；目录迁移清理失败明确显示未清理文件数。

### 8.4 应用图标「接力」（IMPLEMENTED，静态 ICNS）

[透明标志](../assets/icons/Relay-Glass/Relay.svg) 用三段等宽圆头笔画构成 R。左侧的青色短柱代表用量，右侧蓝色弧线与紫色斜笔在交接处叠色。以留白代替旧图标的金属外圈和辐条，缩小到 16、32 像素时仍需能分开短柱与弧线。菜单栏继续用单色状态符号，不改 Dock 显示策略。

正式应用采用[默认外观](../assets/icons/Relay-Glass/Relay-Default.png)，母图为 `Resources/AppIcon.png`，发布资源为 `Resources/AppIcon.icns`。DMG 从同一 ICNS 提取精简图标（见第 10 节）。菜单栏默认仍显示单色闪电，刷新和告警符号不变。

[深色稿](../assets/icons/Relay-Glass/Relay-Dark.png)与[分层 SVG](../assets/icons/Relay-Glass/Layers/) 仅是设计资源，不随应用分发。当前打包方式不自动切换深色稿，也不提供原生动态玻璃效果。后续若使用 Icon Composer，按 Return、Arc、Meter 从后向前原位叠放，并另行验证清透、着色外观和打包链路。

## 9. 安全设计

- 凭据持久化只进入 `FileCredentialStore`；输入草稿和请求内存是临时生命周期，不进入业务 JSON 或日志。
- JSON 编码前使用非秘密投影；导入、同步、备份和诊断均禁止凭据字段。
- Authorization、Pipio-User、Cookie、Token、userToken 和原始响应不进入日志。
- 供应商请求默认使用 HTTPS。workbuddy2api 与 Agent2API 仅对 `localhost`、`127.0.0.1`、`::1` 保留 loopback HTTP 例外；局域网、公网及其他非 loopback HTTP 地址必须拒绝。代码负责校验站点和输入；不安全证书与跨 origin 认证转发是安全验收要求。供应商请求使用独立同来源重定向 delegate；下载白名单测试不能代替本项。
- 当前普通文件凭据不等同于 Keychain；不声称具备硬件保护。

## 10. 更新与发布

`UpdateService` 先绑定固定仓库的 Release tag/版本/准确 DMG 或 ZIP 文件名，下载前重新读取该 tag 元数据。优先用资产 `sha256:` digest，否则读取同版本 checksum；缺失、畸形、重复、版本不符、大小不符均拒绝。临时下载通过独立重定向策略限定 GitHub/CDN 路径，验证成功后移入 Downloads 且不覆盖已有文件，失败清理暂存。只下载，不解包替换自身。

GitHub REST API 明确返回 403 限流或 429 时，记录 `Retry-After`（秒数或 HTTP 日期）/`X-RateLimit-Reset` 冷却期，缺失时至少等待 60 秒再访问 API；期间检查与下载走同仓库公开 Release 路径。检查用 HEAD `/releases/latest`，重定向只允许固定仓库的正式语义版本 tag 页面，再读取该 tag 下版本化 checksum 确认安装包及 SHA-256。已安装版本无需请求 checksum。下载前重新读取已选 tag 的 checksum，不跟随新的 latest；checksum 缺失/畸形或包摘要不符继续拒绝。普通 403、网络错误、错误来源及畸形 API 元数据不触发此回退；公开路径网络错误仍保留具体诊断。回退缺少 API 文件长度元数据时依靠必需的完整文件 SHA-256 校验。

`.github/workflows/build.yml` 定义 main/tag 发布：回归、契约、GUI build-only、打包、checksum 复核、上传 ZIP/DMG/metadata/checksum，再创建 Release；PR 构建不等于发布。使用 ad-hoc、手动 Gatekeeper 放行，不采用 Developer ID/公证。SHA-256 不认证发布者身份；更详细流程见 [CI_RELEASE](CI_RELEASE.md)。

只打包 macOS 27 的 Apple Silicon 单架构版本。Release 使用 `-Osize`，仅在签名前对应用包内的可执行副本执行 `strip -S -x`，不改 SwiftPM 原始二进制或 dSYM。打包脚本要求 `lipo -archs` 结果恰为 `arm64`，签名验证通过后才制作 ZIP 和 ULMO（LZMA）DMG。两种格式分发同一份应用，不生成通用包或 Intel 包。

应用保留完整的 `Resources/AppIcon.icns`。为避免 DMG 文件图标重复携带最大尺寸，`scripts/set-dmg-icon.swift` 用 `iconutil` 提取同一图标的 16、32、128、256 pt 普通和 Retina 版本，嵌入 UDIF 的 `icns/-16455` 资源。脚本读回比对精简图标字节并核对原有磁盘资源，失败拒绝继续。图标嵌入发生在最终 checksum 之前，不修改已签名的应用包，不依赖 Finder 扩展属性。`scripts/test-dmg-icon.sh` 验证仅复制数据字节后的图标尺寸与来源、映像完整性和非法输入保护；Finder 实际展示及真实发布下载仍须对应环境验收。

## 11. 验证设计

离线测试采用独立 Swift 脚本和临时 fixture，不使用真实供应商凭据：

- `scripts/test-regressions.sh`：业务、刷新、存储、同步、账户偏好/排序、备份、历史、预算、模型和图表回归。
- `scripts/test-account-ordering.sh`：完整 ID 集合校验、旧排序稳定性、单次写入、失败/CAS 保留、元数据隔离、置顶优先、配置/备份/同步载荷兼容及落盘重开；不代替真实上下移按钮交互验收。
- `scripts/test-contracts.sh`：DeepSeek 用量、快捷键、同步冲突和 GUI 会话保护。
- `scripts/test-window-navigation.sh --build-only`：编译 GUI 导航检查，不操作 WindowServer。
- `swift build`：SwiftPM 应用构建；本机已核实的隔离 HOME/缓存/MacOSX26.5 SDK 命令见 AI_CONTEXT；部署目标仍为 macOS 27，发布 runner 配置为 xcode-27。
- `git diff --check`：文档和代码格式检查。

验证状态按证据使用：`IMPLEMENTED` 表示已有代码，`VERIFIED` 只表示对应检查在指定提交/环境通过，`NOT_EXECUTED` 表示目标验收未执行，`PROPOSED` 表示候选方案，`NEEDS_CONFIRMATION` 表示需求冲突待决定。代码存在、fixture 通过和 GUI 编译都不能代替真实 GUI、供应商、iCloud 双 Mac、发布资产或安装验收。

| 验收范围 | 现有验证入口/夹具 | 证据限制 |
|---|---|---|
| 账户与表单（AC-001/002/005/008/014） | `AccountFeedbackChecks`、`AccountFormPreferencesChecks`、`UnfinishedFeatureChecks`、`RegressionChecks` | 覆盖验证中删除、写入中停用、换址、重启重试、阈值与设置并发；不代替真实表单操作 |
| 刷新与故障（AC-003/009/010/011） | `RefreshSchedulingChecks`、`StorageRecoveryChecks`、`RegressionChecks` | 不代替真实睡眠唤醒、网络及供应商对账 |
| 历史/预算/模型（AC-004/006/012/013/015） | `HistoryBackfillChecks`、`ProductFeatureChecks`、`PipioDashboardContractChecks` | fixture 统计不等于官网真实账单对账或系统通知体验 |
| WorkBuddy2API Panel（AC-012/015/036～039） | `WorkBuddy2APIContractChecks`、`SiteAccountGroupChecks`、`AccountDetailRefreshChecks`、`scripts/test-provider-redirects.sh` | 用合成响应验证身份、状态、时间窗口、回填、积分与模型归属。真实部署对账另行验收。 |
| 迁移/备份（AC-016/017/018） | `DataTransferChecks`、`TransferIntegrationChecks`、`BackupMigrationChecks` | 此三组检查不含真实目录选择器及断电；子进程中断由 StrengtheningChecks 单列验证 |
| 备份日期/导航（AC-019/020） | GUI build-only，`WindowNavigationContractChecks` 的实际运行需图形会话 | 日期专门行为检查和真实界面验收尚未执行 |
| 同步（AC-007/021） | `SyncSafetyChecks`、`SyncConflictContractTests`、双机 fixture 脚本 | 对照三种决策、过期报告、部分写入和文件回读；不证明真实 iCloud 下载、冲突或第二台 Mac |
| 更新（AC-022） | `UpdateIntegrityChecks`、`test-update-integrity.sh` | 不证明当前 Release 已发布、可安装或完成升级 |

本轮新增 `AdaptiveLineChartChecks` 的缺日、孤立零值、首尾空位和夏令时用例；`WindowNavigationContractChecks` 增加首页和五条辅助路由的尺寸断言。`bash scripts/preview-ui.sh --run` 仅用于有图形会话的 Mac，可在原尺寸预览切换外观、消费总览和含未知消费的示例账户。手工验收重点（NOT_EXECUTED）：

- AC-006/036：首页搜索、分组切换和快速展开/收起时核对匹配数与完整站点总计；隐藏金额后检查趋势、悬停和辅助读数，缺数与真实零分开验证。
- AC-012/015/020：在“实验账户”跨缺日快速往返拖动、重复选择、Tab 后用方向键与 VoiceOver 调整。核对图高不变、日模型联动、子账户合计及其详情不显示网关模型，验证网关详情仍可查看模型；检查长名称、大金额与五列表头对齐。
- AC-020/033：逐页检查初始焦点与主动聚焦、六页快速切换、长表单失败提示、保存失败重试和未保存关闭保护。浅/深外观下分别开启减少动态效果、减少透明度、增强对比度，检查按钮反馈、焦点与边框。

以下既有执行记录属于 UI 重构前的历史基线，不作为本次 Apple Design 界面的验收证据。

基于 HEAD `2b4a117` 的前次工作区记录显示，新增 `StrengtheningChecks` 关联 AC-023～AC-032；当时完整离线回归、三个契约、GUI build-only、SwiftPM 构建和本机重定向专项通过。备份重新创建服务后重试已由 fixture 覆盖，子进程强制退出在复制与清理阶段另有检查；真实断电和原生目录授权仍未验收。

该历史版本的日模型回归覆盖当时的 JSON 解码、日期/账户隔离、空与未知、DeepSeek 日模型与月度总量分离、Pipio 历史看板可选失败和回填提交后模型保留，不代表当前接受旧格式。界面焦点与五列布局需要原生图形会话验收；`WindowNavigationContractChecks` 已增加初始中性响应者检查，build-only 不代替运行。

专项运行入口 `scripts/test-provider-redirects.sh` 用两个本机回环服务器验证生产 URLSession 的同来源认证和跨端口/多跳/方法变化保护，不连接真实供应商，不证明供应商 HTTPS 实机对账。系统通知和原生目录选择仍需实际应用环境。

## 12. 当前决策

| 编号 | 决策 |
|---|---|
| D-001 | 原生 SwiftUI/AppKit 单体应用，不引入自建后端。 |
| D-002 | 供应商适配器输出统一领域模型，UI 不直接处理供应商 JSON。 |
| D-003 | 凭据与业务/同步数据分离；使用私有文件而非 Keychain。 |
| D-004 | Pipio 管理 API `/api` 与模型 API `/v1` 分开；不混用令牌。 |
| D-005 | iCloud 使用普通文件，不使用 CloudKit Container；冲突保留候选。 |
| D-006 | Bundle ID `cloud.dinghao.relay`，GitHub Releases + ad-hoc，手动安装；不使用 Developer ID/公证。 |
| D-007 | 默认刷新 5 分钟、汇率 7 天、历史 1 年、低余额 20；未知今日消费不展示。 |
| D-008 | Carbon 全局快捷键运行时与 AppKit 面板控制分离，事务注册/回滚，本机保存。 |
| D-009 | DeepSeek 官方余额与用户手动提供的可选平台历史分开，历史/月份使用 UTC+8。 |
| D-010 | iCloud 冲突生成不可变报告，暂停自动写回，用户决定后应用，保留候选。 |
| D-011 | 离线、编译、真实 GUI、双 Mac、供应商和发布分别验收，不以 fixture 替代实机。 |
| D-012 | 当前 JSON repository；SwiftData 只保留未来替换空间。 |
| D-013 | 预算、分组、置顶归入账户表单；搜索位于账号标题右侧。 |
| D-014 | 备份目录切换按复制、校验、提交、清理；固定日期 `yyyyMMdd`、时间 `HH:mm:ss`。 |
| D-015 | workbuddy2api 维持只读监控；不提供子账户远端启停。Relay 账户启用/停用只控制本机采集和列表投影。仅 loopback 地址允许 HTTP，其他 HTTP 地址拒绝。 |

## 13. 未决事项与后续入口

本轮已确认并实施 workbuddy2api 的两个边界。产品维持只读监控，不提供子账户远端启停；仅 `localhost`、`127.0.0.1`、`::1` 允许 HTTP，其他 HTTP 地址拒绝。

### 13.1 workbuddy2api 只读收敛（IMPLEMENTED）

远端管理写操作已从供应商协议、业务服务、详情页和菜单栏导航移除：

| 修改入口 | 目标 |
|---|---|
| `ProviderAdapter` | 已删除 `performSubAccountAction` 协议和默认实现，供应商适配器不再暴露管理写能力。 |
| `WorkBuddy2APIAdapter` | 验证时读取 `/healthz` 和 `/status`，刷新时读取 `/status` 和可选的 `/panel/api/usage`。 |
| `AccountService` / `RelayStore` | 已删除子账户远端启停转发入口，保留本机父账户启用/停用。 |
| `AccountDetailView` / `RelayMenuBarController` | 已移除确认弹窗、管理按钮和关联回调，保留 UID、停用、冷却、连续失败等只读状态。 |
| `AccountAddModalView` | 已删除 `admin.enabled` 管理提示，改为说明网关状态和积分为只读采集。 |
| 契约与回归测试 | 已增加“刷新不发送管理 POST”断言，保留本机 loopback HTTP、远端 HTTP 拒绝和子账户状态投影覆盖。 |

代码和契约测试已完成本次只读收敛，真实网关对账仍需对应环境验收。

### 13.2 当前新增实现（IMPLEMENTED）

用户已授权恢复与加强项及六项产品功能。复用 JSON repository 和现有页面，不新增后端、数据库或第三方依赖。

| 能力 | 修改入口与数据流 | 限制 |
|---|---|---|
| 损坏库恢复 | 首页故障提示 → `StorageRecoveryView` → `RelayStore` → `RecoverableLocalRepository` → `FileLocalRepository.recover` | 仅可读损坏库；复核原字节及备份，协调替换前保留 `relay-damaged-UUID.json`。未知版本不降级，重新分配凭据引用并关闭同步；保留或协调失败拒绝替换。 |
| 新增账户提交 | `AccountService` 准备网络数据/历史 → 保存新凭据 → `LocalRepository.commitNewAccount` | 业务数据一次提交；跨文件仍需补偿，补偿失败报告。进程中断可能留下未引用凭据，不宣称两个文件原子提交。 |
| 请求跳转 | `HTTPClient` 默认 ephemeral 会话 + `ProviderRedirectDelegate` → `ProviderRedirectPolicy` | 每跳比较原请求来源、端口、方法；跨站/降级/用户信息拒绝，同来源保留认证。loopback 例外不扩大。 |
| 搬移恢复 | `LocalBackupService` 本机 `.relay-backup-migration.json` → 同步页显式重试 | 清单含目录/bookmark/阶段/文件名/hash。目录选择和授权以私有原子文件 `.relay-backup-selection.json` 为准。UserDefaults 仅留路径供重新授权。仅剩路径时停止读写，重选同一目录后恢复。双方内容重新核验后清理，修改或授权失效保持待处理；期间暂停五代裁剪。 |
| 通知状态 | `NotificationStatusService` / `NotificationStatusPanel`，集中于快捷键分页的通知权限区 | 检查系统授权/横幅状态，固定示例测试不消费去重；展示提交失败，不声称系统接受就是已展示。 |
| 消费总览 | 首页今日总消耗卡片 → `ConsumptionOverviewView` / `ConsumptionOverviewService` | 按供应商日历、原币日记录统计当日、本月/上月及覆盖，不重复累加月快照；已结束自然日的完整同币同长度同期且上期非零才显示环比。 |
| 脱敏诊断 | 设置关于 → `DiagnosticExportPanel` → 白名单 `RelayDiagnosticReport` | 预览固定内容后主动保存，无账号名、UUID、URL、路径、原始错误或凭据，不上传；存储故障时关于页仍可用。 |
| 备份摘要 | 既有同步页 → `LocalBackupService.summary` | 有效份数、容量、最近日期与待处理状态，支持打开目录、重试及重新授权。 |
| 导入差异 | `ConfigurationDiffService` → 既有确认 sheet | 逐字段前后值、设置变化、历史清除及重填凭据提示；现有 CAS 保留，同步开关保留本机。 |
| 批量整理 | 既有账户管理 → `RelayStore.organizeAccounts` → repository 一次替换 | 仅真实父账户 ID，失败无半批；停用取消刷新，删除不并入批量操作。 |

### 13.3 验证与下一阶段

[2026-12-13 全局代码审查](verification/code-review-2026-12-13.md) 记录问题复现、修复入口及验证边界。同步决策、数据归属、并发编辑、删除清理、设置草稿、金额校验及同币种默认阈值已实现。`NEEDS_CONFIRMATION`：不同币种的新账户是否沿用相同数字，或按基准币种换算；若换算还需确定缺汇率时的处理方式。

`StrengtheningChecks` 用临时数据验证独立损坏库恢复、原件保留、过期拒绝、版本保护、单次账户提交及补偿失败、搬移清理失败后重新创建服务重试、批量状态、消费覆盖与币种隔离、导入差异、跳转策略及诊断白名单。另用子进程在复制和清理阶段直接退出、不执行回滚，验证重启后的恢复；仍不等于断电或原生目录授权验收。系统通知、目录选择和 UI 仍需图形会话；供应商真实请求和 Release 安装升级另行验收。

更多供应商需确认管理 API；OpenAI 模型接口兼容不等于账单兼容。WidgetKit 保持 `PROPOSED`/当前非目标，未建立扩展 target、App Group 和签名嵌入。

真实双 Mac 按用户决定跳过本轮，不增加阻塞，也不标通过；后续按 [双机验证说明](verification/icloud-multidevice.md) 单独记录。
