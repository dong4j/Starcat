# Starcat 分支登记

> 用途：记录仍然存在的 Git 分支为什么创建、当前由哪个 worktree 承载工作，以及下一步应如何处理，避免长期分支被遗忘或误删。
>
> 本文档记录的是分支的产品/开发意图；分支是否真实存在、HEAD 和 worktree 归属仍以 Git 命令输出为准。
>
> 操作规范：[`docs/5-规范/Git-分支与Worktree规范.md`](docs/5-规范/Git-分支与Worktree规范.md)
>
> 最后核对：2026-11-30

## 登记说明

所有分支与 worktree 的创建、切换、同步、合并和删除均遵循上方规范。出现以下情况时，必须在同一任务中同步更新本文档：

1. 创建、切换或恢复长期分支及独立 worktree。
2. 分支用途、开发范围、目标基线或 worktree 位置发生变化。
3. 分支合并、停放、废弃或删除。
4. 审查远端遗留分支并得出保留或删除结论。

短期分支如果能在同一次任务中完成创建、合并和删除，可以不登记；跨会话、跨 worktree 或暂时不能合并的分支必须登记。每次操作仍须以 Git refs、提交关系和 `git worktree list` 核对真实状态，不能只依据本表执行。

状态统一使用：

- `开发中`：仍承载未完成工作，禁止删除。
- `长期保留`：稳定主线或固定集成分支，不进入清理流程。
- `停放`：暂时不开发，但仍有未合并价值。
- `待审查`：用途或语义合并情况尚未确认，禁止直接删除。
- `已合并`：代码已进入目标分支，可以进入删除流程。
- `已废弃`：方案已被替代，经审查后可以删除。

## 全局搜索内容过滤工作区

`codex/global-search-content-filter` 由搜索优化提交 `61e9e9cf` 创建，承载
Search Center 内容过滤、误杀控制、来源胶囊筛选、主题适配与性能验证。
2026-11-13 将 `codex/global-search-optimization@d9e9439b` 经合并提交
`1b8002c7` 整合后，通过 `f6d4c194` 合入 `dev`。

2026-11-13 dong4j 明确要求清理两个搜索分支及其 worktree。删除前确认两分支均为
`dev` 祖先、独有提交为 0、`git cherry` 为空，worktree 无修改或未跟踪文件，
内容过滤关键源码与 `dev` 一致，本机 Secrets 配置与主工作区一致。
已通过 `git worktree remove` 和 `git branch -d` 删除两组本地工作区及分支。
后续开发与界面验收使用主工作区的 `dev`，本次未操作远端。

## 1.9.8 Beta 2 分支同步

2026-11-30 从主仓库 `58918ad2` 发布 Direct `v1.9.8-beta.2`，仅上传已签名、
公证的安装包到 GitHub Release。经 dong4j 授权，该提交已快进合入主仓库 `main` 并
推送两个分支；本工作区继续使用 `dev`，已发布 tag 保持不变。

官网、AI 大事内容仓和 Discovery API 的 `dev/main` 已同步至对应远端。推荐训练仓
的 `dev/main` 曾分别包含训练改进和模型历史，保留双方提交合并至 `0afba5b` 后已
推送两个分支，完整检查通过。

Sharing API 的本地与远端 `dev/main` 已对齐 `fdf70c1`；经 dong4j 确认，推送
`main` 触发 Go 检查及后续 GHCR 镜像流程。Atlas 的 19 笔本地提交已推送，其本地与
远端 `main` 均为 `612b933`；该仓库只使用 `main`。

## 当前分支

| 分支 | 位置 | 用途 | 当前状态 | 下一步 |
|---|---|---|---|---|
| `feature/1.9.9` | 本地 Starcat 根目录 worktree 与 `origin/feature/1.9.9`（配套仓目录见计划） | 从 `dev@33248ea1` 启动 1.9.9：主窗口工作区、Skill 商店、官网与手册更新。 | `开发中`；29 仓均从已核对的各自 `dev` 基线创建并切换；主仓版本分支已推送。 | 按 [1.9.9 Checklist](docs/4-工程进度/版本迭代/1.9.9-迭代计划.md) 逐项实施，验收后分别合回各自 `dev`。 |
| `dong4j/v199-02-skill-store` | `/Users/dong4j/orca/workspaces/fix-release-tests/v199-02-skill-store` | 从本地 `feature/1.9.9@7700bd56` 规划 Direct Skill 商店。 | `开发中`（文档阶段） | 需求、实现方案和 Checklist 单独确认后实施，验收后合回 `feature/1.9.9`。 |
| `dong4j/v199-04-history-scope` | `/Users/dong4j/orca/workspaces/fix-release-tests/v199-04-history-scope` | 从本地 `feature/1.9.9@7700bd56` 规划按分类设置历史浏览范围。 | `开发中`（文档阶段） | 需求、实现方案和 Checklist 单独确认后实施，验收后合回 `feature/1.9.9`。 |
| `dong4j/v199-07-icloud-sync` | `/Users/dong4j/orca/workspaces/fix-release-tests/v199-07-icloud-sync` | 从本地 `feature/1.9.9@7700bd56` 规划双渠道 iCloud 用户数据同步。 | `开发中`（文档阶段） | 需求、实现方案和 Checklist 单独确认后实施，验收后合回 `feature/1.9.9`。 |
| `codex/v199-r01-dependency-model-audit` | `../Starcat-v199-r01-dependency-model-audit` | 从 `feature/1.9.9@cf43a479` 核查依赖与本地模型；同步本地 `feature/1.9.9@b860dbf5` 后分批验证升级。 | `开发中` | 保留审计提交 `6731818e`；验收后合回 `feature/1.9.9`。 |
| `dong4j/x-explore` | 本地分支保留，原 Orca `x-explore` worktree 已不在登记中。 | 从 `dev@de0d5f8f` 开发「探索 → X 项目」，按 [X Checklist](docs/2-产品/需求讨论/X探索入口/任务Checklist.md) 分功能提交。 | `已合并`；2026-11-28 经 `d2aa9e1f` 合入本地 `dev`，116 项定向测试和双渠道构建通过。真实 X 授权与读帖已验收；2026-11-29 dong4j 确认改版界面和译文已验收。 | 2026-11-29 已对齐主工作区三个独立仓的本地 `dev/main`：Discovery `9ec9418`、CLI `50cad83`、Skill `3aed05b`；保留 `.x-explore-recovery-ib1utwo9` 恢复副本，未推送或部署。 |
| `dong4j/docs-app-wide-performance` | 本地 Orca worktree：`/Users/dong4j/orca/workspaces/Starcat/bonnethead` | 发版前全仓性能审查与审查 Skill；2026-11-22 起 dong4j 授权扩展为承载全仓性能优化专项修复（P0-1 起逐项修复，见 `docs/4-工程进度/全仓性能优化专项/checklist.md`）。 | `已合并`；2026-11-22 先将本地 `dev`（21 个独有提交）合入本分支（合并提交 `e6ef6042`，解决 `SemanticSearchService` 语义排序与 `ActivityView` 任务身份两处冲突，并适配 dev 侧 `snapshotPayload` 压缩 BLOB 新 API，`StarringSubsystemTests` fixture 补提交 `1708b3b6`），在合并树上通过全量 4835 项 / 520 suites 单测（1 个已知 issue）及双渠道 build-only，再快进合回本地 `dev`（未 push）。2026-11-29 dong4j 确认人工性能验收已完成。 | 保留本地分支与 worktree 供验收；如需删除或推送远端，等待 dong4j 单独授权。 |
| `codex/skill-evaluator` | 本地 `../Starcat-skill-evaluator`；无远端专项分支 | 基于 `origin/dev@d436acf6`，为 Direct 的仓库 Skills 面板和本机管理窗口加入静态及 AI 评估、批量报告与 CLI/MCP 能力。 | `已合并`；2026-11-22 两次将 `dev` 合入本分支（`388f3bf8` / `4a49731e`），解决能力覆盖清单 CAP 编号、`StarcatMCPPublicFacade` init 与 `BRANCH.md` 冲突，并以 `eee16eea` 修复 `tasks` 初始化编译错误；在合并树上通过 121 项定向测试及双渠道构建，再经 `dab386de` 以 merge commit 合回本地 `dev`（未 push）。2026-11-29 dong4j 确认功能与 UI 已验收。 | 保留本地分支与 worktree 供验收；如需删除或推送远端，等待 dong4j 单独授权。 |
| `codex/repo-list-loading-motion` | 本地，`../Starcat-repo-list-loading-motion` | 从 `dev@df9db309` 统一星标、探索与活动中栏的列表切换及加载衔接。按[专题清单](docs/4-工程进度/中栏列表加载动效专题/实施Checklist.md)执行。 | `已合并`；2026-11-22 将 `dev` 合入本分支并解决 `HomeView` / `RepoListView` 两处冲突（保留 dev 洞察全窗口覆盖与专题 `MiddleListPageFade` 动效），再 fast-forward 合回 `dev`。 | 保留本地分支与 worktree；如需删除，等待 dong4j 单独授权。 |
| `codex/go-security-20261102` | 本地隔离 clone：`task-2/repos/Starcat`；无远端分支 | 从 `main`（`6908f483`）修复 SQLite 备份 helper 的安全构建基线，并统一跨仓 Go 工具链约定。 | `已合并`；2026-11-02 经确认以 fast-forward 合入 `main`（`a787c48`），未发布或操作生产数据。 | 保留本地分支；`dev` 同步与后续发布待单独授权。 |
| `dev` | 本地 + `origin/dev`；仓库根目录 worktree | 日常开发与功能集成主线。新功能完成验收后先进入这里，再按发布流程进入 `main`。 | `开发中`；2026-11-15 按 dong4j 要求经 `4712a2b6` 合入 Skill 管理 `3162ca5d`，包含研究文档、M0–M3 实现及开窗崩溃修复。dong4j 确认目前可用，后续优化与剩余验收直接在本工作区进行；每日推荐已合入本地 `dev`，2026-11-16 再整合列表与详情动效、七项性能修复及独立洞察图标改动；CLI/MCP 能力与浏览器配对经 `8eea1a1b` 合入，四个支持仓也已同步至各自 `dev`。2026-11-19 从 `d436acf6` 构建 Direct `1.9.6 Beta 1`。2026-11-23 从 `c6e510e0` 发布 Direct `1.9.7-beta.1`（GitHub prerelease、`starcat.ink` 开发 feed 与官网双语日志均核验），并提交发布器上传时限修复与发布审计落档。2026-11-29 快进至 `b90c1225`：v29-release-1.9.8 迁移收口、四处并发告警修复与交付验收登记，准备 Direct `1.9.8-beta.1`。 | 继续承载后续开发。每次发布后同步主仓库及全部 supports 独立项目的本地与远端 `dev/main`，新增变更不得回写已公开 tag。 |
| `codex/laya-mlx-swift-poc` | 本地；无独立 worktree、无远端分支 | Laya MLX 决策引擎 PoC 的历史分支。 | `已合并`；分支头 `706f6bff` 已是 `dev` 的 ancestor，独有提交为 0。 | 暂时保留本地分支；如需删除，等待 dong4j 单独授权。 |
| `codex/annual-report-210` | 本地 `../Starcat-annual-report` | #210 年度报告，复用个人知识画像统计，提供七章阅读、AI 解读和公开封面分享。 | `已合并`；2026-11-28 整合 `dev@675b82b8` 后通过 `14d332b0` 快进合入本地 `dev`，未推送。 | 保留分支和 worktree；2026-11-29 dong4j 确认实机、辅助功能及分享已验收，相关清单见[验收清单](docs/2-产品/需求讨论/年度报告展示与分享/02-任务Checklist.md)。 |
| `main` | 本地 + `origin/main`；仓库根目录 worktree（正式发布期间检出） | 远端默认稳定主线和发布基线。 | `长期保留`；2026-11-19 在 Direct `1.9.6 Beta 1` 发布后快进到 `d436acf6`，核实本地和远端 `dev/main` 均指向该提交。2026-11-23 在 Direct `1.9.7-beta.1` 发布收尾后随 `dev` 再次快进，发布器修复与发布审计落档随同进入 `main`。2026-11-29 在 Direct `1.9.8-beta.1` 发布后经 dong4j 确认随 `dev` 快进（含本登记），发布提交与整改落档同入 `main`；独立仓 docs/site/CLI 已各自同步。 | 保持稳定；发布收尾覆盖全部独立项目，回读远端 refs 确认同步结果，不改写已公开 tag。 |

2026-11-19 核对主仓库及 supports 下共 31 个独立 Git 仓库，`dev/main` 已对齐，
包括官网 `1264f7f`、CLI `4e0d274`、Homebrew CLI `7fdf7a7`，以及仅有本地分支的
`supports/ai-file-wall`。经 dong4j 授权，其余五仓的 `main` 均已快进并推送：
`starcat-docs` 为 `99d0ca9`，`starcat-sharing-api` 为 `a09d8d9`，
`starcat-trending-api` 为 `b8ae0d5`，`starcat-weekly-api` 为 `ec11487`，
`starcat-wiki-api` 为 `2e32951`；回读远端 `dev/main` 与本地对应分支一致。

2026-11-12 发布收尾覆盖主仓库及 supports 下共 31 个独立 Git 仓库。其中 30 个有
`origin`，逐仓核对本地 `dev/main` 与远端同名分支；`supports/ai-file-wall` 无远端，
只核对本地两分支。官网 `dev/main` 同步至日志补发提交 `edb3d662`，包含发布元数据
`4677526f`；线上双语日志已显示 `1.9.5 Beta 1`，正文与当次快照生成结果一致。
每日推荐独立 worktree 继续保留，不合入本次发布。

## 每周 AI 大事跨仓工作区

主仓分支 `codex/weekly-ai-events-mvp` 原基线 `dev@34b4554c`，正式化期间合入
`dev@8be24cc8`。2026-11-06 dong4j 明确授权合回 `dev`，后续直接在主工作区及
各独立仓的 `dev` 上开发；专项分支和 worktree 保留，不再承载后续开发。
2026-11-09 dong4j 确认功能完成，内容与 API 仓库以 `v1.0.0` 标记发布输入，
`origin/dev` 与 `origin/main` 同步；旧专项分支、远端分支和旧 worktree 删除。
两仓远端默认分支均为 `dev`；内容仓后续 CI 修复单独同步到 `dev/main`，
不改写已推送的 `v1.0.0`。Starcat 主仓已于 2026-11-09 将 `dev` 与 `main` 同步。

| 仓库 | 当前开发目录（主工作区下） | 已整合功能提交 | 当前分支与归宿 |
|---|---|---|---|
| Starcat | `.` | `f5e3895c`，合并前 dev 为 `d166608a` | `dev`；保留已合入的关注图谱等开发 |
| Weekly API | `supports/starcat-weekly-api` | `ed1402cb`，原 dev 为 `622a708` | `dev`；fast-forward，保留原日报 |
| 聚合 API | `supports/starcat-api` | `0c069881`，原 dev 为 `d2fcf37` | `dev`；fast-forward，沿用既有聚合部署 |
| 内容与 Skill | `supports/starcat-ai-events` | `737aff73`，包含业务操作手册 | `dev`；2026-11-09 发布输入固定 `v1.0.0`，不再使用专项分支 |
| AI Events API | `supports/starcat-ai-events-api` | `ddf410b1` | `dev`；2026-11-09 发布输入固定 `v1.0.0`，仍装配进聚合，不建独立 Fly App |

全局 `starcat-weekly-events` Skill 链接改指向主工作区
`supports/starcat-ai-events/skills/starcat-weekly-events`，使用该仓 `dev` 中的版本。
新两仓的本地配置和内容图片缓存一并衔接；不迁移或覆盖后端数据库。

2026-11-09 已清理原专项 worktree 及其支持仓 worktree 登记；主工作区的依赖仓库
保持各自现有分支。内容与 AI Events API 仓库已在主工作区恢复为独立 clone，
Git 元数据不再依赖旧专项目录，本地配置、图片缓存与发布状态保留。
部署固定 SHA 仍见 `supports/starcat-api/dependencies.json`；本次分支收尾不重新部署，
不修改内容与 API 仓库的 Private 状态。

## 推荐数据链路跨仓分支

2026-11-15 为每日推荐真实依据创建推荐后端专项 worktree：
`supports/starcat-recommend-api` 使用独立仓分支 `codex/daily-recommendation-evidence`，
位于 `../Starcat-daily-recommendation-cards/supports/starcat-recommend-api`，
基线为该独立仓 `dev@1ad1c21`。2026-11-15 dong4j 单独授权部署，聚合仓
`5fde215` 锁定推荐仓 `02b748e`，已发布为既有 `starcat-api` release 45；
来源证据、游标分页与原排序线上验证通过，活动模型不变。2026-11-15 推荐仓
经 `a0a8f45` 合入本地 `dev`，聚合仓 `5fde215` 已在其本地 `dev`。
dong4j 授权清理后，确认推荐仓专项分支是 `dev` 祖先、独有提交为 0，
worktree 干净且无独有本地数据，以非强制方式删除后端专项 worktree 和分支；
本次未推送、重新部署或更换活动模型。

2026-08-29 已按 dong4j 授权清理：Starcat `../Starcat-collection-pipeline` worktree 与各仓需求分支均已删除。独立仓库仍各自保留 `dev` / `main`，不由主仓库管理其 Git 历史。

## 近期已清理分支

| 分支 | 处理结论 | 清理依据 |
|---|---|---|
| `dong4j/v199-01-main-workspace`、`dong4j/v199-01-layout-review` | 已合入本地 `feature/1.9.9`；保留原实施和验收 worktree，未推送、未删除。 | 2026-12-03 dong4j 验收通过。两分支从版本基线 `7700bd56` 交付统一主窗 `03e294a9` 和布局复验 `b095ab95`、`5e5b1c55`，经 `6d291154` 合并。工作区分别为 `~/orca/workspaces/fix-release-tests/v199-01-main-workspace` 和 `~/orca/workspaces/Starcat/v199-01-layout-review`。 |
| `dong4j/fix-release-tests` | 已合入 `dev`，已删除本地分支及 `/Users/dong4j/orca/workspaces/Starcat/fix-release-tests` worktree。 | 2026-12-02 按 dong4j 授权清理。1.9.8 的 README 指标与 Skill 窗口测试修复（`3516fad9`、`50ff6fc4`）、迁移收口、构建告警修复与验收登记均随分支头 `b90c1225` 保留在 `dev@33248ea1`。清理前确认独有提交为 0、worktree 干净、本机配置与主工作区一致。定向 18 项及全量 4964 项测试通过，1 项 fixture 已知问题。 |
| `prototype/annual-report-210` | 已归档到 `feature/1.9.9` 并删除远端分支。 | 2026-12-01，`b4deb4fe` 合入原始提交 `1bf93729`，保留 [年度报告 HTML 原型](docs/prototypes/Starcat-Wrapped.html)；[Issue #210 交接评论](https://github.com/starcat-app/Starcat/issues/210#issuecomment-7209816273) 已改用归档提交的永久链接。 |
| `dong4j/review-session-01a20e02` | 已合入本地 `dev`；保留分支及 Orca `gurnard` worktree。 | 2026-11-29 将 `18444f48` 的 X 提及收藏需求、技术方案与外部平台集成决策合入；主仓 `main` 和远端未改动。 |
| `dong4j/gist-management` | 已合入本地 `dev`，已删除本地分支及 `/Users/dong4j/orca/workspaces/Starcat/gist-management` worktree。 | 2026-11-28，分支头 `d65b4d49` 经 `d450fa81` 合入。确认 Gist 独有提交为 0、worktree 干净后按授权清理。分支上 54 项定向测试通过，合并后代码与测试内容一致。 |
| `codex/skill-workspace-redesign` | 已合入本地 `dev`，已删除本地分支及 `../Starcat-skill-workspace-redesign` worktree。 | 2026-11-27，改版提交 `987995e9` 随分支头 `9594605e` 合入本地 `dev`。清理前核实专项独有提交为 0，工作区干净。按 dong4j 授权退出专项 Debug，删除 worktree、本地分支及覆盖 91 个旧文件的备份 `622eed50`。上次定向测试的两处窗口最小尺寸断言仍待处理。 |
| `dong4j/ui-insights-subscription-polish` | 已合入本地 `dev` 并删除本地分支；Orca worktree 保留为 detached HEAD。 | 2026-11-22 按 dong4j 授权合并洞察页面与订阅发布窗口的图标、布局优化；专项分支先经 `f6ec813d` 合入，后续提交 `f40a8cc4`、`918c847f` 经 `20b4c3a7` 合入。确认分支为 `dev` 祖先后删除本地分支；主工作区其他未提交改动保留，界面效果待验收，未推送。 |
| 主仓及 CLI、用户手册的 `codex/http-only-bridge` | 已删除三个本地专项分支及 `../Starcat-http-only-bridge` 下对应的三个 worktree。 | 2026-11-22 按 dong4j 授权清理。主仓 `9c3a3169`、CLI `9669693`、手册 `95cab9f` 均已合入各自 `dev`。删除前逐仓确认独有提交为 0、工作区干净，主仓 Secrets 配置与主工作区一致。跨设备配对、设置页和真实 Laya 请求后续在 `dev` 实机验收。 |
| `dong4j/check-dev-branch-base` | 已合入本地 `dev` 并推送远端；分支保留，待 dong4j 授权后删除。 | 2026-11-22 按 dong4j 授权修复 Skill 工作台原生分栏测试的宿主环境崩溃（补齐 AppSettings / AuthSession / StarcatCommandRouter 注入）；测试提交 `f4c0b32e` 经 fast-forward 合入本地 `dev` 并推送远端。定向 6 项与全量 4766 项、520 Suite 测试通过，顺带解决 `dong4j/feat-tag-graph-detail` 行遗留的 3 项 Skill 工作台测试失败。 |
| `codex/repo-list-stability` | 已合入本地 `dev`，已删除专项 worktree 和本地分支。 | 2026-11-28，整改提交 `297b9c7e` 随 `675b82b8` 快进合入。清理前核对专项 worktree 干净、独有提交为 0，本机配置与主工作区一致。中栏分页、滚动位置与加载动效后续在 `dev` 实机验收。 |
| `dong4j/feat-tag-graph-detail` | 已合入本地 `dev`；分支及 worktree 保留。 | 2026-11-22 按 dong4j 授权合并标签图谱仓库卡片独立详情窗口入口；功能提交 `02873c1`。全量测试有 3 项 Skill 工作台测试因宿主进程崩溃失败，定向复跑被中断；人工界面及译文审核待完成。 |
| `codex/knowledge-profile` | 已合入本地 `dev` 并删除 `../Starcat-knowledge-profile` 和本地分支。 | 2026-11-21 按 dong4j 授权，专项分支头 `9690682d` 经 `e9af0e3f` 合入，包含 #210 的个人知识画像、洞察双栏布局和年报共享统计。151 项定向测试和双渠道 Debug 构建通过。确认独有提交为 0、专项 worktree 干净、Secrets 与主工作区一致后，经 `git worktree remove` 和 `git branch -d` 清理。后续在主工作区 `dev` 开发。 |
| `codex/tag-cooccurrence-graph` | 已合入本地 `dev` 并删除专项 worktree 和本地分支。 | 2026-11-21 按 dong4j 授权，分支头 `916fb3e1` 的 35 个专项提交经 `662ec862` 合入 `dev`。确认独有提交为 0、专项 worktree 干净、本机配置与主工作区一致后，通过 `git worktree remove` 和 `git branch -d` 清理。标签与仓库归属图（HOM-242 / #211）后续在主工作区 `dev` 继续验收。 |
| 五仓 `codex/cli-browser-access` | 已删除五组本地分支及 worktree。 | 2026-11-16 按 dong4j 授权，主仓分支头 `22bda9c7` 经 `8eea1a1b` 合入 `dev`；CLI、Skill、Chrome、Safari 分别快进至 `2a0ba9f`、`3aed05b`、`8ec2484`、`4808117`。整合回归 374 项、24 Suite，CLI/Skill 与 96 项浏览器控制流检查通过。删除前逐仓确认分支为 `dev` 祖先、独有提交 0、`git cherry` 与三点 diff 为空、专项 worktree 干净；Secrets 与主工作区一致，仅有可再生工程/构建产物，CLI 已在主工作区重建，无旧工作区运行程序或已安装浏览器宿主引用。先支持仓、后主仓，以非强制 `git worktree remove` 与 `git branch -d` 清理。主工作区双渠道构建和最终复核见 `docs/4-工程进度/CLI与MCP能力开放专项/2026-11-16-dev合并与worktree清理记录.md`；剩余范围和人工验收继续开放，未操作远端。 |
| `codex/list-detail-motion` | 已删除本地分支及 worktree。 | 2026-11-16 按 dong4j 授权，分支头 `a0db1dd9` 的专题实现、七项性能修复和独立洞察图标经 `fd3c66b7` 合入本地 `dev`；冲突处理保留推荐与 Issues 的后续修复。145 项、9 个 Suite 集成回归及双渠道构建与产物校验通过。删除前确认分支为 `dev` 祖先、独有提交为 0、`git cherry` 与三点 diff 为空、worktree 干净且 Secrets 配置与主工作区一致；忽略文件仅为该配置及可再生工程、构建产物，无该 worktree 中运行的程序。已通过非强制 `git worktree remove` 与 `git branch -d` 清理；未操作远端，专题人工视觉与实机性能验收仍开放。 |
| `codex/daily-recommendation-cards` | 已删除本地分支及 worktree。 | 2026-11-15 集成提交 `5ffd0547` 经 `d059f933` 合入本地 `dev`，包含每日推荐卡片、历史、真实来源依据及 Pro 理由；199 项定向测试、17 个测试套件与双渠道构建通过。dong4j 授权清理前确认分支是 `dev` 祖先、独有提交为 0、`git cherry` 与三点 diff 为空，worktree 干净且 Secrets 配置与主工作区一致；先清理嵌套推荐后端 worktree，再以非强制方式删除 App worktree 和分支。未操作远端，界面与真实 LLM 验收及动效推广另行处理。 |
| `codex/repo-workspace-unification` | 已删除本地分支及 worktree。 | 2026-11-15 专项提交 `9a81453a` 经 `b91e22c1` 合入 `dev`，覆盖仓库弹窗、文件阅读与笔记标识。dong4j 授权清理前确认分支是 `dev` 祖先、独有提交为 0、`git cherry` 与三点 diff 为空，worktree 干净且 Secrets 配置与主工作区一致；以非强制方式删除本地 worktree 和分支，未操作远端。人工界面与 17 语言译文审核仍待完成。 |
| `codex/skill-management` | 已删除本地分支及 worktree。 | 2026-11-15 dong4j 确认目前可用并授权合并、清理；分支头 `3162ca5d` 的 22 个提交经 `4712a2b6` 合入本地 `dev`，后续直接在主工作区优化。204 项、23 Suite 集成回归、双渠道构建与 121 key × 17 语言编译资源校验通过。删除前确认分支为 `dev` 祖先、独有提交为 0、`git cherry` 与三点 diff 为空、worktree 干净且 Secrets 配置一致；先把 Direct 切换到主工作区产物，再以非强制 `git worktree remove` 和 `git branch -d` 清理。14 篇文档完整保留，完整人工验收与译文审核继续开放，本次未操作远端。 |
| `codex/shared-selection-motion` | 已删除本地分支及 worktree。 | 2026-11-15 dong4j 授权合并与清理；分支头 `487fefde` 的设置页、Skills 动效、骨架加载及默认 UI 规范经 `e8a5e7bd` 合入 `dev`，详情页冲突处理保留既有 Skill 翻译。50 项定向测试与双渠道 build-only 通过，本次未做 GUI 复验。删除前确认分支为 `dev` 祖先、独有提交为 0、`git cherry` 与三点 diff 为空、worktree 干净且 Secrets 配置与主工作区一致。已通过非强制 `git worktree remove` 和 `git branch -d` 清理 `../Starcat-shared-selection-motion` 及本地分支，本次未操作远端。 |
| `codex/severe-diagnostics` | 已删除本地分支及 worktree。 | 2026-11-13 功能提交 `d2b710f6` 经 `7b0a6d8e` 整合主线后，通过 `c42b5e6c` 合入 `dev`；当时 174 项定向测试、16 项 Python 测试、双渠道 build-only 及 17 语言编译资源校验通过。2026-11-14 dong4j 授权清理，删除前确认分支为 `dev` 祖先、独有提交为 0、`git cherry` 与三点 diff 为空、worktree 干净，Secrets 配置与主工作区一致。已通过非强制 `git worktree remove` 和 `git branch -d` 删除 `../Starcat-severe-diagnostics` 及本地分支；界面与译文后续在 `dev` 验收，本次未操作远端。 |
| `codex/github-overview` | 已删除（方案废弃） | 2026-11-13 dong4j 查看效果后明确永久取消，不再安排后续开发。删除前确认分支独有提交为 0，全部实现仍为 worktree 内的未提交改动；按授权通过 `git worktree remove --force` 丢弃实现、测试、本地化改动与构建产物，随后通过 `git branch -d` 删除本地分支。最终方案与设计图一并删除，未合入 `dev`，未操作远端。 |
| 主仓及三个 supports 仓库的 `codex/daily-radar-sharing` | 已删除四仓本地专项分支及 worktree。 | 2026-11-13 dong4j 确认功能完成并授权清理。主仓功能提交 `9fcf469d` 经 `96836605` 整合后合回 `dev`；sharing-api `e98d51a`、聚合 API `db6800e`、starcat-site `1400a7d` 均已合入各自 `dev`。删除前逐仓确认分支为 `dev` 祖先、独有提交为 0、`git cherry` 与三点 diff 为空、专项 worktree 干净；生产备份与含 `/d/` 路由的本机私有配置已保留到主工作区。先清理三个嵌套支持仓，再以非强制 `git worktree remove` 和 `git branch -d` 清理主专项；四仓主工作区仍在 `dev`，其他 worktree 保留，未操作远端。后续公开页 HTML/CSS 在 sharing-api 迭代。 |
| `codex/global-search-review-fixes` | 已删除 | 2026-11-13 dong4j 授权清理；分支头 `fd213c5b` 的 10 项独立修复已通过 merge commit `e66c56da` 合入 `dev`。删除前确认是 `dev` 祖先、独有提交为 0、`git cherry` 为空，搜索源码与 `dev` 一致，worktree 干净且 Secrets 配置与主工作区一致。已通过 `git worktree remove` 和 `git branch -d` 删除 `../Starcat-global-search-review-fixes` 与本地分支；本次未操作远端。 |
| `codex/global-search-optimization` | 已删除 | 2026-11-13 dong4j 授权删除；分支头 `d9e9439b` 经 `1b8002c7` 整合后，通过 `f6d4c194` 合入 `dev`。删除前确认独有提交为 0、`git cherry` 为空、worktree 干净；已删除 `../Starcat-global-search-optimization` 与本地分支，本次未操作远端。 |
| `codex/global-search-content-filter` | 已删除 | 2026-11-13 dong4j 授权删除；分支头 `1b8002c7` 已通过 `f6d4c194` 合入 `dev`。删除前确认独有提交为 0、`git cherry` 为空、内容过滤关键源码一致且 worktree 干净；已删除 `../Starcat-global-search-content-filter` 与本地分支，本次未操作远端。 |
| `codex/skill-performance` | 已删除 | 2026-11-13 dong4j 授权删除；优化提交 `38e9a6c3` 已通过 merge commit `3c3c328b` 合入 `dev`。删除前确认独有提交为 0、`git cherry` 为空、源码一致且 worktree 干净；已通过 `git worktree remove` 和 `git branch -d` 删除 `../Starcat-skill-performance` 及本地分支，未操作远端。28 项定向回归及双渠道 build-only 已通过，大集合滚动、详情切换及无彩虹圈仍待实机验收。 |
| `codex/skills-ui-preview` | 已合并；worktree 已删除，本地分支保留。 | 2026-11-11 dong4j 授权删除 worktree；分支头 `3c32d0c7` 已通过 merge commit `6faa19fa` 合入 `dev`，独有提交为 0，`git cherry` 与内容 diff 为空，worktree 干净。已通过 `git worktree remove` 删除 `../Starcat-skills-ui-preview`，本次未推送。 |
| `codex/diagnostics-overhaul` | 已删除 | 2026-11-10 dong4j 授权合回并删除；`3e69373c` 已以 merge commit `8813bf46` 合入 `dev`，`git cherry` 与内容 diff 为空，worktree 干净，已删除 `../Starcat-diagnostics-overhaul` 与本地分支，解析 Skill 链接改指向主仓。从未存在远端分支。 |
| `codex/background-task-integration` | 已删除 | 2026-11-10 dong4j 授权删除；`c56a9a48` 已合入 `dev`（merge `1ce18786`），`git cherry` 为空、diff 为空，worktree 干净，已删除 `../Starcat-background-task-integration` 与本地分支。从未存在远端分支。 |
| `codex/followers-graph` | 已删除 | 2026-11-09 dong4j 授权清理；`d4ffce59` 已合入 `dev`，worktree 干净，已删除 `../Starcat-followers-graph` 与本地分支。 |
| 主仓 `codex/weekly-ai-events-mvp` | 已删除 | 2026-11-09 dong4j 确认每周 AI 大事完成，授权删除旧 worktree `../Starcat-weekly-ai-events-mvp` 及本地/远端同名分支；功能已合入主仓 `dev`，主仓 `main` 未在本次同步。 |
| 内容 `codex/weekly-ai-events-mvp` | 已删除 | 2026-11-09 dong4j 确认功能完成后授权删除；`737aff73` 已是内容仓库 `dev`（`v1.0.0`）的祖先，旧 `../Starcat-weekly-ai-events-mvp/supports/starcat-ai-events` worktree 干净并已删除。 |
| AI Events API `codex/weekly-ai-events-mvp` | 已删除 | 2026-11-09 dong4j 确认功能完成后授权删除；`ddf410b1` 已是该仓库 `dev`（`v1.0.0`）的祖先，旧 `../Starcat-weekly-ai-events-mvp/supports/starcat-ai-events-api` worktree 干净并已删除。 |
| Weekly API `codex/weekly-ai-events-mvp` | 已删除 | 2026-11-09 清理同一专项遗留；`ed1402cb` 与 `dev` 相同，独有提交为 0，旧 worktree 登记及本地/远端同名分支已删除。 |
| 聚合 API `codex/weekly-ai-events-mvp` | 已删除 | 2026-11-09 清理同一专项遗留；`0c069881` 已是 `dev` 的祖先，独有提交为 0，旧 worktree 登记及本地/远端同名分支已删除。 |
| `codex/follow-graph-mvp` | 已删除 | 2026-11-09 dong4j 授权清理；`e0021690` 已合入 `dev`，worktree 干净，已删除 `../Starcat-follow-graph-mvp` 与本地分支。 |
| `codex/performance-optimization` | 已删除 | 截至 2026-10-11，本地与远端均已不存在该分支，且没有对应 worktree；性能专项改动已在 `dev`。 |
| `feature/anthropic-cc-switch-import` | 已删除 | 2026-09-14 dong4j 确认删除。已以 merge commit（`1341600a`）合入 `dev`，删除前 `merge-base --is-ancestor` 成立、独有提交 0、`git cherry` 为空、diff 为空；`../Starcat-anthropic-cc-switch` worktree 干净后 `git worktree remove`，再 `git branch -d`（HEAD `2ab786f2`）。从未存在远端分支。 |
| `feature/settings-ui-unify` | 已删除 | 2026-09-14 dong4j 确认删除。已以 merge commit（`a7a4c5c7`）合入 `dev`，删除前 `merge-base --is-ancestor` 成立、独有提交 0、`git cherry` 为空、`../Starcat-settings-ui-unify` worktree 干净后 `git worktree remove`，再 `git branch -d`（HEAD `bb013ab1`）。从未存在远端分支。 |
| `feature/local-ai` | 已删除 | 2026-09-13 dong4j 确认删除。2026-09-12 已以 merge commit（`84b7e5c5`）合入 `dev`，删除前 `merge-base --is-ancestor` 成立、独有提交 0、`git cherry` 为空、diff 为空；`../Starcat-local-ai` worktree 干净后 `git worktree remove`，再 `git branch -d`（HEAD `d78b6fcb`）。从未存在远端分支。 |
| `codex/collection-pipeline` | 已删除 | 2026-08-29 dong4j 确认删除。已是 local `dev` 的 ancestor，独有提交为 0，diff 为空；`../Starcat-collection-pipeline` worktree 干净后 `git worktree remove`，再 `git branch -d`。从未存在远端分支。配套 `starcat-collection-api` 同名本地分支一并删除。 |
| `codex/awesome-discovery` | 已删除 | 2026-08-29 dong4j 确认删除。Starcat / `starcat-discovery-api` / `starcat-site` 三仓本地分支均已是各自 `dev` 的 ancestor，独有提交为 0，diff 为空；无 worktree。从未存在远端分支。 |
| `codex/collection-api-source` | 已删除 | 2026-08-29 从 `starcat-recsys-trainer` 删除本地分支；已合入该仓 `dev`，从未存在远端分支。 |
| `codex/trained-recommendations` | 已删除 | 2026-08-29 从 `starcat-recommend-api` 删除本地分支；已合入该仓 `dev`，从未存在远端分支。 |
| `feature/export-server-package` | 已删除 | 2026-08-29 从 discovery / recommend / sharing / trending / weekly / wiki 六个 API 删除本地分支，并 `git push origin --delete` 清掉远端同名分支。删除前均为各自 `dev` 的 ancestor，独有提交为 0，diff 为空。 |
| `codex/agent-runtime-trace` | 已删除 | 2026-08-22 已通过 fast-forward 合入本地 `dev`；dong4j 授权清理时 worktree 干净，`git cherry` 为空，分支独有提交为 0，diff 为空。对应 `../Starcat-agent-runtime-trace` worktree 与本地分支已清理；从未存在远端分支。 |
| `codex/external-agent-runtime-poc` | 已删除 | 2026-08-21 已通过 merge commit 合入本地 `dev`；dong4j 授权清理时 worktree 干净，`git cherry` 为空，分支独有提交为 0，diff 为空。对应 `../Starcat-external-agent-runtime-poc` worktree 与本地分支已清理；从未存在远端分支。 |
| `codex/curated-publisher` | 已删除 | dong4j 确认已全部合并进 `dev`；`git merge-base --is-ancestor` 成立，独有提交为 0，diff 为空。对应 `../Starcat-curated-publisher` worktree 与本地分支已清理；从未存在远端分支。 |
| `codex/agent-iteration` | 已删除 | dong4j 已确认 Agent 迭代内容合并到 `dev`；对应 `../Starcat-agent-iteration` worktree 与本地分支已清理。 |
| `codex/macos-widget` | 已删除 | 已合并到 `dev`，对应 worktree 已清理。 |
| `codex/my-projects` | 已删除 | 已合并到 `dev`，对应 worktree 已清理。 |
| `feature/rag` | 已删除 | Git 历史未直接合并，但 17 个独有提交的功能已被当前 RAG 实现完整覆盖或升级替代。 |
| `codex/search` | 已删除 | dong4j 已删除远端 `origin/codex/search`；本地无该分支、无 worktree。公开前不再保留这条改写前的旧历史。 |
| `codex/chrome-companion` | 已删除 | 旧提交 `901efc38` 已被项目明确废弃；当前 Companion App 端和独立 Chrome 插件仓库采用重写后的正式方案。 |

2026-11-06 交付核对：内容 `12bf3159`、独立 API `ddf410b1`、Weekly 迁出 `ed1402cb`、
聚合 `0c069881` 均已推送同名功能分支。聚合 release 39 在现有单 Machine 部署，
八服务健康与业务只读抽样通过；内容及新后端仍为 Private。人工验收与
`AI_EVENTS_READ_TOKEN` 配置尚待完成，验收清单见正式链路设计文档。
