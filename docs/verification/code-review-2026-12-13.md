# Relay 全局代码审查 · 2026-12-13

**审查基线：** `main` / `c96864c` 与当时未提交的 UI 差异。审查覆盖窗口与表单、账户生命周期、刷新与供应商数据投影、本地存储、同步、导入导出与备份、更新及打包流程的关键路径，不代表逐行审计或线上验收。

## 修复结果 · 2026-12-13

3 项 P1 和 4 项 P2 已按明确范围修复并通过本地离线回归。第 7 项只对同币种应用设置值，不新增跨币种换算策略。以下结果针对当前工作区，非远端提交或实机验收。

| 问题 | 当前处理 | 已执行的离线验证 |
|---|---|---|
| P1-1 冲突决策 | 校验冻结报告，按选择直接提交；仅「接受合并结果」取报告的合并值。保留本机映射和授权，写出时不携带它们。 | [SyncSafetyChecks](../../Tests/SyncSafetyChecks.swift)：三种选择、过期报告、远端写入中断、重新确认、磁盘回读和内存仓库；[冲突契约](../../Tests/SyncConflictContractTests.swift)：保留候选。 |
| P1-2 过期编辑 | `AccountService` 跨异步操作复查原账户；`commitEdit` 要求账户仍存在且版本一致。补偿不重建已删除的凭据。 | [表单检查](../../Tests/AccountFormPreferencesChecks.swift)：验证期间删除、重开文件库；[暂停写入检查](../../Tests/UnfinishedFeatureChecks.swift)：写入期间停用、删除和取消。 |
| P1-3 站点隔离 | 先选配置，再按来源的供应商和站点过滤记录；本机网关换址时同次清除旧数据，隔离汇率缓存。 | [表单检查](../../Tests/AccountFormPreferencesChecks.swift)：换址、双向和重复合并、同站改名、旧汇率不复用。 |
| P2-4 旧设置草稿 | 未改动跳过写入，编辑过的字段与最新值做三方比较；同字段冲突不保存。 | [表单检查](../../Tests/AccountFormPreferencesChecks.swift)：未改动、异字段、同字段及 70 天前记录保留。原生关窗只编译。 |
| P2-5 阈值越界 | 表单、服务、同步合并、导入导出及备份使用相同金额范围。 | [表单检查](../../Tests/AccountFormPreferencesChecks.swift)：无效文本、负值、NaN、零、小数、上限及越界；拒绝后配置可导出、备份可回读。 |
| P2-6 删除后清理失败 | 删除、墓碑和待清理引用同次落盘。清理失败刷新列表，重启后可从设置「账户」重试。 | [表单检查](../../Tests/AccountFormPreferencesChecks.swift)：注入清理失败，核对列表、墓碑、备份隔离、重开及重复重试。 |
| P2-7 默认阈值 | 新增同币种账户使用已保存默认值，显式值优先，网关不设货币阈值。 | [表单检查](../../Tests/AccountFormPreferencesChecks.swift)：同币种继承、显式零、异币种保持 20、网关与已有账户不受影响。 |

**NEEDS_CONFIRMATION：** 异币种新账户继续默认 20，还是使用设置中的相同数字或按汇率换算？若选择换算，还需明确汇率不可用时的处理方式。详见 [技术设计](../DESIGN.md)。

以下 P1/P2 条目保留**修复前**的复现现象及当时建议。行号对应审查时的工作区，当前处理和验证以上表为准。

## P1 · 可能写错数据或违背明确选择

### 1. 选择“保留远端”后，本机较新的值仍可能胜出

- **入口：** [SyncConflictView](../../Sources/Relay/UI/SyncConflictView.swift#L107) → [SyncConflictService.resolve](../../Sources/Relay/Services/SyncConflictService.swift#L348) → [SyncFileWorker.resolve](../../Sources/Relay/Services/SyncFileWorker.swift#L98) → [FileSyncService.resolveAsync](../../Sources/Relay/Services/FileSyncService.swift#L122)。
- **离线复现：** 同一账户 ID，本机名称为 `local`，更新时间比远端晚 20 秒。构造远端主文件和冲突副本，名称均为 `remote`。生成报告并传入 `.keepRemote`：决策服务返回 `remote`，但 worker 第 109 行对选择结果再次执行常规合并，返回 `local`。异步路径会将 worker 结果提交并写出，可能显示处理成功却没采用所选版本。复现到 worker 返回值，未连接真实 iCloud。
- **建议与回归：** 只有“接受合并结果”采用合并值；明确保留某端时直接采用选中版本的同步字段，单独处理本机开关和凭据引用。候选或本机基线变化时重新确认。将[现有决策测试](../../Tests/SyncConflictContractTests.swift#L104)延伸到 worker、提交和回读，对照三种选择，覆盖本机较新、删除标记和过期报告。

### 2. 异步编辑晚于删除完成，会重新插入已删除账户

- **入口：** [AccountService.updateAccount](../../Sources/Relay/Services/AccountService.swift#L180) 读取原配置，在 [252–267 行](../../Sources/Relay/Services/AccountService.swift#L252) 等待验证及写入后调用 [FileLocalRepository.upsertAccount](../../Sources/Relay/Persistence/LocalRepository.swift#L252)。缺少 ID 时该方法会新增记录，不区分创建和编辑。
- **离线复现：** 临时文件库中发起替换凭据的编辑；让假适配器暂停在验证阶段。删除原 ID 后恢复验证。编辑返回成功，同一 ID 的账户与删除标记同时存在。若并行操作是更新而非删除，也存在旧副本覆盖新配置的风险。仅取消刷新不能阻止这条写入。
- **建议与回归：** 编辑使用“原版本仍匹配且记录存在才更新”的原子写入；跨异步等待后校验，冲突时只撤销本次持有的凭据改动，不能覆盖并发操作。用可控暂停分别插入删除、停用及另一笔编辑，断言旧编辑失败且重开后状态一致。

### 3. 同一个 ID 切换站点，旧站点的余额和历史会跟过去

- **入口：** [SyncMerge.merge](../../Sources/Relay/Services/SyncMerge.swift#L16) 分别选取配置、快照、日记录，只按账户 ID 过滤。存储提交时[重映射凭据引用](../../Sources/Relay/Persistence/LocalRepository.swift#L57)，[快照和历史仍原样保存](../../Sources/Relay/Persistence/LocalRepository.swift#L372)。
- **离线复现：** A 站点有一份快照和一天消费，远端同 ID 的较新配置改为 B，B 无快照和消费。执行 `mergeSyncData` 后配置为 B，但仍有来自 A 的 1 份快照、1 条日记录。B 的详情、站点汇总和趋势可能展示 A 的数值。
- **建议与回归：** 先确定最终账户的供应商与规范化站点，再从身份一致的候选中合并记录，参考[配置导入的隔离处理](../../Sources/Relay/Services/RelayStore.swift#L460)。同时检查[直接修改网关地址](../../Sources/Relay/Services/AccountService.swift#L218)的更新路径。测试正反向合并、反复同步、同站改名保留数据、跨站换址不串账。

## P2 · 保存、展示和实际可用性不一致

### 4. 设置页未修改就关闭，也可能覆盖同步后的设置并裁掉历史

- **入口：** [SettingsWindowView](../../Sources/Relay/UI/SettingsWindowView.swift#L77) 用打开时的值初始化草稿，仅监听 [transferRevision](../../Sources/Relay/UI/SettingsWindowView.swift#L137)；[普通同步](../../Sources/Relay/Services/RelayStore.swift#L273)重载数据但不递增该值。关闭时[整份提交草稿](../../Sources/Relay/UI/SettingsWindowView.swift#L162)，[仓库写入](../../Sources/Relay/Persistence/LocalRepository.swift#L329)同时执行保留期裁剪。
- **存储层复现，窗口路径静态确认：** 保留一份“一个月”的旧草稿，合入“一年”的较新设置与一条 70 天前的记录。调用 `updateSettings` 写回旧草稿，保留期从一年变为一个月，记录从 1 条变成 0 条。未实际操作图形窗口。
- **建议与回归：** 未改动不写入；有改动只把变更字段应用到最新设置，同字段并发修改时提示重新确认，保留保存失败时的关闭保护。分别测试未改动、改动不同字段和同字段冲突，不应因无关关窗动作裁剪数据。

### 5. 负数阈值可以保存，却使整个配置导出和本机备份失败

- **入口：** [编辑表单](../../Sources/Relay/UI/AccountEditModalView.swift#L267)仅确认能解析成数字，[账户服务](../../Sources/Relay/Services/AccountService.swift#L263)直接赋值；[配置导出和备份](../../Sources/Relay/Services/DataTransferService.swift#L7)对所有账户使用[更严格的金额范围](../../Sources/Relay/Services/DataTransferService.swift#L155)。
- **离线复现：** 新建可正常导出和备份的单账户临时库，通过 `updateAccount` 保存阈值 `-1`。读回为 `-1`，`exportConfiguration` 与 `exportBackup` 均抛出 `invalidAccounts`。只需一个账户就会阻断整库导出，不是单个字段显示问题。
- **建议与回归：** 账户写入和导出共用金额约束，表单在字段旁给出可操作的提示。覆盖负数、零、上限、越界值和合法小数；拒绝后原配置不变，导出及备份仍可回读。

### 6. 删除已经落盘，后续清理失败却使账户留在列表

- **入口：** [AccountService.deleteAccount](../../Sources/Relay/Services/AccountService.swift#L315) 先提交删除，再清理凭据。若清理抛出非 `notFound` 错误，[RelayStore.deleteAccount](../../Sources/Relay/Services/RelayStore.swift#L349) 只设置错误，不重载列表。
- **离线复现：** 给单账户内存库注入删除时返回 `writeFailed` 的假凭据存储，调用 `store.deleteAccount` 后仓库数量为 0，界面投影仍为 1，且确实有错误提示。再次点击删除可能已找不到原映射，不能据此认为清理完成。
- **建议与回归：** 区分“删除未提交”和“已删除、清理待重试”，后者及时更新列表及同步状态，保留本机清理重试所需信息，不恢复已删数据。分别注入仓库写失败、凭据不存在与清理失败，核对列表、删除标记及后续重试。

### 7. 设置里的默认低余额阈值未用于新增账户

- **静态证据：** [常规设置](../../Sources/Relay/UI/SettingsGeneralPage.swift#L43)显示并允许修改基准币种下的默认值，[添加表单](../../Sources/Relay/UI/AccountAddModalView.swift#L241)对非网关账户固定传 `20`，[创建账户](../../Sources/Relay/Services/AccountService.swift#L162)直接采用草稿值。[预警判断](../../Sources/Relay/Services/RelayStore.swift#L1168)则直接比较账户余额与账户阈值。例如设置为 50 后新增同币种账户，实际阈值仍为 20。
- **建议与回归：** 同币种先接入已保存的默认值，测试显式设置、已有账户自定义值及不参与货币预警的网关。跨币种规则另行确认。

## 本次验证边界

- 修复后 SwiftPM 调试构建、`scripts/test-regressions.sh` 全部回归组（含图表日历检查）和 `scripts/test-contracts.sh` 的 3 套契约及 12 个无图形会话保护夹具通过。构建使用 `MacOSX26.5.sdk`，链接器提示两个 CLT 搜索路径不存在，未阻断构建。
- 修复前第 1–6 项用临时 Swift 探针调用项目真实服务或仓库，数据、适配器与凭据存储为临时夹具；第 7 项为静态调用链检查。修复后的证据来自表中已纳入仓库脚本的测试，不是原探针结果。受控交错不代表覆盖所有并发时序。
- `bash scripts/preview-ui.sh --build-only` 与 `scripts/test-window-navigation.sh --build-only` 编译通过。`--check-session` 返回 77，缺少可操作的 Quartz/WindowServer 会话。视觉、动画、VoiceOver 和原生窗口导航均为 `NOT_EXECUTED`，交互验收步骤见 [DESIGN §11](../DESIGN.md#11-验证设计)。
- `scripts/verify-icloud-sync.sh --mode deterministic` 的 SYNC-001～004 夹具通过，SYNC-005 真实第二台 Mac 未执行，脚本总体为 `blocked`。未用真实供应商、真实 iCloud 冲突、远程 CI、发布或安装结果作为证据。
