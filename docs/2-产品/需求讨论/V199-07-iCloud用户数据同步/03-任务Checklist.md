# V199-07 iCloud用户数据同步 · 任务Checklist

> 代码基线 `feature/1.9.9@7700bd56`，规划提交 `59f132a3`。2026-12-04 双渠道 Debug 的 Development 私有库探针互通与记录清理通过。业务同步和 Production 验收待执行。

## 审阅与实施清单

- [x] 产品决策 07-A 至 07-E 已确认，范围见[需求文档](01-需求文档.md)。
- [x] 两渠道 Debug 用签名产物和同一测试账号验证 Development 私有容器双向读改及清理，见[脱敏回执](05-Development互通回执.jsonl)。
- [ ] 对六组同步对象逐项追踪真实读写入口、稳定标识和删除语义；列出本机独有字段。
- [ ] 追加迁移，验证已发布数据库升级、首次两端非空合并、空库加入和再次开启。
- [ ] 验证事务中断、部分失败、重复提交、游标过期、离线重连及墓碑防复活。
- [ ] 验证两端分别修改笔记与阅读状态均保留；正文冲突关闭界面后仍能找回两版并选择。
- [ ] 验证切换 iCloud/GitHub、Pro 失效、单开关启停及历史补传；检查待传字段及本地继续读写。
- [ ] 两台 Mac 验证两种同渠道和一种跨渠道组合；记录双向数据、同步状态、错误重试、本地化和缺口，再单独申请交付验收。

## 阶段、依赖与交付证据

六组数据在验收时拆成七项，自建标签的定义和仓库关联分别检验，便于发现只同步标签名称却丢失关联的情况。

| 阶段 | 进入条件 | 可以进入下一阶段的证据 |
|---|---|---|
| 0　规划审阅 | 三份文档齐备 | dong4j 针对 **V199-07** 明确确认开工及范围。其他任务获批、总版本计划、历史 Issue 关闭或 Agent 完稿自查均无开发授权效力。 |
| 1　签名与私有容器 | 阶段 0 通过且有对应签名、测试账号、可运行样本与获准的测试环境 | 两渠道最终签名与 profile 的核对记录，以及同一私有容器双向实际读写回执。任一方向未通，向 dong4j 报具体阻塞，本阶段止步。 |
| 2　本地数据与身份 | 阶段 1 通过 | 旧库升级对账、白名单字段清单、两类账号隔离与本地编辑回归通过。 |
| 3　业务同步 | 阶段 2 通过 | 两个独立测试库能复现首次合并、增量重放、离线补传、防复活及正文冲突。 |
| 4　可见状态及公共入口 | 阶段 3 有可调用的共享执行器 | 设置、CLI／MCP、错误恢复、全语言资源分别有验收记录。 |
| 5　两机验收 | 两渠道可运行并分别具有本渠道权益，阶段 1–4 证据齐备 | 三组合实际逐项结果与限制由 dong4j 审阅；Direct Beta 和 App Store 2.0.0 按各自交付范围记录。 |

### 0　由 dong4j 单独决定

- [x] 已确认笔记三种冲突处置、停传与删除边界、本机 50 条淘汰、同名异 ID 标签、新 iCloud 存量授权和 CLI/MCP 范围。
- [x] 2026-12-01 dong4j 在总控会话确认「先提交代码，然后开干」，并明确下达 V199-07 单项实施授权。已进入签名产物、profile 与测试环境盘点。Apple 团队能力变更、测试账号、真机 GUI、生产写入及分发打包按具体动作取得对应授权。[版本清单](../../../4-工程进度/版本迭代/1.9.9-迭代计划.md)

### 1　双渠道签名先行

2026-12-01 本机盘点已取得已有签名和 profile 的只读证据。现有候选样本与匹配的 profile 均缺 CloudKit 授权，双向读写待提供可用测试件。[盘点与预检命令](02-实现方案.md#首关本机盘点与只读预检2026-12-01)

- [x] **Development 双渠道签名** — 两渠道主 App 与 Widget 的实际签名校验通过，Development 签名预检退出 `0` — `scripts/check-cloudkit-signing.py` — 2026-12-02

  Mac Studio 的首次构建在 `Background` 会话中遇到 `errSecInternalComponent`。改用同用户的临时 Aqua CLI 作业后，签名探针、`make build-appstore` 和修复后的 `make build-direct` 均退出 `0`。本机通过临时 `XCODE_XCCONFIG_FILE` 为主目标选择 `Starcat App Store Debug m4` 或 `Starcat Direct Debug m4`，使用各自的 Debug 缓存；两个 launchd 作业已卸载。

  `com.starcat.app.store.debug` 和 `com.starcat.app.direct.debug` 均以同一团队的 `Apple Development` 签名，签入的 App ID 各自匹配对应 profile。两份内嵌 profile 均可解码，逐字节匹配本机安装的新版，签名证书均在对应 profile 的许可清单内。profile 的服务值为 `*`，两份最终主 App 签名均显式包含 `CloudKit`、`iCloud.com.starcat.app.debug` 和 `Development`。Direct 使用 `--preserve-metadata=entitlements` 后，重签前后全部签入权限及 profile 内容一致。两份 Widget 均通过 `codesign --verify --deep --strict`，未获 CloudKit 权限。Store Widget 有内嵌 profile，Direct Widget 以 `Apple Development` 签名且无内嵌 profile。

  首轮预检退出 `1` 的原始输出见本机 `build/v19907-signing.30nHQb/preflight.txt`。修复后实物预检退出 `0`，两渠道的签名核对记录见本机 `build/v19907-signing.cGmTU4/`。Production 使用 Store 导出包及 Developer ID 最终重签包的签名和 profile 证据，待取得正式分发样本后单独核对。[首关取证方法](02-实现方案.md)

- [x] **本轮 Development 探针测试包** — Studio 上 `make build-appstore`、`make build-direct` 均退出 `0`，两份最终包的签名预检和离线入口验证通过。Store `4424`、Direct `202612041741`（均为 `1.9.8-beta.3`）；测试包、命令及回执判据见[实机指南](04-实机测试指南.md)。
- [x] **Development 私有库双向读写与清理** — 2026-12-04 `10:22:27–10:22:39Z`，Studio（macOS `27.2.1`，Store `4424`）与 m4（macOS `27.0`，Direct `202612041816`）使用已验签 Debug 包和同一 Development 私有容器，完成两条固定合成记录的双向读写。Store 写 `S1` → Direct 读 `S1`、改 `D2` → Store 读 `D2`；Direct 写 `D1` → Store 读 `D1`、改 `S2` → Direct 读 `S2`。两条均有删除回执，随后对端各自读取返回 `CKErrorDomain/11`（`unknownItem`）。[12 步脱敏回执](05-Development互通回执.jsonl)与 Orca item 74 对应，保留成功实测当时的回执。Production 和业务同步验收待执行。

  首次尝试（2026-12-04 `09:47–09:49Z`）的 Store 创建及两端独立回读均返回 `CKError.serverRejectedRequest`（`15`），当时没有确认创建或删除；历史证据见本机 `build/v19907-probe-20261204-1738-3611/live.jsonl` 与 `live-failure-readback.txt`。本次通过不解释先前拒绝的原因。

  2026-12-04 单独授权的 `diagnose`：Studio（Store `4424`，`10:19:08Z`）与 m4（Direct `202612041816`，`10:19:27Z`）均为 `accountStatus=available`，针对同一 Store 标记各有一次逐项读取回执，均返回 `CKErrorDomain/11`（`unknownItem`）、底层 `CKInternalErrorDomain/2003`，当时未找到该条记录。两台均未写入、删除或读取反向标记；这不解释此前的拒绝，也不构成双向读写或清理通过。脱敏回执见本机 `build/v19907-diagnose-20261204-181344/{store,direct}-diagnose.json`。

### 2　本地数据与账号

2026-12-04，业务专项基线为 `feature/1.9.9@b00f9da1`。已追加 `v30-icloud-user-data` 本机同意与分区进度表，升级不启用同步；已添加仅接受本渠道确认权益的门禁、出站白名单编码、可见性明确为公开且仓库 ID 匹配才放行的保护。均未接入运行时同步或读取真实账号。Swift 回归夹具覆盖新库、v24、v28、v29 正式和两种开发账本；v28 已发布迁移会抹去历史空笔记的编辑时间，无凭据的空正文不会被当作云端清空指令。已在独立内存 SQLite 执行该迁移的实际 SQL：原数据哨兵保留、两个开关默认为关、两区游标隔离、`foreign_key_check` 无违规。首次标准测试在构建期选中不含 iCloud 权限的自动 profile，未开始执行用例；按[实机指南](04-实机测试指南.md#1-核对两个-debug-测试包的签名)选择本机已安装的 Development profile 后已进入编译。测试 host 创建内存库，避免给真实匿名库安装迁移。以本机 Development profile 完成编译、签名并运行 10 个 Swift Suite。修正两个开发账本夹具（先迁移至 v28、再重放旧开发步骤）后，复验结果 `Test run with 160 tests in 10 suites passed`、`** TEST SUCCEEDED **`，受控 SwiftPM 锁 32 项核对通过。

07-D 已按确认范围实现同 GitHub 下的本机组合切换：一个事务归档旧整理资料并恢复目标资料，活动 RAG 视图隔离笔记及含私有标签的 Metadata 投影；人工编辑、排除、墓碑和旧分片 ID 保留，不改 Stars、Lists、原会话或公用缓存。合成 A→B→A 复验中，同仓库在 B 入库后，FTS、外部 ID 本机回读与生产重建输入均看不到 A 的值；回 A 后原笔记、人工改写／排除、原会话引用均在。`Test run with 372 tests in 13 suites passed`。Store → Direct 导入在暂存副本重置两项同意与游标，合成导入核对源库不改、目标保留业务数据及本机绑定；含该用例的复验 `Test run with 387 tests in 14 suites passed`，32 项受控锁核对通过。本机数据路径已验证；尚未连接系统账号观察、旧云在途任务屏障、传输或入站校验，真实切号及阶段 3–5 未验收。既有 CLI／MCP 本地操作保持原状；新云状态和重试在有真实共享执行器后接入，首次同意和冲突选择仍只在 App 内执行。

- [ ] 在未开启同步的测试库追加下一正式 `registerVN`。用新库、稳定 v24、已分发 v28、v29 正式及 1.9.8 开发账本夹具逐一迁移并重开，核对原 ID、正文（含主动清空）、阅读状态、入／移出、标签关系、Release 设置、搜索历史与保存搜索；检查外键、迁移记录及零云请求。仅用测试副本或合成数据。[已有关联测试](../../../../StarcatTests/DatabaseMigrationsV1Tests.swift)
- [ ] 用 StoreKit 与 Direct License 各自独立测试，有效、失效、恢复、未知及仅另一渠道有效时均核实。两类账号分别做 A→B→A，覆盖匿名、在途回执、已经绑定且仍有待传的旧库，以及 App Store 数据首次导入 Direct 的开关重置。[账号测试](../../../../StarcatTests/SwitchUserDatabaseTests.swift) · [现有渠道装配](../../../../Starcat/App/AppDependencies.swift)
- [ ] 对七个白名单条目逐项检查实际序列化字段，并对白名单以外的数据放入唯一测试值。检查两端收发及脱敏诊断；关闭 iCloud 同步时两区均停止收发，私有项目与凭据等无云字段。[隐私回归](../../../../StarcatTests/ProjectPrivacyPolicyTests.swift)

### 3　增量、冲突与数据保护

已在业务写事务加入待传标记与逐记录确认；本地笔记、阅读状态及入库各有独立键，Release 轮询游标不入队，搜索历史独立同意且容量淘汰不产生云删除。已实现共用执行器、版本合并、入站写入、缺父行暂存、两版正文持久化与选择后新修订，以及私有自定义区 CloudKit 适配器。测试仅装配内存传输：双非空库合并、无仓库父行的空库加入、标签同名异 ID、离线重试、删除后丢回执、正文清空冲突、失效的旧确认、手动合并及阅读／入库独立已有合成回归。最终 `make test` 为 `Test run with 418 tests in 19 suites passed`，包括迁移、双账号、渠道导入、隐私、Stars/批量、本地 RAG 和阶段 3 专项，受控锁 32 项校验通过。按本机 Development 描述文件运行 `make build-appstore`、`make build-direct`，均退出 `0`、通过各自产物校验，均未启动应用。CloudKit adapter 追加区域绑定双身份及返回后复核账号后，同一组 5 个 iCloud 专项套件复验 `13 tests in 5 suites passed`，双渠道 build-only 再次均退出 `0`。本机证据见 `build/v19907-simulated-final-{test,appstore,direct}.log` 与 `build/v19907-identity-final-{test,appstore,direct}.log`。适配器只编译，未读取账号、业务记录、写入任何云区或初始化 schema。尚缺应用生命周期装配、完整异常矩阵（包括真实变更提示、配额、在途切号、游标过期全量回放）、开关与公共入口；不勾阶段 3 整项。

- [ ] 建立两份非空库，测试不同值取并集、同值去重、无共同正文基线时保留分歧；再测空库加入、外键父行迟到、网络中断重启和再次开启。用对象 ID、关联数和正文实际值对账。
- [ ] 在本地写后退出、批次部分成功、服务端写入后本地回执丢失、重复拉取、游标失效、后台推送遗漏及配额不足处分别中断。确认待传可恢复、后台重试有界、部分成功不丢失败项、补传后两端一致。
- [ ] 对删除标签／关联、标签合并、取消订阅、主动单删与显式确认清空云端历史分别重放旧设备更改；模拟超过旧稿 30 天、过期游标全拉与主动重新添加。检查旧对象不复活，用户主动创建的新修订可达，缓存清理不会传播为删除。
- [ ] 在同一仓库交错执行 A 改笔记、B 改阅读，以及 A 改正文、B 清空／修改正文。两版内容与时间可见，选择前可退出再打开，分别验证保留本机、保留另一版及手动合并，提交后两端仅应用一次；审阅期间新改动必须重新比较。[RepoNote 本地语义](../../../../Starcat/Core/Sync/RepoNoteRepository.swift)
- [ ] 交错执行首次 `using` 自动入库、另一端显式移出、重复 `using`、自动已读和两端显式改阅读状态。核对阅读、知识库、正文三项最终值，确认 GitHub Star、RAG 会话和已有笔记保持各自语义。
- [ ] 在打开 iCloud 同步的两端录入同一词的不同大小写，检查去重、使用次数与删除；关闭一端后再录入独有词，核对重新开启前后的对端值。对 Release 交错执行 A 本机轮询、B 关闭通知／取消订阅，检查 A 的游标没有覆盖 B 的设置，新端不补发历史通知。[搜索仓储](../../../../Starcat/Core/Sync/SearchHistoryRepository.swift) · [Release 仓储](../../../../Starcat/Core/Sync/ReleaseSubscriptionRepository.swift)

### 4　设置、CLI／MCP 与本地化

本批未接入或开放云开关、冲突处理界面或云工具。现有标签、笔记、阅读及订阅等 CLI/MCP 写入继续沿用 App 仓储；只读、预览及 Stars 同步工具仍保持原契约。云状态与重试暂缓到 App 具备可取消的共享生命周期、有效账号授权和脱敏聚合结果。专项 worktree 缺配套 CLI/Skill 检出；静态校验在仅用主仓配套目录补足这些只读输入后通过（160 项工具、210 条登记），不代表新云能力、配套运行或连线已验。新增设置文案、覆盖全部 17 语种与人工审核均待执行。

第二轮把应用生命周期、设置和公共入口接到同一 `ICloudSyncRuntime`。启动、前台、连接恢复、事务待传变更和系统后台调度复用执行器。GitHub 切库及 iCloud 账号变化先取消并等待旧任务，再允许新范围继续。同步前核对有效签名配置、真实 GitHub 数值 ID、当前渠道 Pro 与 iCloud 账号，只有已同意的组合可进入对应私有区。CloudKit 服务端等待时长约束手动重试，配额错误停传并保留上次成功。合成夹具覆盖迟到页与游标不写回、仅独立 opt-in 访问搜索区、单条服务器版本冲突后其它项继续提交。收到的正文、状态、标签和 Release 设置提交后复用本机变化通知。

设置在「数据与存储」内提供本机同意、独立历史开关、状态和重试。笔记冲突在 App 比较两版或手动合并，缺少云配置时也可处理已保留的版本。`starcat.get_icloud_sync_status` 只读取本机脱敏汇总，`starcat.retry_icloud_sync` 在统一写开关下默认预览，实际执行返回任务句柄。38 个新文案键覆盖全部 17 种语言，两渠道各核对 646 个编译值，非英文标为 `needs_review`。公共目录静态核对为 162 项工具、213 条登记。待实测 CLI/MCP 连接，并在真机检查键盘、长文案、字号、明暗与减少动态效果。历史批量清除本机记录不会传播云删除；批量清除云历史仍需独立确认。后台补拉走系统调度，CloudKit 推送未配置。

最终源码的 8 个相关套件共 55 项通过。`make build-appstore` 与 `make build-direct` 均通过构建、产物校验和只读 Development 签名预检。首轮全量测试因一个合成账号夹具以 `unowned` 引用已释放对象失败，已改为与生产装配一致的弱引用。最终 `make test` 退出 `0`，`5024 tests in 543 suites passed`，其中 `RepoContextPacker` 的 E2E 因缺少既有合成 ZIP 夹具记录一项已知问题。证据见本机 `build/v19907-delivery-focused.log`、`build/v19907-verified-{full,appstore,direct,signing}.log` 和 `build/v19907-runtime-final-test.log`。

2026-12-09 同步设置的弹窗根据当前操作报错。Direct 已保存许可证且开启被 Pro 门控拦截时，可使用「校验后继续」。校验成功后续接同一账号已确认的动作，搜索历史仍单独确认。公共状态与已同意同步的重试沿用现有 CLI / MCP 接口。

`ICloudSyncRuntimeTests`、`ICloudSyncLocalTests`、`DirectLicenseManagerTests` 共 31 项通过。App Store Debug `4526` 和 Direct Debug `202612092041` 均构建通过，签入的 Development 权限和业务配置相符，各核对 85 个新增编译译文。15 种语言的新增译文保留 `needs_review`。界面与真实账号同步待实机验收。

2026-12-09 修复长轮次同步期间待同步数停留在起始值。同步中每秒至多读取一次本机账本，退出本轮时停止采样，成功或失败时重读最终状态。`starcat.get_icloud_sync_status` 读取同一账本。合成回归验证第二条上传暂停时计数已从 2 降到 1，完成时归零。6 个相关套件共 22 项通过，公共能力目录检查和双渠道 Debug 构建均通过。证据见本机 `build/v19907-pending-count-{test,appstore,direct}.log`。

2026-12-09 修复 Direct 重启后已开启的同步被权益门控拦下。有效校验结果随许可证、激活实例和授权服务从加密存储恢复。旧记录缺失或已到复验时间时启动自动补验，成功后唤醒同步。已核对 App Store 启动从 `Transaction.currentEntitlements` 读取已验证交易，权益到位也会唤醒同步。相关 7 个套件共 59 项通过，覆盖旧记录补验、复用、过期和换证拦截及权益回来后的续传。公共能力目录检查和双渠道 Debug 构建均通过，CLI / MCP 沿用状态查询和已授权同步重试。证据见本机 `build/v19907-icloud-entitlement-restart-{test,appstore,direct}.log`。

2026-12-09 修复 App Store 首次开启时的权益拦截。原确认等待或补查 StoreKit 权益，账号变更使旧确认失效。模拟 Pro 仅用于签名匹配的 App Store Debug Development，真实权益优先。9 个套件共 75 项通过，覆盖目录为空、启动首次读取或补查、切号及模拟权益范围。独立编译未定义 `DEBUG` 的权益门禁，验证两渠道均拒绝模拟权益。双渠道 Debug 构建、Development 签名预检及公共能力目录检查通过。首次开启沿用 App 确认，CLI / MCP 继续查询状态和重试已同意的同步。证据见本机 `build/v19907-storekit-icloud-{test,appstore,direct,signing}.log`。

2026-12-09 工具栏和菜单栏的后台任务面板加入 iCloud 同步。自动同步和手动重试读取同一运行状态，用户数据和搜索历史共用一行。推拉期间显示账本的实时待同步数，等待或失败时显示对应原因。任务可定位到设置的 iCloud 同步区块，由该区块处理重试、首次同意和账号确认。CLI / MCP 沿用 `starcat.get_icloud_sync_status` 与 `starcat.retry_icloud_sync`。

10 个相关套件共 98 项通过，覆盖单任务计数、切号隐藏、阻塞原因、设置路由和 17 种语言的离屏布局。双渠道 Debug 构建、Development 签名预检和公共能力目录检查通过，两份产物各核对 238 个复用的编译译文。证据见本机 `build/v19907-background-task-{test,appstore,direct,signing}.log`。面板点击和真实账号同步待实机验收。

2026-12-10 确认改用单一开关，开启弹窗分组列出同步范围及切换账号时的起始资料。新库默认关闭，旧库按主开关继续运行，曾暂停的搜索历史补扫本机存量，沿用两个云区及其游标。CLI／MCP 继续读取脱敏汇总或重试，`history_enabled` 与 `enabled` 一致。

9 个相关套件共 123 项通过，覆盖旧账本升级、首次开启推拉历史、关闭与恢复、切号和渠道导入。双渠道 Debug 构建、Development 签名预检和公共能力目录核对通过，两份产物各核对 153 个新增编译译文。非英文初稿待审核，确认弹窗与真实双机同步待实机验收。

- [ ] 核对新弹窗分组、取消及 Esc 后开关仍关闭。打开后检查两区收发。用已开主开关、未开历史的旧构建测试副本升级，核对历史自动补传和原游标保留。
- [ ] 使用已有有效 Direct 许可证和待同步队列重启，确认自动恢复或补验后续传。使用有效 StoreKit 测试交易重启 App Store Debug，确认权益加载后继续传输。
- [ ] 在 App Store Debug 用有效 StoreKit 测试交易确认首次开启，核对等待权益后一次开启即包含搜索历史。另用模拟 Pro 验证已验签的 CloudKit Development 联调，记录两类证据。
- [ ] 从设置验证默认关闭、从未成功、正在同步、待同步、需选择版本、无账号、权益失效、配额不足与手动重试。用一批本机待传记录核对同一轮同步中的计数变化。用两轮成功之间的一次失败核对成功时间，关开界面验证待办仍在，并检查键盘访问、明暗主题及减少动态效果。
- [ ] 从工具栏和菜单栏打开后台任务面板，对照设置核对任务数、待同步数、阻塞原因和完成后消失。验证点任务能定位到 iCloud 区块，再从设置重试。观察长文案、数字过渡及减少动态效果。
- [ ] 通过现有 UI、批量、Companion 和 `starcat tools call`／MCP 写同一条记录；相同实际修改只入队一次，`dry_run` 零写入。对拟新增状态和重试动作验证读／写权限、账号、渠道、任务退出及脱敏输出；GitHub Stars 的既有同步命令保持原义。[公共能力规范](../../../5-规范/CLI与MCP能力暴露规范.md)
- [ ] 以 `AppLocale` 和配套语言清单核对所有新增 key、日期、数量占位符、编译资源和长文案。分别记录翻译覆盖、审核和真实界面结果；按项目入口跑相关 Swift Suite、公共能力契约检查和双渠道构建。[本地化规范](../../../5-规范/国际化-规范.md)

### 5　两台 Mac 三组合实测

Production 仍是独立门禁：当前两套 Debug entitlement 只声明 Development 容器；App Store Release、Direct Release 及 Direct 分发重签 entitlement 均未声明 iCloud。共享配置未填写业务装配所需的 `STARCAT_ICLOUD_BUSINESS_CONTAINER` 和 `STARCAT_ICLOUD_BUSINESS_ENVIRONMENT`。待明确 Production 容器、两渠道签名／描述文件及部署授权。既有 Development 探针回执不能替代以下业务矩阵。

2026-12-05 本地 Development 业务验收包准备通过。用临时 Debug 构建输入设置 `iCloud.com.starcat.app.debug`／`Development`，标准 `make build-appstore` 和 `make build-direct` 均退出 `0`。两份保全副本为 Store `4479` 和 Direct `202612050730`，均为 `1.9.8-beta.3`；最终业务 Info.plist、CloudKit entitlement、同一 Apple Development 团队及签名证书与描述文件匹配均通过。互换渠道和按 Production 验证分别退出 `1`。脱敏回执见本机 `build/v19907-business-development-20261205/signing-evidence.json`。本阶段只生成并验签本地包，零 App 启动、零 CloudKit 请求；专用测试会话、账号与渠道权益、业务首次隐式 schema、对端回读及清理待另行确认。[包路径、停止判据与两机步序](04-实机测试指南.md#3-development-业务同步验收)

2026-12-05 首轮跨渠道业务实测 **未执行，停在首次启用前**。Studio 的 Store `4479` 与 m4 的 Direct `202612050730` 原包静态复验通过，两台的 Provisioning UDID 均获对应嵌入描述文件许可。m4 通过现有 Orca 无界面连接比对，只有匹配结果回传，未留存设备标识。尚无两台专用 macOS 会话和隔离空库、同一专用 iCloud／GitHub 组合，以及 Studio StoreKit 有效测试交易与 m4 Direct 测试许可的确认。未复制或启动 App，未读取凭据，未启用同步或访问 CloudKit，双向标签／笔记回读及清理均无执行回执。CLI 可读取已配对测试 App 的状态、重试已同意的同步并读写合成标签／笔记；首次同意与登录、权益确认由操作者在各自专用测试会话完成。所需确认按[实测指南](04-实机测试指南.md#32-开始前的最短准备)逐端记录「已核实／待核实」，无需账号或密码。

2026-12-09 修正日常 Debug 显示“当前安装版本不支持”：`project.yml` 为两渠道 Debug 注入 `iCloud.com.starcat.app.debug`／`Development`，Store Debug 显式选择具备 CloudKit 权限的描述文件。`make build-appstore` 与 `make build-direct` 均通过，最终 Store `4525`、Direct `202612091316` 的业务 Info.plist 与签入的容器、环境及 CloudKit 权限一致，双渠道签名预检通过。未启动新 App 或发起 CloudKit 业务请求；当前运行的旧实例需重启后才能检查设置状态。业务双机、Production 配置和 GUI 验收仍待完成。

| 待执行组合 | 两个方向都要操作 | 必留证据 |
|---|---|---|
| App Store ↔ App Store | A 新建自建标签并关联，B 改正文；交换发送端，执行入库／移出与取消订阅 | 两机系统与包版本、各自 StoreKit 权益、同步前后值、上次成功时间、待传归零或剩余原因。 |
| Direct ↔ Direct | A 离线改笔记，B 改阅读；交换方向做正文冲突与手选，长时间离线设备再追赶删除 | 各自 Developer ID 样本、Direct License 状态、离线前后和用户选择后的实际记录，含重启恢复。 |
| App Store ↔ Direct | Store 起始、Direct 回改，再从 Direct 新建并反向回改；检查历史随开关启停、停用一端 Pro、切一种账号 | 同一容器和环境、两份独立权益结果、脱敏的双向记录、跨端隔离与恢复、GitHub 星标前后值。 |

- [ ] 每个组合分别记录“通过／失败／未执行”、复现条件与剩余限制；关键保护场景若仅在模拟器具备证据，标出缺口。Direct 1.9.9 Beta 验证和 App Store 随 2.0.0 交付按实际验收记录，签名验证、用户验收、发布各有独立状态。[历史任务验收条件](https://github.com/starcat-app/Starcat/issues/77)
