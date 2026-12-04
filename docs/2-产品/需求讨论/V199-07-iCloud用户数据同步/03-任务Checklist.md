# V199-07 iCloud用户数据同步 · 任务Checklist

> 代码基线 `feature/1.9.9@7700bd56`，规划提交 `59f132a3`。2026-12-04 双渠道 Debug 的 Development 私有库探针互通与记录清理通过。业务同步和 Production 验收待执行。

## 审阅与实施清单

- [x] 产品决策 07-A 至 07-E 已确认，范围见[需求文档](01-需求文档.md)。
- [x] 两渠道 Debug 用签名产物和同一测试账号验证 Development 私有容器双向读改及清理，见[脱敏回执](05-Development互通回执.jsonl)。
- [ ] 对六组同步对象逐项追踪真实读写入口、稳定标识和删除语义；列出本机独有字段。
- [ ] 追加迁移，验证已发布数据库升级、首次两端非空合并、空库加入和再次开启。
- [ ] 验证事务中断、部分失败、重复提交、游标过期、离线重连及墓碑防复活。
- [ ] 验证两端分别修改笔记与阅读状态均保留；正文冲突关闭界面后仍能找回两版并选择。
- [ ] 验证切换 iCloud/GitHub、Pro 失效、停用同步、搜索历史 opt-in；检查待传字段及本地继续读写。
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

- [ ] 在未开启同步的测试库追加下一正式 `registerVN`。用新库、稳定 v24、已分发 v28、v29 正式及 1.9.8 开发账本夹具逐一迁移并重开，核对原 ID、正文（含主动清空）、阅读状态、入／移出、标签关系、Release 设置、搜索历史与保存搜索；检查外键、迁移记录及零云请求。仅用测试副本或合成数据。[已有关联测试](../../../../StarcatTests/DatabaseMigrationsV1Tests.swift)
- [ ] 用 StoreKit 与 Direct License 各自独立测试，有效、失效、恢复、未知及仅另一渠道有效时均核实。两类账号分别做 A→B→A，覆盖匿名、在途回执、已经绑定且仍有待传的旧库，以及 App Store 数据首次导入 Direct 的开关重置。[账号测试](../../../../StarcatTests/SwitchUserDatabaseTests.swift) · [现有渠道装配](../../../../Starcat/App/AppDependencies.swift)
- [ ] 对七个白名单条目逐项检查实际序列化字段，并对白名单以外的数据放入唯一测试值。检查两端收发及脱敏诊断；关闭历史时包括关键词、统计、删除标记和拉取订阅在内均不出入，私有项目与凭据等无云字段。[隐私回归](../../../../StarcatTests/ProjectPrivacyPolicyTests.swift)

### 3　增量、冲突与数据保护

- [ ] 建立两份非空库，测试不同值取并集、同值去重、无共同正文基线时保留分歧；再测空库加入、外键父行迟到、网络中断重启和再次开启。用对象 ID、关联数和正文实际值对账。
- [ ] 在本地写后退出、批次部分成功、服务端写入后本地回执丢失、重复拉取、游标失效、后台推送遗漏及配额不足处分别中断。确认待传可恢复、后台重试有界、部分成功不丢失败项、补传后两端一致。
- [ ] 对删除标签／关联、标签合并、取消订阅、主动单删与显式确认清空云端历史分别重放旧设备更改；模拟超过旧稿 30 天、过期游标全拉与主动重新添加。检查旧对象不复活，用户主动创建的新修订可达，缓存清理不会传播为删除。
- [ ] 在同一仓库交错执行 A 改笔记、B 改阅读，以及 A 改正文、B 清空／修改正文。两版内容与时间可见，选择前可退出再打开，分别验证保留本机、保留另一版及手动合并，提交后两端仅应用一次；审阅期间新改动必须重新比较。[RepoNote 本地语义](../../../../Starcat/Core/Sync/RepoNoteRepository.swift)
- [ ] 交错执行首次 `using` 自动入库、另一端显式移出、重复 `using`、自动已读和两端显式改阅读状态。核对阅读、知识库、正文三项最终值，确认 GitHub Star、RAG 会话和已有笔记保持各自语义。
- [ ] 在打开搜索同步的两端录入同一词的不同大小写，检查去重、使用次数与删除；关闭一端后再录入独有词。对 Release 交错执行 A 本机轮询、B 关闭通知／取消订阅，检查 A 的游标没有覆盖 B 的设置，新端不补发历史通知。[搜索仓储](../../../../Starcat/Core/Sync/SearchHistoryRepository.swift) · [Release 仓储](../../../../Starcat/Core/Sync/ReleaseSubscriptionRepository.swift)

### 4　设置、CLI／MCP 与本地化

- [ ] 从设置验证默认关闭、从未成功、正在同步、待同步、需选择版本、无账号、权益失效、配额不足与手动重试。用两轮成功之间的一次失败核对成功时间，关开界面验证待办仍在，并检查键盘访问、明暗主题及减少动态效果。
- [ ] 通过现有 UI、批量、Companion 和 `starcat tools call`／MCP 写同一条记录；相同实际修改只入队一次，`dry_run` 零写入。对拟新增状态和重试动作验证读／写权限、账号、渠道、任务退出及脱敏输出；GitHub Stars 的既有同步命令保持原义。[公共能力规范](../../../5-规范/CLI与MCP能力暴露规范.md)
- [ ] 以 `AppLocale` 和配套语言清单核对所有新增 key、日期、数量占位符、编译资源和长文案。分别记录翻译覆盖、审核和真实界面结果；按项目入口跑相关 Swift Suite、公共能力契约检查和双渠道构建。[本地化规范](../../../5-规范/国际化-规范.md)

### 5　两台 Mac 三组合实测

| 待执行组合 | 两个方向都要操作 | 必留证据 |
|---|---|---|
| App Store ↔ App Store | A 新建自建标签并关联，B 改正文；交换发送端，执行入库／移出与取消订阅 | 两机系统与包版本、各自 StoreKit 权益、同步前后值、上次成功时间、待传归零或剩余原因。 |
| Direct ↔ Direct | A 离线改笔记，B 改阅读；交换方向做正文冲突与手选，长时间离线设备再追赶删除 | 各自 Developer ID 样本、Direct License 状态、离线前后和用户选择后的实际记录，含重启恢复。 |
| App Store ↔ Direct | Store 起始、Direct 回改，再从 Direct 新建并反向回改；分别关闭一端历史、停用一端 Pro、切一种账号 | 同一容器和环境、两份独立权益结果、脱敏的双向记录、跨端隔离与恢复、GitHub 星标前后值。 |

- [ ] 每个组合分别记录“通过／失败／未执行”、复现条件与剩余限制；关键保护场景若仅在模拟器具备证据，标出缺口。Direct 1.9.9 Beta 验证和 App Store 随 2.0.0 交付按实际验收记录，签名验证、用户验收、发布各有独立状态。[历史任务验收条件](https://github.com/starcat-app/Starcat/issues/77)
