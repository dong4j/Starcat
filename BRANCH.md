# Starcat 分支登记

> 登记 Starcat 主仓库中仍存在的分支。分支是否存在及 worktree 归属以 Git refs 和 `git worktree list` 为准。
>
> 分支操作遵循 [Git 分支与 Worktree 操作规范](docs/5-规范/Git-分支与Worktree规范.md)。最近核对日期为 2026-12-05。

## 登记说明

创建、切换或恢复长期分支时，在同一任务中登记或更新分支信息。分支合并、停放或 worktree 变化后，按实际情况更新仍存在分支的位置、状态和下一步。

确认本地和相关远端都已无该分支后，在同一任务中移除整条登记。盘点时发现已不存在的分支，也直接移除对应记录。

## 当前分支

| 分支 | 位置 | 用途 | 当前状态 | 下一步 |
|---|---|---|---|---|
| `main` | 本地及 `origin/main` | 稳定发布主线。 | `长期保留` | 按发布流程同步已验收的变更。 |
| `dev` | 本地及 `origin/dev` | 日常开发与功能集成主线。 | `开发中` | 集成已验收功能，按发布流程同步 `main`。 |
| `feature/1.9.9` | 根目录 worktree `.` 及 `origin/feature/1.9.9` | 从 `dev@33248ea1` 启动 1.9.9，承载主窗口工作区、分类历史范围、官网与手册、iCloud 同步等本版任务。 | `开发中` | 按 [1.9.9 Checklist](docs/4-工程进度/版本迭代/1.9.9-迭代计划.md) 实施和验收，完成后合回 `dev`。 |
| `dong4j/v199-07-icloud-business` | `~/orca/workspaces/Starcat/v199-07-icloud-business` | 从 `feature/1.9.9@b00f9da1` 实现 V199-07 双渠道 iCloud 业务同步。 | `已合并`至本地版本分支；业务实机与 Production 尚未验收。 | 保留 worktree 内业务测试包；完成验收、确认保留事项后再审查清理。 |
