# X 探索入口任务 Checklist

> 2026-11-27 本地交付。`[x]` 表示本地实现和对应自动化证据齐备，`[~]` 表示还有评审、实机或真实上游事项。

| 顺序 | 状态 | 任务 | 完成证据 |
| --- | --- | --- | --- |
| X-T1 | [~] | 交付 Pen 画板并评审入口顺序、筛选、有效来源及展示范围。 | 基线 `d409b411` 提供 [Pen](原型/X探索.pen)、[X01](原型/主界面.png)、[X02–X13](原型/画板/) 和实施参照图。按已授权范围实施，实机对照评审待完成。 |
| X-T2 | [~] | 验证 X 用户时间线的数据来源、允许的展示与留存范围、成本、覆盖和故障恢复。 | `aee3764f` [核验记录](X数据源核验.md) 给出两条真实帖子到仓库的链路，含一次仓库迁移和两个不入选的对照样本。已核对官方计价、分发、失败恢复。X-A1 的名单、获批凭据、留存和展示许可、频次、实际成本、一周覆盖及延迟待确认。 |
| X-T3 | [x] | 先定稿客户端和服务端共享的目录、证据、版本与分页契约，再实现采集、GitHub 元数据及发布候选快照。 | App `ad2b2c85` 先提交[目录契约](目录契约.md)和两份 JSON；Discovery `650857b`、`9ec9418` 后实现采集、归属回查、原子发布和 ETag。回环覆盖 GitHub ID 合并、同帖去重、多帖来源、确认失效、部分失败保留旧版、限流及恢复（X-A2、X-A4）。 |
| X-T4 | [x] | 接入客户端缓存、查询、筛选、排序、刷新与分页。 | App `6167173d`、`de9b48f6`、`131bcd4e`。SQLite fixture 验证冷缓存、重开、304、离线保留、已知空目录、服务切换、账号与主语言取交集、同时间稳定排序、追加无重复及 A→B→A 拒绝迟到结果（X-A3–X-A5）。侧栏预取本地摘要。 |
| X-T5 | [~] | 接主窗口分类、仓库卡片与详情证据。 | App `de9b48f6` 复用统一卡片和 `DiscoveryDetailView`。X01/X02/X10/X11/X13 对应来源胶囊、切换仓库和全部原帖，X03–X05/X09 对应筛选及空交集，X06–X08/X12 对应缓存、重试及已知空目录。列表与共享详情定向测试通过。仓库动作、README 就绪、明暗和键盘仍待实机走查。 |
| X-T6 | [x] | 注册列表、来源及显式刷新工具，验证 App、CLI 和 MCP 调用。 | App `61f8a0af` 登记 `CAP-160`–`CAP-165`，发布四个工具。实际 Go CLI 和 stdio MCP 经回环与 App 本地查询得到同序列表及全部已缓存来源。来源缺失返回 `cache_hit=false`。验证默认预览、显式写入、写开关关闭、旧目录令牌及公共登记（X-A6）。 |
| X-T7 | [~] | 执行客户端及服务端自动化检查、双渠道构建、国际化和实机验收。 | Swift 60 项、Discovery 与聚合验证、双渠道 build-only 和各 17 语言编译资源校验通过。GUI、人工译审与真实上游尚待验收。 |

## 工作区与装配

| 项目 | 本机路径、分支与版本 |
| --- | --- |
| App | `/Users/dong4j/orca/workspaces/Starcat/x-explore`，`dong4j/x-explore`，基线本地 `dev@de0d5f8f`，双渠道构建代码 `f0a25763`。 |
| Discovery | 本 worktree 的 `supports/starcat-discovery-api`，独立 clone，`codex/x-explore`，基线本地 `dev@3a4e7b4`，提交 `650857b`、`9ec9418`。 |
| 聚合验证 | `build/x-projects-gateway/go.work` 对应原聚合仓 `/Users/dong4j/Developer/1.AI/ai-incubator/Starcat/supports/starcat-api` 的本地 `dev@0a8ca41`，Discovery 模块指向本 worktree 的隔离 clone。生产依赖锁仍沿用既有 revision。 |
| CLI 和 Skill | 本 worktree 的 `supports/starcat-cli` 为 `main@50cad83`，`supports/starcat-skill` 为 `dev@3aed05b`。复用现有通用命令及 MCP 桥接。 |

## 可复现检查

- Swift 执行下方正式入口，60 项、7 个 Suite 通过，包含 `realCLIAndMCPShareTheAppQuery` 和 `publicPreviewAndRevisionPinning`。`bash scripts/tests/test-tag-graph-cli.sh` 可准备 `build/tag-graph-cli-fixture`，并复测其原有标签图谱用例。X 专题日志 `build/x-projects-acceptance-final.log`。

  ```sh
  make test TEST_ARGS="-only-testing:StarcatTests/XProjectsRepositoryTests \
  -only-testing:StarcatTests/XProjectsListTests -only-testing:StarcatTests/LinuxDoAPITests \
  -only-testing:StarcatTests/DiscoveryDetailPresentationTests -only-testing:StarcatTests/ListPaginationPolicyTests \
  -only-testing:StarcatTests/StarcatMCPPublicCapabilityTests -only-testing:StarcatTests/ReadmeWebViewTests"
  ```

- 自审修复 `ae714450` 移除了初始化期间跳过复查的界面守卫，网络请求仍由仓储按服务去重。以同一份源码运行上述各套件和 `TagGraphTransportTests`，61 项、8 个 Suite 通过，日志为 `build/x-projects-coordinator-tests.log`。
- 大目录 fixture 为 2,000 仓库、4,000 条证据，首批解码并交付 20 张卡片的 DTO，继续读取第 21–40 条并保留当前选择。进入本地查询至列表模型赋值两次分别为 6.50 ms、6.44 ms。实机首次可见帧、快速滚底和 README 就绪时间待测。
- Discovery `9ec9418` 使用 Go 1.26.11 运行 `go test ./internal/xprojects ./internal/handler ./server`、`go test -race ./...`、`go vet ./...`、`go build ./...`，全部通过。测试上游为本机回环。日志 `build/x-projects-discovery.log`。
- 聚合在本机 `go.work` 装配下运行 `go test ./cmd/server ./internal/gateway`，两个包通过。`go list -m -f '{{.Path}} {{.Dir}}'` 确认 Discovery 实际来自隔离 clone。日志 `build/x-projects-gateway.log`。
- `python3 scripts/check-public-capabilities.py` 通过 144 个工具、193 条登记核对。CLI `go test ./...`、`go test -race ./...`、`go vet ./...` 和 `go build -o <本地路径> ./cmd/starcat` 通过。Skill `python3 scripts/validate_contract.py --cli <本地 CLI> --app-root <App worktree>` 通过。
- `make build-appstore`、`make build-direct` 均通过 build-only 编译与产物校验，日志 `build/x-projects-appstore-final.log`、`build/x-projects-direct-final.log`。首轮 App Store 构建中 Git HEAD 变更导致 Widget 与宿主版本不同，固定源码版本后复测通过。
- 新增 9 个本地化 key、17 种语言，共 153 项。已用 `AppLocale` 与本地化仓 `b267e19` 的 `locales.json` 比对语言集合，逐项核对占位符及双渠道编译后的 `.lproj/Localizable.strings`。144 个译文继续标记 `needs_review`，人工审核、长文本和最大字号实机检查待完成。

## 服务目录回环记录

这段记录用于服务目录联调。公开客户端的个人关注走[本机授权验收](#本机授权验收)。本机 [fixture 脚本](../../../../scripts/serve-x-fixture.py) 提供 X 目录验收数据。`/healthz` 用于匿名探活。「测试并保存」请求 `GET /api/v1/ping`，使用 Discovery 路由头和 Bearer Key。成功响应须包含 `data.service = "discovery"` 和布尔值 `data.ok = true`，本地服务另返回 `data.version = "fixture"`。缺少或错误的 Key 返回 401。

```sh
python3 scripts/serve-x-fixture.py --host 127.0.0.1 --port 5017 --api-key starcat-local-fixture
```

1. 在可见「服务目录」的联调构建中打开「设置 → 自定义服务 → 探索服务」，地址填 `http://127.0.0.1:5017`，API Key 填 `starcat-local-fixture`，点击「测试并保存」。成功时显示「可达」和版本 `fixture`，「当前生效」显示本机地址。
2. 打开「探索 → X 项目」。未筛选时有 3 张样例卡片，分别打开来源，可见 `antigravity-usage-monitor` 的 3 条原帖、`antigravity-wallpaper` 的 1 条和 `example/widget` 的 1 条。账号、原帖及其链接为本地测试数据。
3. 5017 只提供 X 验收数据。验收完毕后，点探索服务地址右侧的重置按钮，恢复内置服务，再查看发现流、热门或新发布。

2026-11-28 复验，`ServiceHealthCheckerTests`、`ServiceConnectionSettingsTests` 和 `XProjectsRepositoryTests` 共 25 项通过。`localFixtureSupportsSettingsAndSources` 在临时端口使用实际客户端校验设置、触发保存回调、读取目录及全部原帖。日志为 `build/x-projects-settings-acceptance.log`。HTTP 回环另覆盖 200/304、过期修订的 409 和未知仓库的 404。此前 `f0a25763` 已验证 SIGINT 和 SIGTERM 退出。

按[画板走查顺序](README.md)继续核对 X01–X13、键盘、明暗、Reduce Motion、首批可见与 README 加载。真实账号的七日验证、费用及字段分发授权见 [X-T2 门槛](X数据源核验.md#进入生产前仍需的证据)。

## 公开主页预研记录

以下是 2026-11-28 的旧版公开主页调研。当前客户端的流程见[本机授权验收](#本机授权验收)。

1. 打开 `dong4j/x-explore` 的 Direct，进入「探索 → X 项目 → 来源与账号」，确认选中「我的关注」。输入 `@geekbb` 或 `https://x.com/geekbb`，点击「添加账号」。这一路无需设置 `5017`、X Cookie 或开发者 Token。
2. 等待加载，点击一张仓库卡片，在右栏打开 X 来源。进入原帖后核对确实出现该 GitHub 链接。结果随公开主页返回的数据变化。首批和追加仍按最多 20 条。
3. 在弹层添加另一个账号，点击账号名切换该作者的选择状态。点账号行的「在 X 打开」图标，确认默认浏览器打开对应主页。重复输入同一账号的主页链接时应提示已关注。测试格式错误、真实空结果与首次读取失败，确认每个状态都有可用操作。
4. 断网后刷新，查看已有卡片与原帖入口。恢复网络后在弹层重试单个账号。退出并重开 App，确认名单、可用目录与来源恢复。
5. 移除一个账号，验证其独有的来源消失，共享仓库保留其他原帖。移除最后一个账号后能再次添加。在明暗主题分别检查弹层宽度、键盘回车和列表交接。
6. 对照全局筛选检查胶囊样式和语言图标。分别选中多个账号、多个语言，再点任一已选项应只取消这一项。确认浮层保持打开、列表按组内并集及组间交集从首批加载。点「全部」清空单组，重置筛选清空两组并保留搜索词。首张卡片从列表顶部完整显示，分页失败时可从列表下方重试。
7. 在「来源与账号」切到「服务目录」，确认「自定义服务」打开对应设置页。检查两种来源下的内容与标题左对齐，以及不同窗口宽度、界面字号和减少动态效果下的切换表现。

| 项目 | 自动验证记录 |
| --- | --- |
| 真实添加 | 2026-11-28 在 Starcat 测试宿主以空关注名单调用与添加按钮共用的 Store。测试从 `@geekbb` 的公开主页读出 8 个核验通过的仓库，包括 `elviscjn-cjn/antigravity-context-viewer`，可回到原帖 `2126321838976532718`。本次复测无需 X 凭据、GitHub 登录或 mock 服务。首轮遇到公开请求限流，后续复测通过。 |
| 回归 | `XProjectsFollowingTests`、`XProjectsRepositoryTests`、`XProjectsListTests`、`StarcatMCPPublicCapabilityTests` 合计 32 项通过。覆盖输入、去重、异步失败与重试、受保护账号撤下、离线回读、移除来源、分页和实际 CLI／MCP 回环。 |
| 本地化 | 19 个新文案覆盖当前 17 种语言，目录校验通过。译文和长文案布局待人工走查。 |
| Direct | `make build-direct` 通过构建、版本与签名校验。验收产物为当前 worktree 下的 `build/DerivedData-NoSandbox/Build/Products/Debug/Starcat.app`，界面操作待联合验收。 |
| 中栏与账号弹层调整 | X 目录、个人关注、列表和分页策略共 4 套定向测试，20 项通过，1 项真实联网用例按条件跳过。新增 3 个文案的 17 种语言均核对了 Xcode 编译资源，译文和界面待人工验收。 |

筛选与关注沿用现有查询和管理能力。打开 X 主页和设置页属于界面导航，CLI／MCP 暴露不适用。

公共服务的集中采集验收条件见 [X-T2](X数据源核验.md#进入生产前仍需的证据)。

## 本机授权验收

| 编号 | 状态 | 场景与证据 |
| --- | --- | --- |
| X-O1 | [x] | 从「关注账号 → 管理 X 连接…」进入「X 平台」。页内提供控制台入口、回调复制和 Client ID 输入。测试验证 PKCE、本机回调、取消和拒绝旧回调、换应用失败后保留原连接、按需续期、本机清理和撤销失败。 |
| X-O2 | [x] | 添加只写名单，显式读取每账号最多 20 条帖子。验证旧缓存继续使用，证据与游标一起落盘，失败续读，暂停中途请求，以及账号保护后撤下该账号的证据。 |
| X-O3 | [x] | CLI 和 MCP 查询仅用缓存。批量刷新默认预览，实际执行需要 `allow_x_api` 并返回任务。单账号刷新和更早帖子沿用相同额度确认。 |
| X-O4 | [x] | 2026-11-28，dong4j 在 Direct 验收真实授权与读帖。X 控制台接受 `http://127.0.0.1:51793/x-oauth-callback`，Starcat 连接后展示了来自公开账号的仓库和原帖。 |
| X-O5 | [ ] | 真机核对深浅外观、键盘、Reduce Motion、长译文、关注弹层及设置定位。依据实际用量确认已缓存来源的复核周期。 |

2026-11-28 定向测试共 81 项、9 个套件通过，覆盖授权、个人关注、目录、分页、设置、恢复出厂及实际 Go CLI／stdio MCP 回环。`make build-direct`、`make build-appstore` 均通过 Debug 构建和产物校验。公共能力静态检查通过 146 个工具、196 条登记。X 授权的 29 个新增 key 和服务名称的 7 个新增 key 均覆盖 17 种语言，人工译审待验收。

补齐接入步骤后重新执行下列定向测试，84 项、9 个套件通过。真实 HTTP 回环先拒绝错误 `state`，再接收正确回调。换 Client ID 失败后还能使用原连接。Direct 和 App Store 的 Debug 构建与产物校验通过。新增 11 个文案 key 覆盖 17 种语言，已逐项验证测试和 Direct 构建的编译资源。

```sh
make test TEST_ARGS="-only-testing:StarcatTests/XProjectsAuthorizationTests \
-only-testing:StarcatTests/XProjectsFollowingTests -only-testing:StarcatTests/XProjectsRepositoryTests \
-only-testing:StarcatTests/XProjectsListTests -only-testing:StarcatTests/AuthSessionWebFlowTests \
-only-testing:StarcatTests/ThirdPartyServiceTests -only-testing:StarcatTests/ServiceConnectionSettingsTests \
-only-testing:StarcatTests/StarcatMCPPublicCapabilityTests -only-testing:StarcatTests/AppDataResetServiceTests"
```

直接读取真实帖子需要按设置页指引登记本机回调并填写个人 X 开发者应用的 Client ID。X-O4 已验证真实授权和读帖，X-O5 继续核对改版界面与实际 API 用量。配置步骤见[真实数据验收](实现方案.md#真实数据验收)。

2026-11-28 界面收尾验证通过 88 项定向测试、10 个套件，以及 Direct 和 App Store 的 Debug 构建和产物校验。本机 HTTP 回环验证了无效 `state`、保存凭据后返回成功、拒绝授权和兑换失败。9 条新文案的 17 种语言已逐项核对两套构建产物，译文人工审核和新版界面实机验收待完成。

2026-11-29，dong4j 确认 Direct 1.9.8 Beta 1 交付范围内的本机授权、读帖、新版界面及译文已通过验收。本机采集走个人授权的 X 客户端及 GitHub 仓库核验，结果留在本机，不依赖 Starcat Discovery API；中心目录不在本次交付或生产验收范围。

CLI 与 MCP 暴露评估为不适用。设置指引、时间和原帖浮层属于界面调整，浏览器回调结果属于用户交互式授权。

### 三轮自审

1. 授权验证覆盖回调地址、一次性 state、超时及旧浏览器回调。X 和 GitHub 各自存储凭据。恢复出厂时先取消运行中的授权和读取。
2. 数据验证覆盖同仓多原帖、空页、历史结束、受保护账号、暂停、失败后续读和已存在的 SQLite 缓存。空首批也保持后续历史位置。
3. 交互和公共接口检查设置定位、明确的读取动作、额度确认、任务状态回读、静态登记和 17 种语言的编译资源。双渠道产物已校验，真机观感与人工译审随联合验收。

## 双路径读取与接入设置

- [~] 2026-11-30 已实现侧栏空缓存显示 `0`、主窗口管理关注与设置页折叠指引。未连接官方 API 时可无 Client ID 刷新公开主页；授权启用后由官方 API 读取并续读历史。公开主页刷新保留既有官方游标。
- 34 项定向测试在测试专用 ad-hoc 签名下通过。核对了 6 个新增文案在 17 种语言的编译资源，以及公共能力登记、Go CLI 测试与 Skill 契约。
- Direct 与 App Store 标准 Debug 构建曾因开发签名报 `errSecInternalComponent`；Direct 随后在登录会话构建并启动成功。
- 移除分发构建的 Debug 限制后，X 授权、关注、目录、列表和公共能力的 45 项用例通过，CLI／MCP 回环用例跳过。Direct Release 无分发签名构建通过，确认包含公开主页读取器。已签名安装包的界面刷新待实机验收。
