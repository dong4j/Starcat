# Gist 管理闭环任务 Checklist

> 2026-11-27 完成本地实现和自动化验证，真实 GitHub 账号及桌面交互待 dong4j 联合验收。

工作树为 `/Users/dong4j/orca/workspaces/Starcat/gist-management`，分支为 `dong4j/gist-management`，基线为本地 `dev@de0d5f8f`。双渠道构建基于代码提交 `c0c83c86`。

| 顺序 | 状态 | 任务 | 完成证据 |
| --- | --- | --- | --- |
| G-T1 | [x] | 确认活动入口、Skills 式编辑器、Secret 默认值、补权方式与公共读取范围。 | 2026-11-27 确认实施。`G01–G22` 可编辑，`G03`、`G05`、`G20` 对应新建、编辑和放大。 |
| G-T2 | [x] | REST、账号能力核验、OAuth 补权和 PAT 更新。 | `GistAPITests` 与 `GistAuthorizationTests` 覆盖数字账号身份、取消与晚到回调、候选 PAT 校验、401、403 及限流（G-A1）。 |
| G-T3 | [x] | 账号隔离缓存、集合同步、正文按需加载与截断处理。 | `v30-gist-cache` 保留 v29 数据。Fixture 覆盖 A→B→A 独立磁盘库、晚到详情、部分同步、离线缓存及完整 raw 正文（G-A2、G-A5）。 |
| G-T4 | [x] | 活动左栏、中栏集合、筛选和右栏文件阅读。 | 共享分页、详情切换、Markdown、复制与 GitHub 跳转接入双渠道。Fixture 验证正文补齐保留列表身份、显式刷新换版及读取失败时右栏保留缓存（G-A2、G-A5）。 |
| G-T5 | [x] | 固定双栏新建和编辑，支持正文放大、改名、增删文件与草稿恢复。 | `RepoWorkspaceTests` 核对 1180 × 720 点窗口预算。标准布局正文为 867 × 558 点，放大为 1148 × 558 点。Fixture 覆盖文件身份、重名定位、丢弃确认、Secret／公开创建、原名差量、冲突与超时回读（G-A3）。 |
| G-T6 | [x] | 删除、邻项选择、链接访问与 Star 关系。 | Fixture 覆盖所有权、删除级联、列表先重载时的邻项和他人 Gist Star／取消。截断清单禁用编辑，删除确认提示清单不完整。链接权限错误可就地补权（G-A3、G-A4）。 |
| G-T7 | [x] | 公共目录、Schema、执行器和 CLI／MCP 文档。 | 登记 `CAP-141` 至 `CAP-148`。Fixture 覆盖只读检索、显式 Secret 详情、写门控、刷新任务及 CRUD／Star。CLI 通用路径和 Skill 命令契约核验通过（G-A6）。 |
| G-T8 | [~] | 双渠道构建、全语言配置和实机验收。 | App Store／Direct build-only 通过。两组 Swift 验证分别通过 84 和 13 项。两个产物均核对 52 个 Gist 键的 17 种语言。实机及译文验收见下节。 |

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

## 联合验收

- 用专用 GitHub 账号和 Gist 核对既有 OAuth、显式补权、PAT、取消、Secret／公开创建、编辑、删除及 Star 的远端回读，并用真实 CLI／MCP 客户端验证权限与账号边界。
- 对照 `G03`、`G05` 和 `G20` 核对实机尺寸、滚动和输入位置、焦点、明暗、键盘、减少动态效果及长译文。源码着色覆盖 Swift、JavaScript／TypeScript、Python、Shell、JSON 的短文本。其它文件支持原生纯文本阅读与编辑。
- 审核 17 种语言文案。联合验收通过后再申请总览登记。
