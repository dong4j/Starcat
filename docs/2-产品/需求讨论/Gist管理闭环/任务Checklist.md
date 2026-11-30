# Gist 管理闭环任务 Checklist

> 2026-11-27 完成本地实现和自动化验证。2026-11-29，dong4j 确认 Direct 1.9.8 Beta 1 交付范围内的 Gist 管理已通过人工验收；该版本尚未发布。

工作树为 `/Users/dong4j/orca/workspaces/Starcat/gist-management`，分支为 `dong4j/gist-management`，基线为本地 `dev@de0d5f8f`。首轮双渠道构建基于 `c0c83c86`，本次界面迭代的证据见下文。

| 顺序 | 状态 | 任务 | 完成证据 |
| --- | --- | --- | --- |
| G-T1 | [x] | 确认活动入口、Skills 式编辑器、Secret 默认值、补权方式与公共读取范围。 | 2026-11-27 确认实施。`G01–G22` 可编辑，`G03`、`G05`、`G20` 对应新建、编辑和放大。 |
| G-T2 | [x] | REST、账号能力核验、OAuth 补权和 PAT 更新。 | `GistAPITests` 与 `GistAuthorizationTests` 覆盖数字账号身份、取消与晚到回调、候选 PAT 校验、401、403 及限流（G-A1）。 |
| G-T3 | [x] | 账号隔离缓存、集合同步、正文按需加载与截断处理。 | 开发期 `v30-gist-cache` 已归并至 `v29-release-1.9.8`；既有 Gist 缓存原样保留。Fixture 覆盖 A→B→A 独立磁盘库、晚到详情、部分同步、离线缓存及完整 raw 正文（G-A2、G-A5）。 |
| G-T4 | [x] | 活动左栏、中栏集合、筛选和右栏文件阅读。 | 中栏首批和追加各最多 20 条，复用仓库卡片、类型图标和可见性胶囊。原生预览隐藏行号，按类型着色。Fixture 覆盖详情换版、原文读取与语法着色（G-A2、G-A5）。 |
| G-T5 | [x] | 轻量新建表单与固定双栏编辑，支持搜索、放大、增删、改名和 JSON 排版。 | `RepoWorkspaceTests` 核对 1180 × 720 点窗口预算。Fixture 覆盖可见性、首文件信息、草稿身份、重名校验、原名差量、冲突、超时回读及撤销重做（G-A3）。 |
| G-T6 | [x] | 删除、邻项选择、链接访问与 Star 关系。 | Fixture 覆盖所有权、删除级联、列表先重载时的邻项和他人 Gist Star／取消。截断清单禁用编辑，删除确认提示清单不完整。链接权限错误可就地补权（G-A3、G-A4）。 |
| G-T7 | [x] | 公共目录、Schema、执行器和 CLI／MCP 文档。 | 登记 `CAP-141` 至 `CAP-148`。Fixture 覆盖只读检索、显式 Secret 详情、写门控、刷新任务及 CRUD／Star。CLI 通用路径和 Skill 命令契约核验通过（G-A6）。 |
| G-T8 | [x] | 双渠道构建、全语言配置和本次交付验收。 | App Store／Direct build-only 通过。两组 Swift 验证分别通过 84 和 13 项；两个产物均核对 52 个 Gist 键的 17 种语言。2026-11-29 dong4j 确认 Direct 1.9.8 Beta 1 的交付范围通过人工验收。 |

## 2026-11-30 详情与编辑器调整

- [x] 验收去掉用户名的 Hero、统一尺寸的文件图标和移除格式化后的编辑器。切换 Gist 时 Hero 和透明工具栏渐变原位换数据，文件栏及正文在下方交接，骨架仅出现在 Hero 下方。2026-11-30 dong4j 确认界面效果。
- [ ] 核对明暗主题、窄栏布局、快速切换及同一 Gist 内的多文件切换。
- Gist API、授权、服务和工作区共 34 项测试通过，使用临时 ad-hoc 签名。公共能力登记校验通过。Direct 标准构建在 Aptabase 签名阶段报 `errSecInternalComponent`。
- Hero 切换修订后，`GistServiceTests` 和 `ReadmeDocumentReadyWebKitTests` 共 29 个用例通过。覆盖选中行立即供给 Hero、搜索丢失该行后仍保持元数据、详情补齐和旧 WebKit 就绪信号隔离。Direct 标准构建仍停在 Aptabase 签名。

## 本地验证

```sh
make test TEST_ARGS="-parallel-testing-enabled NO \
  -only-testing:StarcatTests/GistAPITests -only-testing:StarcatTests/GistServiceTests \
  -only-testing:StarcatTests/GistAuthorizationTests -only-testing:StarcatTests/AuthSessionWebFlowTests \
  -only-testing:StarcatTests/AuthSessionPATSignInTests -only-testing:StarcatTests/ListPaginationPolicyTests \
  -only-testing:StarcatTests/StarcatMCPPublicCapabilityTests -only-testing:StarcatTests/StarcatMCPRuntimeTests \
  -only-testing:StarcatTests/LocaleStoreTests"
make test TEST_ARGS="-parallel-testing-enabled NO -only-testing:StarcatTests/RepoWorkspaceTests"
make build-appstore
make build-direct
python3 scripts/check-public-capabilities.py
make -C supports/starcat-cli test
```

- Swift 定向测试日志为 `build/gist-delivery-tests.log` 和 `build/gist-workspace-tests.log`。首次扩展回归遇到既有 Decision HTTP 用例的动态端口冲突，随后复跑通过。
- 双渠道产物校验日志为 `build/gist-final-appstore.log` 和 `build/gist-final-direct.log`。提交期间的旧 Widget Git SHA 校验失败已通过固定代码提交后重跑解决。
- 公共能力检查对齐 148 个工具和 195 项登记。CLI `go test ./...`、`go vet ./...` 与 Skill 通用工具命令检查通过。日志为 `build/gist-capabilities.log` 和 `build/gist-cli.log`。
- 目录新增 52 个键，覆盖 `AppLocale` 和语言清单中的全部 17 种语言。JSON、占位符、增量差异与双渠道 `.lproj/Localizable.strings` 逐键一致检查通过。新增 AI 译文保持 `needs_review`。

## 界面反馈三轮自审

卡片与阅读提交 `3e1e1442`，编辑及排版提交 `64fb10c9`。

1. 核对卡片、阅读和布局。中栏取排序后的首文件，复用项目卡片与 Skills 的图标。右栏仍走现有文件加载和详情切换。文件搜索和正文工具区等高，编辑区按固定窗口剩余高度布局。
2. 核对草稿和编辑交互。定向运行 `GistAPITests`、`GistServiceTests`、`GistAuthorizationTests`、`RepoWorkspaceTests`，33 项通过，日志为 `build/gist-ui-verified-tests.log`。初测发现撤销只回滚控件文本，经修复后格式化、撤销与重做都发出正文变更通知。回归覆盖无效 JSON、原文已变化和重名时保留草稿。
3. 核对产物和本地化。`make build-direct` 和 `make build-appstore` 校验通过，产物均标记 `64fb10c`，日志为 `build/gist-ui-direct.log`、`build/gist-ui-appstore.log`。两个产物各验证了 10 个新增键的 17 种语言。160 项待审译文仍标记 `needs_review`，公共能力登记仍为 148 个工具和 195 项记录。

## 卡片与切换反馈复验

修订提交为 `19fc309c`。

1. 核对入口与配色。活动侧栏使用便笺图标，卡片底色和描边复用 `RepoRowSurface` 的首文件颜色。Secret 使用橙色，公开使用绿色，两套胶囊均按明暗主题调整底色和描边。
2. 核对加载与选择。首屏接入活动卡片入场，右栏保留旧 Gist 的展示值直至退场完成。按最后选择及当前文档的就绪状态交接，减少动态效果时关闭模糊和扫光。Gist、活动、WebKit 就绪及工作区共 6 个套件、91 项测试通过，包含重复点选保留正文的回归。日志为 `build/gist-acceptance-motion-final-tests.log`。
3. 核对产物。`make build-direct` 和 `make build-appstore` 均通过，两个产物的 `GitCommitHash` 都是 `19fc309`。日志为 `build/gist-acceptance-motion-direct.log`、`build/gist-acceptance-motion-appstore.log`。实际颜色与转场观感待实机验收。

分页复验覆盖「我的」和「已 Star」的完整缓存。36 条按 20、16 加载，56 条按 20、20、16 加载，首批即显示集合总数。同一查询重读保留已加载范围，换搜索词后回到首批。翻页和本地搜索均无 HTTP 请求。Gist 和共享分页 3 个套件共 28 项通过，见 `build/gist-middle-pagination-tests.log`。

## 联合验收

- 用专用 GitHub 账号和 Gist 核对既有 OAuth、显式补权、PAT、取消、Secret／公开创建、编辑、删除及 Star 的远端回读，并用真实 CLI／MCP 客户端验证权限与账号边界。
- 按 PRD 的 G-A2、G-A3 核对实机尺寸、搜索、切换、滚动、焦点、放大、明暗、键盘、减少动态效果和长译文。短文本着色覆盖 Swift、JavaScript／TypeScript、Python、Shell、JSON、Java、Lua 和配置文件，无后缀的合法 JSON 也可识别。长文件及未知类型提供原生纯文本阅读与编辑。
- 审核 17 种语言文案。联合验收通过后再申请总览登记。
