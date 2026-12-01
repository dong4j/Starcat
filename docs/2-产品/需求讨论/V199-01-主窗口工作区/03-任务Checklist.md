# V199-01 主窗口工作区 · 任务Checklist

> 基线 `feature/1.9.9@7700bd56`。2026-12-01 dong4j 已确认本项产品决策，仅授权回写文档。开发尚未授权，实施与验收待执行。

## 审阅与实施清单

### 阶段 0 · 独立开工门槛

- [x] 产品决策 01-A、01-B 已确认，窗口会话寿命与导入返回来源见[需求文档](01-需求文档.md)。
- [ ] 收到 dong4j 单独授权 V199-01 开发。

当前仅完成文档回写，实施、测试与实机验收均待执行。

### 阶段 1 · 统一入口和渠道

- [ ] 列全菜单、状态栏、快捷键、仓库上下文、已有命令入口，逐一给出主窗目标和渠道条件。
- [ ] 依据已盘点的入口逐个改接，覆盖 RAG 工具栏、智能集合、引导和两个索引任务入口，Agent 菜单及状态栏，Skill 定位与导入。重复请求、主窗关闭／最小化、未就绪再消费各测一次。
- [ ] 核对 App Store 只显示 RAG、Direct 三面、免费本地模型、付费墙优先级和无模型提示。只有成功进入才计入引导完成；App Store 构造本机库、扫描器和 watcher 的次数为零。

依赖阶段 0。用隔离的渠道门禁、模型工厂计数和主窗激活动作回放 A4、A5。可复用[状态栏导航测试](../../../../StarcatTests/StatusBarNavigationTests.swift)、[AI 门禁测试](../../../../StarcatTests/AppSettingsTests.swift)和[Skill 入口测试](../../../../StarcatTests/SkillWorkspaceTests.swift)。

### 阶段 2 · 宿主和分面寿命

- [ ] 建立底部升起的全高宿主，保持底层三栏视图身份。按 1440 × 878 pt 和 1440 × 763 pt 两组尺寸核对标签、收起、分隔条、交通灯、悬停和焦点范围。
- [ ] 将 RAG/Agent 运行状态与面板可见性分离；切换面板期间同一回答持续输出并保留草稿。
- [ ] 用可控流在切面前后各发送一段，再发完成事件，断言同一会话只有一次请求及一条完整回答。复测同一 Agent 指令、待审批 run、RAG 未发草稿与附件；切号后迟到结果不能进入新账号。
- [ ] 保留普通收起的首行及偏移。主动元数据下钻、外部仓库链接和原仓被移除分别回放，检查显式目标优先以及稳定空态。

依赖阶段 1 的门禁和就绪路由。A1、A2、A6、A8 使用隔离数据库、模拟流与临时文件。已有覆盖在 [RAG 会话与草稿](../../../../StarcatTests/KnowledgeRAGCoreTests.swift)、[Agent 模型](../../../../StarcatTests/AgentWorkspaceViewModelTests.swift)与[栏宽持久化](../../../../StarcatTests/WorkspaceColumnWidthPersistenceTests.swift)。

### 阶段 3 · Skill 和旧窗口交接

- [ ] 接通本机 Skill 的目录、定位和导入目标，和 V199-02 合并后验证指定目标只消费一次。
- [ ] 替换原三个独立工作区入口，保留具有独立用途的辅助窗口；验证缺少主窗时可恢复。
- [ ] 从主窗及独立仓库详情各走一次「查看使用位置」「添加到库」。分别验证已有审核不被替换、取消不写入且回到原仓库与滚动位置，本机库或商店发起时回原面板、挂起的来源 sheet 不遮住目标、启动本机库观察一次。应用升级带旧 Scene 恢复记录时只出现主宿主。

依赖阶段 2。先用基线 `SkillWorkspaceView` 占位页完成 01；02 获独立授权并交付后才联验同仓多 Skill／商店离线回库。A3、A4 参考[仓库导入测试](../../../../StarcatTests/SkillRepositoryImportTests.swift)和[库环境测试](../../../../StarcatTests/SkillLibraryEnvironmentTests.swift)。

### 阶段 4 · 双渠道验收

- [ ] 验证 Esc、快速切换、收起后的选中仓库与滚动锚点、换账号、Reduce Motion、双渠道及 17 种语言。
- [ ] 回归普通 CLI 和 MCP 的现有业务入口、无窗口问答与 Skill 查询、公共写入关闭、指定仓库 `open_url`，记录是否打开了任何额外窗口。[公共能力测试](../../../../StarcatTests/StarcatMCPPublicCapabilityTests.swift) · [仓库深链测试](../../../../StarcatTests/RepositoryDeepLinkTests.swift) · [Widget 深链测试](../../../../StarcatTests/WidgetAppDeepLinkTests.swift)
- [ ] 实施后按 `L-BUILD-001` 关闭 Xcode IDE，使用 `make test TEST_ARGS="-only-testing:StarcatTests/StatusBarNavigationTests -only-testing:StarcatTests/SkillWorkspaceTests"` 起测，再覆盖上述 RAG、Agent、Skill、URL 和公共能力套件。状态寿命改动按项目入口分别 `make build-direct`、`make build-appstore`。
- [ ] 记录定向测试结果及真机验收记录。与其他任务独立申请交付验收。

依赖阶段 1–3。按 A1–A8 留存测试名称、两渠道结果及实机观察，包括 Esc 一次一层、输入法和读屏、深页首行与 README 小节、回答条数及原审核目标。Direct 1.9.9 Beta 与 App Store 2.0.0 的发布归属见[版本计划](../../../4-工程进度/版本迭代/1.9.9-迭代计划.md)。本次授权止于规划，开发、测试、双渠道构建和界面验收均待后续执行。
