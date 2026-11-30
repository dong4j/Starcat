# LESSONS

> 创建日期：2026-11-12 · Reviewed through：2026-11-29 · 性质：高置信经验规则索引，不是对 3707 个提交的全量自动结论。
> 详细证据保留在对应规范、复盘、审查报告和踩坑记录中；本文件只维护可复用的规则。

## 维护规则

1. 每条 lesson 必须有 **Rule / Reason / Evidence / Seen / Status**。
2. dong4j 的硬性要求可以直接写成规范，不需要等待三次重复踩坑。
3. 同类问题在 3 个不同日期复现后，应晋升到 `AGENTS.md` 或 `docs/5-规范/`。
4. 晋升或失效后在原条目保留 `Promoted to` / `Superseded by`，不直接删除历史。
5. 冲突时以 `AGENTS.md` 和对应强制规范为准；本文件帮助理解原因和边界，不取代授权规则。
6. 详细复盘只写证据文件；不要把长日志、临时诊断和未确认猜测复制进本文件。

## 执行与授权

### L-EXEC-001 反馈不是动手许可

- Rule: dong4j 的反馈、补充信息、纠错和方案讨论都不等于实施授权；必须等到“开干 / 改吧 / GO / 动手 / 实施”等明确授权。
- Reason: 讨论阶段继续写入会扩大范围、覆盖未确认设计，或把方案草稿变成事实改动。
- Evidence: `AGENTS.md § 铁律 #2`
- Seen: 2026-09-13, 2026-11-12
- Status: active
### L-STATE-001 方案、实现、验证、验收和发布必须分开

- Rule: 方案认可、代码实现、自动化验证、人工验收、生产部署和公开发布不能互相替代；未完成状态必须显式保留。
- Reason: 构建通过只证明编译或测试通过，不证明真实环境、GUI、旧用户数据、远端服务或发布链路已验收。
- Evidence: `docs/0-总览/文档添加规范.md:123`、`docs/4-工程进度/第三方依赖升级专项/依赖审计与验证记录.md:9`、commit `5e1a2e8f`、`6d6b4fd5`、`0ef3d2b2`、`379578d4`
- Seen: 2026-09-16, 2026-11-12, 2026-11-27, 2026-11-28, 2026-11-29
- Status: active

### L-AUTO-001 自动化执行必须有边界和工作区清单

- Rule: AI 自动开发前必须确认任务授权、执行范围、验证命令、允许写入的仓库和文件；提交前盘点工作区并保留无关脏改动。
- Reason: 自动化容易把并行任务、本地实验、配套仓库或发布动作一起带走，导致不可回滚或错误归因。
- Evidence: `AGENTS.md § 铁律 #2`、`docs/4-工程进度/第三方依赖升级专项/依赖审计与验证记录.md:13`
- Seen: 2026-11-09, 2026-11-12
- Status: active

## 文档与状态

### L-DOC-001 现行事实以源码和已确认决策为准

- Rule: 说明当前行为前核对源码、工程配置、迁移账本和已确认决策；旧方案、旧总览或旧报告只是历史证据。
- Reason: 项目迭代很快，文档可能落后于代码；直接复制旧结论会把过期设计重新写入当前说明。
- Evidence: `docs/0-总览/文档添加规范.md:122`、`docs/9-复盘/功能复盘.md:8`
- Seen: 2026-09-16, 2026-11-12
- Status: active

### L-DOC-002 契约变化必须同批同步文档

- Rule: API、数据库、构建、渠道门控、本地化、任务流或 Skill 行为变化时，同一批改动必须更新依赖该契约的文档、索引和 Skill。
- Reason: 契约分散更新会产生断链、旧路径和互相矛盾的状态；事后补写容易丢失当时的验证边界。
- Evidence: commit `fe03c1565635547fef23ed6703f76c2b6a17a1ef`
- Seen: 2026-11-12
- Status: active

### L-DOC-003 历史记录不回写为当前状态

- Rule: 被替代、取消、暂停或当时未验收的记录保留原状态；后续变化通过补记、当前入口或失效范围说明。
- Reason: 把历史报告改成“当前正确”会掩盖当时的证据边界，也让取消范围和待验收项被误恢复。
- Evidence: `docs/0-总览/文档添加规范.md:124`、`docs/9-复盘/功能复盘.md:3`
- Seen: 2026-09-16, 2026-11-12
- Status: active

## 数据与运行时

### L-DB-001 已发布 schema 只追加迁移

- Rule: 已随正式版发布的数据库 schema 变更必须追加 `registerVN` 迁移；禁止修改 `v1-initial`、要求删库重建或长期双写废弃字段。
- Reason: 线上用户已有本地数据；修改历史迁移不能让旧库前进，兼容堆叠则会扩大后续维护面。
- Evidence: `AGENTS.md § 铁律 #1`
- Seen: 2026-07-14, 2026-11-12
- Status: active

### L-LIFETIME-001 长生命周期回调必须显式保活

- Rule: 注册到 server、handler、通知中心或长期回调表中的对象，必须由拥有相同生命周期的字段持有；协议状态机的重连边界要明确。
- Reason: 局部对象在异步启动闭包结束后可能被 ARC 释放，回调进入 fallback 路径，表现为空列表、不可用或重连失败。
- Evidence: `docs/4-工程进度/踩坑与故障记录/2026-06-21-MCP-三个真根因排查.md:16`
- Seen: 2026-06-21
- Status: active

### L-DATA-001 可重建状态不能阻断用户数据

- Rule: 推荐历史、负反馈等用户数据是持久真值；批次 JSON、缓存等可重建状态损坏时只隔离并重建，不能用空状态覆盖用户数据，真实权限或磁盘 I/O 错误仍需失败。
- Reason: 把可重建文件当作用户数据的前置条件，会让一个坏文件阻断健康历史，或在恢复时静默丢失用户选择；但吞掉不可恢复的 I/O 错误会伪装成成功。
- Evidence: commit `abbfc8ae`、`4be5d594`、`169267fd`
- Seen: 2026-11-15
- Status: active

## AI 与外部服务

### L-LLM-001 模型输出必须按真实契约校验

- Rule: Planner / Reranker 输出按不可信外部契约处理：显式映射字段、规范化包裹内容、校验分数、下标、来源和空结果；回归测试直接回放生产解码或评分入口，不能只用替身证明 happy path。
- Reason: 模型返回 snake_case、fence、越界下标、重复编号或非有限分数都可能是合法传输中的坏响应；默认解码或宽松 `compactMap` 会把契约错误误报为解析失败或重排成功。
- Evidence: commit `9cbe38d7`、`88b44f06`
- Seen: 2026-11-12, 2026-11-13
- Status: active

### L-PRIVACY-001 数据外发边界默认从严

- Rule: 未经明确声明本地执行的实现一律按远程处理；网页展示开关、公共能力入口和缓存命中不扩大授权；私仓资料和越出 Star / 知识库范围的数据不得进入远程重排。
- Reason: 替换 Provider、复用入口或直接按 ID 查询时最容易绕过原入口的隐私假设；边界必须跟随数据最小范围，而不是跟随调用路径。
- Evidence: commit `b8d39331`、`cf1e3d23`、`e90243ba`
- Seen: 2026-11-13, 2026-11-15
- Status: active

## 异步与并发

### L-ASYNC-001 异步结果必须绑定请求与展示身份

- Rule: 异步读取从提交到回写携带不可变身份；回写前同时校验任务、generation 和当前展示快照，旧响应只能丢弃，用户取消静默结束，真实失败保留诊断；刷新和筛选期间保留已有内容。
- Reason: 快速 A → B → A、旧 Star 请求晚到、缓存回切和 WebView 就绪回调都容易把过期结果写入当前选择；取消若被包装成失败，还会制造假错误并触发重试。
- Evidence: commit `418fbb4b`、`b947b919`、`4c195fb4`、`e8c893d7`、`a2e0c943`、`807b7f05`
- Seen: 2026-11-13, 2026-11-15, 2026-11-17
- Status: active

### L-CONCURRENCY-001 并发结果合并不能最后写入获胜

- Rule: 重叠请求写同一证据时区分“最新发起”和“最新成功”；共享请求按消费者独立计数取消，不能因单个界面消失取消其他消费者。
- Reason: 完成顺序不代表新旧，迟到成功可以补齐内容证据但不能回退更新状态；共享 Task 若复用首个消费者身份，会把缓存请求的生命周期错误绑定到某个窗口。
- Evidence: commit `b69121ad`、`dfe76c78`
- Seen: 2026-11-14, 2026-11-17
- Status: active

## 构建与验证

### L-BUILD-001 使用标准入口并处理工程生成

- Rule: 构建和启动使用 Makefile 标准入口；跑测前关闭 Xcode IDE；新增或删除 Swift 文件后先执行 `xcodegen generate`；启动期 Keychain 或系统授权路径用 `TestEnvironment` 门控。
- Reason: 裸 `xcodebuild` 会污染固定 DerivedData，IDE 会抢占 `testmanagerd`，未生成工程会让新文件不可见，测试 host 还可能被授权对话框挂住。
- Evidence: `AGENTS.md § 本地构建与启动`、`AGENTS.md § 简单 UI 改动免构建`、`AGENTS.md § 已知问题 #1`
- Seen: 2026-05-31, 2026-11-12
- Status: active

### L-SEC-001 临时安全绕过必须有移除门禁

- Rule: DEBUG fallback、明文落盘、临时 token 文件或授权绕过必须标记影响范围、移除步骤、负责人和发布阻断条件；发布前核对 Release 不包含该路径。
- Reason: 临时方案常在功能收口时被遗忘；一旦进入发布产物，会把开发期便利变成用户数据风险。
- Evidence: `docs/4-工程进度/踩坑与故障记录/2026-05-30-Keychain-临时绕过方案.md:4`
- Seen: 2026-05-30
- Status: active

### L-ENV-001 Agent 宿主机先检查隐式环境

- Rule: 外部 Mac 或 Agent daemon 访问私有仓库前，先核对 Git credential helper、Keychain、token scope 和非交互 clone；不得用改公开仓库绕过。
- Reason: “另一台机器可用”通常依赖不可见的本机凭证状态；临时放宽仓库可见性会泄露代码且不能修复认证根因。
- Evidence: `docs/4-工程进度/踩坑与故障记录/2026-06-08-Multica-外部服务器-Git-认证踩坑.md:38`
- Seen: 2026-06-08
- Status: active

### L-TEST-001 Swift Testing #require 需要内层 try

- Rule: `#require` 包裹可抛错表达式时必须写 `try #require(try expr)`；宏展开不传播外层 `try`，不能依赖测试函数签名上的 throws。`#expect(try ...)` 无此问题。
- Reason: 缺内层 `try` 会让单个测试文件的编译失败级联成同批全部文件的失败计数（如 "22 failures"），而 xcresult `totalTestCount: 0` 才是构建期失败的判据；排障时容易误判为大量用例失败。
- Evidence: `StarcatTests/DiskChatHistoryStoreTests.swift:563`（2026-11-22 编译失败，`xcrun xcresulttool get test-results summary` 证实 totalTestCount 为 0）
- Seen: 2026-11-22
- Status: active

## UI 与布局

### L-UI-001 滚动条不得遮盖文字和控件

- Rule: 可滚动区域必须为滚动条预留避让空间，正文、右侧箭头和按钮不得进入滚动条覆盖区；布局需在长文案和系统“始终显示滚动条”状态下验证。
- Reason: 滚动条叠在文字或控件上会遮挡内容、截断关键信息，甚至让点击目标失效；只按默认隐藏滚动条的状态验收无法发现此类问题。
- Evidence: 2026-11-12 dong4j 的智能发现详情截图：恢复建议文字与右侧滚动条重叠。
- Seen: 2026-11-12
- Status: active

### L-UI-002 子窗口背景材质必须实机验收

- Rule: 透明 child panel 想模糊下方主窗口时，使用 `NSVisualEffectView` 的 `behindWindow` 跨窗口采样，并注入 App 当前明暗外观；`withinWindow` 或轻量透明色只适用于明确确认的视觉方向，必须实机验收后再收口。
- Reason: child panel 与网页分别属于不同窗口层，`withinWindow` 只能混合自身空面板；仅降低透明遮罩又会让后台文字过度可读，一次静态截图不足以判断层级、材质和主题组合。
- Evidence: commit `f2f44339`、`9feb2c37`
- Seen: 2026-11-14
- Status: observing

### L-UI-003 动效修复先定位层级并对照参考实现

- Rule: 修改列表、详情、Hero 或阅读器前，先盘点共用宿主的全部入口，区分外层路由、稳定 Scaffold、Hero 子树、顶部渐变、文件栏、骨架和 WebView 文档交接各自拥有的动画；有参考页面时直接核对参考实现的触发状态、时长和减少动态降级。选择变化先让 Hero 和渐变用选中行元数据原位交接，详情返回后原位补齐；退场与骨架只作用于 Hero 下方，同一条目切文件时文件栏保持稳定，阅读器等当前文档就绪。
- Reason: 探索详情曾先修 README 残影又暴露 Hero 闪动；Gist 又把整栏、Hero 和骨架耦在同一可见性状态里，导致切条目时顶部连渐变一起消失。拆开“选中行即时 Hero / 详情补齐 / 正文退场 / WebKit ready”四层后才与趋势、周刊、探索一致。
- Evidence: commit `f3274a22`、`521253a3`、`379578d4`、`72c68845`、`60f4c560`、`19fc309c`、`d65b4d49`、`c49f9a31`；`Starcat/Features/Gist/GistViews.swift:336`、`Starcat/Features/Gist/GistViews.swift:379`、`Starcat/Features/Gist/GistViews.swift:478`；`StarcatTests/GistServiceTests.swift:213`；2026-11-30 界面已由 dong4j 确认。
- Seen: 2026-11-15, 2026-11-17, 2026-11-27, 2026-11-28, 2026-11-29, 2026-11-30
- Status: active

### L-UI-004 新工作区首版必须绑定原型与状态验收契约

- Rule: 新的多面板工作区、图谱详情抽屉和自定义阅读器在首个功能提交前，必须把原型尺寸、字号、悬停反馈、节点缩放、最近入场列表、选中 / 空 / 错误 / 删除后选择、键盘可达性和列表详情动效写成可验收契约；禁止把通用布局先合入，再靠反复视觉返工补齐。
- Reason: 星标历史图谱合并后又补悬停反馈、720pt 抽屉、最近入场列表和中心头像等比缩放；Gist 管理也在三轮自审前后补卡片配色、文件标签动效、字号、分页、刷新状态和删除后选择。
- Evidence: commit `1e627dfd`、`bd252f84`、`9224e1b3`、`ab5a0c87`、`1441d254`、`43cf779e`、`3e1e1442`、`64fb10c9`、`19fc309c`、`4549231c`、`558b2be1`、`c0c83c86`、`00261840`、`bdba7ce8`、`5e1a2e8f`
- Seen: 2026-11-27, 2026-11-28, 2026-11-29
- Status: active

### L-UI-005 2D 图谱按数据桥、画布命中和详情宿主分层交付

- Rule: 新增或修改 2D 图谱时，先检查能否复用 `FollowGraphWebView` 的离线 Canvas、Input / Events 桥、逐个入场、镜头保持和共享浮卡。原生层持有图语义、数据 revision、选择、视口、业务状态和详情；渲染层只绘制节点、边、hover 反馈并发送事件。数据与命令按 revision 拆分，搜索、选择、头像或主题变化不得整图重传；详情面板保持稳定宿主，支持独立关闭、Esc、选中态同步和过期回调丢弃。
- Reason: 标签图谱复用关注者 2D 画布后，星标历史又复用同一桥接；但新宿主仍先后出现覆盖层布局重入、WebKit 命中吞掉鼠标移动、节点 hover 失效、中心头像缩放不随镜头变化、详情面板不可关闭和点选回调重开。只跑 renderer 替身测试不能证明真实窗口的命中、tracking area、镜头缩放和关闭顺序。
- Evidence: commit `ffce8f40`、`9d2ec4cf`、`9e1fb9fd`、`455bd623`、`bd252f84`、`9224e1b3`、`1441d254`、`da9d2651`
- Seen: 2026-11-20, 2026-11-21, 2026-11-29
- Status: active

## 发布、协作与提交

### L-RELEASE-001 发布动作需要当前显式授权

- Rule: 打包、签名、公证、上传、App Store 提交、服务器发布、tag、push 和产物覆盖必须在当前消息中明确授权；Agent 平时只修改脚本、写文档或给出命令。
- Reason: 发布动作会创建外部可见产物、覆盖远端状态或消耗一次性审核窗口；构建成功不代表允许发布。
- Evidence: `AGENTS.md § 铁律 #3`
- Seen: 2026-09-13, 2026-11-12
- Status: active

### L-I18N-001 本地化按全语言集合交付

- Rule: 新增或修改国际化文案后覆盖当前全部支持语言，核对占位符、编译资源、长文案布局和审核状态；语言集合以 `AppLocale` 与 `supports/starcat-localization/locales.json` 为准。
- Reason: 只补中英文或复制英语会让未翻译内容伪装成已完成；AI 初稿和 `needs_review` 不能当作人工审核完成。
- Evidence: `AGENTS.md § 国际化规范（i18n，强制）`
- Seen: 2026-10-21, 2026-11-12
- Status: active

### L-I18N-002 原生标题与格式化不自动继承 locale 环境

- Rule: 原生 `navigationTitle`、Foundation 数字和日期格式化不能假设继承 SwiftUI `\.locale`；入口用 `String.l10n`，格式化显式传入应用 locale，并在真实 UI 中验收。
- Reason: AppKit 原生标题和 Foundation formatter 可能回落系统语言；英语运行时兜底会掩盖其它语言漏项，导致同一页面混用语言。
- Evidence: commit `a7c42531`、`c6f09022`
- Seen: 2026-11-13, 2026-11-17
- Status: observing

### L-TASK-001 双端任务状态必须回读

- Rule: Multica 与 GitHub 的关闭、取消、父子任务和 Project 状态需要分别完成并回读；任一端失败时记录“同步待补”，不能宣称双端完成。
- Reason: 当前没有自动关闭同步；只改一端会让执行入口和交付证据漂移。
- Evidence: `AGENTS.md § Multica 与 GitHub Issue 同步`
- Seen: 2026-10-07, 2026-11-12
- Status: active

### L-GIT-001 提交只表达一个主题

- Rule: commit type、scope 与实际语义一致；互不相关的能力、修复、重构和文档拆分提交；功能、测试和文档只有服务同一结果时才同提交。提交前盘点完整脏区，共享文档按 hunk 拆分，只带走当前功能的精确路径。
- Reason: 混合提交无法稳定生成更新日志，也难以独立回滚、审查和归因；并行任务常把星标图谱、跟随图谱文档与当前动效修复留在同一工作区，必须避免按文件名或全量 `git add` 归组。
- Evidence: `docs/5-规范/Git-提交规范.md:44`、`docs/5-规范/Git-提交规范.md:54`、`docs/5-规范/Git-提交规范.md:81`、`docs/5-规范/Git-提交规范.md:124`、commit `379578d4`、`7bcbd648`、`89c001c2`、`d6cf53da`
- Seen: 2026-11-12, 2026-11-21, 2026-11-28, 2026-11-29
- Status: active

