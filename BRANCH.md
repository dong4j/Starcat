# Starcat 分支登记

> 登记 Starcat 主仓库中仍存在的分支。分支是否存在及 worktree 归属以 Git refs 和 `git worktree list` 为准。
>
> 分支操作遵循 [Git 分支与 Worktree 操作规范](docs/5-规范/Git-分支与Worktree规范.md)。最近核对日期为 2026-12-03。

## 登记说明

创建、切换或恢复长期分支时，在同一任务中登记或更新分支信息。分支合并、停放或 worktree 变化后，按实际情况更新仍存在分支的位置、状态和下一步。

确认本地和相关远端都已无该分支后，在同一任务中移除整条登记。盘点时发现已不存在的分支，也直接移除对应记录。

## 当前分支

| 分支 | 位置 | 用途 | 当前状态 | 下一步 |
|---|---|---|---|---|
| `main` | 本地及 `origin/main` | 稳定发布主线。 | `长期保留` | 按发布流程同步已验收的变更。 |
| `dev` | 本地及 `origin/dev` | 日常开发与功能集成主线。 | `开发中` | 集成已验收功能，按发布流程同步 `main`。 |
| `feature/1.9.9` | 根目录 worktree `.` 及 `origin/feature/1.9.9` | 从 `dev@33248ea1` 启动 1.9.9，承载主窗口工作区、Skill 商店、官网与手册更新等本版任务。 | `开发中` | 按 [1.9.9 Checklist](docs/4-工程进度/版本迭代/1.9.9-迭代计划.md) 实施和验收，完成后合回 `dev`。 |
| `codex/v199-r01-dependency-model-audit` | `../Starcat-v199-r01-dependency-model-audit` | 从 `feature/1.9.9@cf43a479` 核对第三方依赖、二进制、内嵌资源与本地 AI 模型候选。 | `开发中`，核查文档已提交。 | 审阅核查结果和入册建议，验收后合回 `feature/1.9.9`。 |
| `dong4j/v199-07-icloud-business` | `~/orca/workspaces/Starcat/v199-07-icloud-business` | 从 `feature/1.9.9@b00f9da1` 实现 V199-07 双渠道 iCloud 业务同步。 | `已合并`至本地版本分支；业务实机与 Production 尚未验收。 | 保留 worktree 内业务测试包；完成验收、确认保留事项后再审查清理。 |
| `dong4j/v199-02-skill-store` | `~/orca/workspaces/fix-release-tests/v199-02-skill-store` | 从 `feature/1.9.9@7700bd56` 实现 Direct Skill 商店的搜索、预览与导入。 | `开发中`，首批实现已提交。 | 完成主窗口联调、真实搜索和导入验收及译文审核后，合回 `feature/1.9.9`。 |
| `dong4j/v199-02-marketplace-review` | `~/orca/workspaces/Starcat/v199-02-marketplace-review` | 基于 V199-02 实施提交 `78b702d1` 复验 Skill 商店搜索与导入。 | `开发中`，worktree 有待提交改动。 | 完成复验，与 V199-02 实施分支核对改动后纳入 `feature/1.9.9`。 |
| `dong4j/v199-04-scope-latency-review` | 仅本地，分支头 `891bcf58`，专项 worktree 已移除。 | 从 `feature/1.9.9@7700bd56` 延续 V199-04 历史范围设置、性能与界面复验。 | `已合并`，客户端和专项验收记录已整合至本地 `dev@60c5c1ef`。Git 因提交拓扑拒绝安全删除，保留分支。 | Awesome 与每日热点继续在 `dev` 做实机验收，验收细节见专项 Checklist。 |
| `perf/v199-05-repo-deep-pagination` | 本地 | 从 `dev@33248ea1` 优化中栏深分页加载、头像缓存与深页定位。 | `已合并`，分支头已进入本地 `feature/1.9.9`。 | 在版本分支完成实机验收，本地分支待清理。 |

> 2026-12-03 补充：`dong4j/v199-04-scope-latency-review@891bcf58` 已合入本地 `feature/1.9.9`；Awesome 与每日热点后续在版本分支验收。原专项分支暂时保留。
