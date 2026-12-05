#!/usr/bin/env python3
"""同步 supports 各独立项目 README 中的 Starcat 推广区块。

这个脚本只维护 marker 包住的推广区块，避免每个支持项目手写一份
Starcat 介绍后逐渐漂移。运行后会：
  - 在目标 README 的一级标题后插入或替换 `starcat-promo` 区块。
  - 为缺少中文说明的项目补充 `README-ZH.md`。
  - 清理 `homebrew-starcat` 旧的本地图片头图与重复 Starcat 介绍。

常用命令：

    supports/scripts/sync-starcat-readme-promo.py

公开图片统一引用 `starcat-site` 的 `assets/`，不要复制到各仓库：
  - https://raw.githubusercontent.com/starcat-app/starcat-site/main/assets/banner.webp
  - https://raw.githubusercontent.com/starcat-app/starcat-site/main/assets/main.webp
"""

from __future__ import annotations

import re
import shutil
from dataclasses import dataclass
from pathlib import Path


START = "<!-- starcat-promo:start -->"
END = "<!-- starcat-promo:end -->"
BANNER = "https://raw.githubusercontent.com/starcat-app/starcat-site/main/assets/banner.webp"
MAIN = "https://raw.githubusercontent.com/starcat-app/starcat-site/main/assets/main.webp"


@dataclass(frozen=True)
class Project:
    path: Path
    title: str
    kind: str
    zh_title: str
    zh_summary: str
    en_summary: str


ROOT = Path(__file__).resolve().parents[2]


# `.github` 使用专属组织主页，`starcat-site` 同时承担图片与双渠道 Changelog 内容源；
# 两者不适合插入会自引用的通用推广区块，因此不进入生成目标。
PROJECTS = [
    Project(
        Path("supports/starcat-ai-events-api"),
        "Starcat AI Events API",
        "private-editorial-api",
        "Starcat 每周 AI 大事 API",
        "这是 Starcat 每周 AI 大事的独立编辑发布服务，验收期间 Private，仅聚合部署。",
        "Private editorial publication service for Starcat Weekly AI Highlights, mounted in the aggregate gateway.",
    ),
    Project(
        Path("supports/starcat-ai-events"),
        "Weekly AI Highlights",
        "editorial",
        "每周 AI 大事",
        "这是 Starcat 每周 AI 大事的独立内容与 Skill 仓库，提供来源核实、原文配图和中英双版审核发布流程。",
        "Editorial content and skill for Starcat Weekly AI Highlights, with verified sources, original article images and reviewed bilingual reports.",
    ),
    Project(
        Path("supports/starcat-docs"),
        "Starcat Documentation",
        "docs",
        "Starcat 官方文档",
        "这是 Starcat 的官方使用文档，覆盖安装配置、GitHub Stars 管理、AI 功能、RAG 知识库与集成能力。",
        "Official documentation for Starcat, covering setup, GitHub Stars management, AI features, RAG knowledge base, and integrations.",
    ),
    Project(
        Path("supports/starcat-site"),
        "Starcat Site",
        "site",
        "Starcat 官网",
        "这是 Starcat 的官方开源网站，包含 Direct 与 Mac App Store 落地页、产品博客、更新记录和公开法律页面。",
        "Official open-source website for Starcat, including Direct and Mac App Store landing pages, the product blog, release notes, and public legal pages.",
    ),
    Project(
        Path("supports/starcat-admin-console"),
        "Starcat Admin Console",
        "admin-console",
        "Starcat 管理控制台",
        "这是 Starcat 配套服务、数据工作流、精选发布与 Awesome 来源管理的本地优先运营控制台。",
        "Local-first operations console for Starcat services, data workflows, curated publishing, and Awesome source management.",
    ),
    Project(
        Path("supports/homebrew-starcat"),
        "Homebrew Starcat",
        "homebrew",
        "Homebrew Starcat",
        "这是 Starcat 的官方 Homebrew tap，也是推荐安装与更新入口。",
        "Official Homebrew tap for installing and updating Starcat.",
    ),
    Project(
        Path("supports/homebrew-starcat-cli"),
        "Homebrew Starcat CLI",
        "homebrew-cli",
        "Homebrew Starcat CLI",
        "这是 Starcat CLI 与 MCP bridge 的官方 Homebrew tap。",
        "Official Homebrew tap for the Starcat CLI and MCP bridge.",
    ),
    Project(
        Path("supports/starcat-cli"),
        "Starcat CLI",
        "cli",
        "Starcat CLI",
        "这是 Starcat 的跨平台命令行客户端，也是面向 AI Agent 的 MCP bridge。",
        "Cross-platform Starcat CLI and MCP bridge for AI agents.",
    ),
    Project(
        Path("supports/starcat-alfred-workflow"),
        "Starcat Alfred Workflow",
        "launcher",
        "Starcat Alfred Workflow",
        "这是在 Alfred 中搜索 Starcat 本地仓库与 GitHub 的官方 Workflow。",
        "Official Alfred Workflow for searching Starcat local repositories and GitHub.",
    ),
    Project(
        Path("supports/starcat-utools-plugin"),
        "Starcat uTools Plugin",
        "launcher",
        "Starcat uTools 插件",
        "这是在 uTools 中搜索 Starcat 本地仓库与 GitHub 的官方插件。",
        "Official uTools plugin for searching Starcat local repositories and GitHub.",
    ),
    Project(
        Path("supports/starcat-raycast-extension"),
        "Starcat Raycast Extension",
        "launcher",
        "Starcat Raycast 扩展",
        "这是在 Raycast 中搜索 Starcat 本地仓库与 GitHub 的官方扩展。",
        "Official Raycast extension for searching Starcat local repositories and GitHub.",
    ),
    Project(
        Path("supports/starcat-skill"),
        "Starcat Skill",
        "skill",
        "Starcat Skill",
        "这是供 Codex、Claude Code 等 AI Agent 读取和整理 Starcat 数据的官方 Skill。",
        "Official skill for AI agents such as Codex and Claude Code to read and organize Starcat data.",
    ),
    Project(
        Path("supports/extensions/starcat-chrome-plugin"),
        "Starcat Chrome Plugin",
        "browser",
        "Starcat Chrome 插件",
        "这是 Starcat 的 Chrome/Chromium companion extension，把 Starcat 的仓库上下文带到 GitHub 页面。",
        "Chrome/Chromium companion extension that brings Starcat context to GitHub pages.",
    ),
    Project(
        Path("supports/extensions/starcat-safari-plugin"),
        "Starcat Safari Plugin",
        "browser",
        "Starcat Safari 插件",
        "这是 Starcat 的 Safari WebExtension companion package，把 Starcat 的仓库上下文带到 GitHub 页面。",
        "Safari WebExtension companion package that brings Starcat context to GitHub pages.",
    ),
    Project(
        Path("supports/starcat-discovery-api"),
        "Starcat Discovery API",
        "api",
        "Starcat Discovery API",
        "这是 Starcat 探索、热门、新发布仓库 feed 的可自部署支撑服务。",
        "Self-hostable support API for Starcat discovery, hot repositories and new-release feeds.",
    ),
    Project(
        Path("supports/starcat-license-api"),
        "starcat-license-api",
        "private-api",
        "starcat-license-api",
        "这是 Starcat Direct 分发授权链路的私有后端服务。",
        "Private backend service for Starcat Direct licensing flows.",
    ),
    Project(
        Path("supports/starcat-collection-api"),
        "Starcat Collection API",
        "private-api",
        "Starcat 数据收集服务",
        "这是在用户同意后静默收集匿名公开 Star 快照、并为离线推荐训练交付数据的私有服务。",
        "Private service that collects consented anonymous public Star snapshots for offline recommendation training.",
    ),
    Project(
        Path("supports/starcat-api-kit"),
        "starcat-api-kit",
        "library",
        "starcat-api-kit",
        "这是 Starcat API 共享的鉴权、envelope、GitHub、env、ping 与 Token Pool 工具包。",
        "Shared Go kit for Starcat APIs: auth, envelopes, GitHub access, environment parsing, ping handlers, and token pools.",
    ),
    Project(
        Path("supports/starcat-api"),
        "starcat-api",
        "private-aggregate-api",
        "starcat-api",
        "这是 Starcat 托管后端使用的私有聚合部署单元，将六个业务 API 装配到单进程。",
        "Private aggregate deployment unit that mounts six Starcat API server packages in one process.",
    ),
    Project(
        Path("supports/starcat-recommend-api"),
        "starcat-recommend-api",
        "api",
        "starcat-recommend-api",
        "这是 Starcat 相似仓库推荐的可自部署支撑服务。",
        "Self-hostable support API for Starcat similar-repository recommendations.",
    ),
    Project(
        Path("supports/starcat-sharing-api"),
        "Starcat Sharing API",
        "api",
        "Starcat Sharing API",
        "这是 Starcat 分享页面生成与托管的可自部署支撑服务。",
        "Self-hostable support API for Starcat share page generation and hosting.",
    ),
    Project(
        Path("supports/starcat-trending-api"),
        "Starcat Trending API",
        "api",
        "Starcat Trending API",
        "这是 Starcat GitHub Trending 数据的可自部署支撑服务。",
        "Self-hostable support API for Starcat GitHub Trending data.",
    ),
    Project(
        Path("supports/starcat-weekly-api"),
        "starcat-weekly-api",
        "api",
        "starcat-weekly-api",
        "这是 Starcat 周刊项目源与发现流水线的可自部署支撑服务。",
        "Self-hostable support API for Starcat weekly project feeds and discovery pipeline.",
    ),
    Project(
        Path("supports/starcat-wiki-api"),
        "Starcat Wiki API",
        "api",
        "Starcat Wiki API",
        "这是 Starcat 外部文档站索引探测的可自部署支撑服务。",
        "Self-hostable support API for Starcat external documentation index checks.",
    ),
    Project(
        Path("supports/starcat-localization"),
        "Starcat Localization",
        "localization",
        "Starcat 本地化",
        "这是 Starcat 的公开本地化协作仓库，帮助更多用户用母语使用 Starcat。",
        "Public localization collaboration repository for Starcat.",
    ),
]

# 本地独立项目仅在已有 checkout 上同步，其余机器继续使用远端项目清单。
ATLAS_PATH = Path("supports/starcat-atlas")
if (ROOT / ATLAS_PATH / "README.md").is_file():
    PROJECTS.append(Project(ATLAS_PATH, "Starcat Atlas", "site", "Starcat 星图",
                            "探索 GitHub 每日收藏关系、个人星图与推荐训练。",
                            "Explore daily GitHub stars, personal constellations, and recommendation training."))


def promo(project: Project, lang: str) -> str:
    is_zh = lang == "zh"
    summary = project.zh_summary if is_zh else project.en_summary
    app_desc = (
        "Starcat 是一款原生 macOS 应用，可以把 GitHub Stars 变成可搜索、可整理、可用 AI 追问的本地知识库，"
        "并通过桌面客户端、插件、CLI 与可自部署服务组成完整生态。"
        if is_zh
        else
        "Starcat is a native macOS app that turns GitHub Stars into a searchable, organized and AI-assisted local knowledge base, "
        "with a broader ecosystem of desktop clients, plugins, CLI tools, and self-hostable services."
    )
    install = (
        "首选 Homebrew 安装"
        if is_zh
        else "Preferred install method"
    )
    colon = "：" if is_zh else ":"
    links_title = "相关链接" if is_zh else "Useful links"
    ecosystem_title = "可自部署支撑 API" if is_zh else "Self-hostable support APIs"
    link_rows = (
        """- 官网与下载: https://starcat.ink
- Mac App Store: 搜索 Starcat for GitHub
- 公开支持: https://github.com/starcat-app/Starcat/issues · 更新日志: https://starcat.ink/changelog.html
- Starcat App Homebrew tap: https://github.com/starcat-app/homebrew-starcat
- CLI / MCP: [starcat-cli](https://github.com/starcat-app/starcat-cli) / [Homebrew tap](https://github.com/starcat-app/homebrew-starcat-cli)
- AI Agent Skill: https://github.com/starcat-app/starcat-skill
- 浏览器插件: [Chrome](https://github.com/starcat-app/starcat-chrome-plugin) / [Safari](https://github.com/starcat-app/starcat-safari-plugin)
- 启动器集成: [Alfred](https://github.com/starcat-app/starcat-alfred-workflow) / [uTools](https://github.com/starcat-app/starcat-utools-plugin) / [Raycast](https://github.com/starcat-app/starcat-raycast-extension)
- 官方文档: https://github.com/starcat-app/starcat-docs
- 官网源码: https://github.com/starcat-app/starcat-site
- 本地化: https://github.com/starcat-app/starcat-localization"""
        if is_zh
        else """- Home and downloads: https://starcat.ink
- Mac App Store: search for Starcat for GitHub
- Public support: https://github.com/starcat-app/Starcat/issues · Release notes: https://starcat.ink/changelog.html
- Starcat App Homebrew tap: https://github.com/starcat-app/homebrew-starcat
- CLI / MCP: [starcat-cli](https://github.com/starcat-app/starcat-cli) / [Homebrew tap](https://github.com/starcat-app/homebrew-starcat-cli)
- AI Agent Skill: https://github.com/starcat-app/starcat-skill
- Browser plugins: [Chrome](https://github.com/starcat-app/starcat-chrome-plugin) / [Safari](https://github.com/starcat-app/starcat-safari-plugin)
- Launcher integrations: [Alfred](https://github.com/starcat-app/starcat-alfred-workflow) / [uTools](https://github.com/starcat-app/starcat-utools-plugin) / [Raycast](https://github.com/starcat-app/starcat-raycast-extension)
- Documentation: https://github.com/starcat-app/starcat-docs
- Website source: https://github.com/starcat-app/starcat-site
- Localization: https://github.com/starcat-app/starcat-localization"""
    )
    language_link = (
        '<sub><a href="./README.md">English</a></sub>'
        if is_zh
        else '<sub><a href="./README-ZH.md">中文说明</a></sub>'
    )
    api_note = (
        "\n\n> Starcat 为普通用户提供默认托管服务。这个 API 开源出来，是为了让进阶用户可以审查实现、本地运行，或部署自己的实例。"
        if project.kind == "api" and is_zh
        else "\n\n> Starcat provides hosted defaults for normal users. This API is open source so advanced users can inspect it, run it locally, or deploy their own instance."
        if project.kind == "api"
        else "\n\n> 此仓库是验收期间保持 Private 的独立编辑周报服务，正式环境只由聚合后端装配。"
        if project.kind == "private-editorial-api" and is_zh
        else "\n\n> This editorial reporting service remains private during acceptance and is mounted in the aggregate backend in production."
        if project.kind == "private-editorial-api"
        else "\n\n> 此仓库包含 Starcat Direct 授权与支付集成的私有服务端实现，不作为可自部署公共 API 分发。"
        if project.kind == "private-api" and is_zh
        else "\n\n> This repository contains Starcat's private Direct licensing and payment backend. It is not distributed as a self-hostable public API."
        if project.kind == "private-api"
        else "\n\n> 此仓库是 Starcat 托管后端使用的私有聚合部署单元，不作为可自部署公共 API 分发。"
        if project.kind == "private-aggregate-api" and is_zh
        else "\n\n> This repository is Starcat's private aggregate deployment unit for the hosted backend. It is not distributed as a self-hostable public API."
        if project.kind == "private-aggregate-api"
        else ""
    )
    return f"""{START}
<div align="center">
<a href="https://starcat.ink"><img src="{BANNER}" width="100%" alt="Starcat" /></a>

<p><strong>{summary}</strong></p>
<p>{app_desc}</p>

<a href="https://github.com/starcat-app/homebrew-starcat"><img src="https://img.shields.io/badge/Install%20with-Homebrew-FBBF24?style=for-the-badge&logo=homebrew&logoColor=white" width="220" alt="Install with Homebrew"/></a>
<br/>
{language_link}
</div>

<div align="center">
<a href="https://starcat.ink"><img src="https://img.shields.io/badge/website-starcat.ink-38BDF8?style=flat&color=blue" alt="website"/></a>
<a href="https://github.com/starcat-app/Starcat/issues"><img src="https://img.shields.io/github/issues/starcat-app/Starcat?style=flat&color=blue" alt="issues"/></a>
<a href="https://github.com/starcat-app/homebrew-starcat"><img src="https://img.shields.io/badge/install-homebrew-lightgrey.svg?style=flat&color=blue" alt="homebrew"/></a>
<a href="https://github.com/starcat-app/starcat-localization"><img src="https://img.shields.io/badge/localization-open-lightgrey.svg?style=flat&color=blue" alt="localization"/></a>
</div>

<div align="center">
<img width="900" src="{MAIN}" alt="Starcat main window"/>
</div>

**{install}{colon}**

```bash
brew tap starcat-app/starcat
brew trust starcat-app/starcat
brew install --cask starcat
```

**{links_title}{colon}**

{link_rows}

**{ecosystem_title}{colon}**

- [starcat-sharing-api](https://github.com/starcat-app/starcat-sharing-api)
- [starcat-trending-api](https://github.com/starcat-app/starcat-trending-api)
- [starcat-weekly-api](https://github.com/starcat-app/starcat-weekly-api)
- [starcat-wiki-api](https://github.com/starcat-app/starcat-wiki-api)
- [starcat-recommend-api](https://github.com/starcat-app/starcat-recommend-api)
- [starcat-discovery-api](https://github.com/starcat-app/starcat-discovery-api){api_note}
{END}"""


def strip_existing_promo(text: str) -> str:
    pattern = re.compile(rf"\n?{re.escape(START)}.*?{re.escape(END)}\n?", re.DOTALL)
    return pattern.sub("\n\n", text).strip() + "\n"


def normalize_homebrew_readme(text: str, project: Project, lang: str) -> str:
    text = strip_existing_promo(text)
    text = re.sub(r"^<div align=\"center\">.*?</div>\s*<br />\s*", "", text, count=1, flags=re.DOTALL)
    text = re.sub(
        r"\n<div align=\"center\">\n<a href=\"https://starcat\.ink\"><img src=\"https://img\.shields\.io/badge/website-starcat\.ink.*?</div>\s*<br />\s*",
        "\n",
        text,
        count=1,
        flags=re.DOTALL,
    )
    text = re.sub(
        r"\n## About Starcat\n\n.*?<div align=\"center\">\n<img width=\"900\" src=\"\./assets/main\.webp\".*?</div>\n",
        "\n",
        text,
        count=1,
        flags=re.DOTALL,
    )
    if not text.startswith("# "):
        text = f"# {project.title}\n\n{text.lstrip()}"
    return text


def ensure_h1(text: str, title: str) -> str:
    if text.startswith("# "):
        return text
    return f"# {title}\n\n{text.lstrip()}"


def insert_promo(text: str, project: Project, lang: str) -> str:
    text = strip_existing_promo(text)
    if project.kind == "homebrew":
        text = normalize_homebrew_readme(text, project, lang)
    text = ensure_h1(text, project.title if lang == "en" else project.zh_title)
    lines = text.splitlines()
    if not lines or not lines[0].startswith("# "):
        raise ValueError(f"README 缺少一级标题: {project.path}")
    body = "\n".join(lines[1:]).lstrip()
    return "\n".join([lines[0], "", promo(project, lang), "", body]).rstrip() + "\n"


def zh_readme_source(project: Project) -> str:
    zh = ROOT / project.path / "README-ZH.md"
    if zh.exists():
        return zh.read_text(encoding="utf-8")
    return (ROOT / project.path / "README.md").read_text(encoding="utf-8")


# starcat-pro 归档迁移（Starcat#202）：SUPPORT.md 不含 promo marker，
# 用纯 URL 替换收口历史模板留下的旧支持链接与旧图片地址。
LEGACY_URL_REPLACEMENTS = {
    "https://github.com/starcat-app/starcat-pro/issues": "https://github.com/starcat-app/Starcat/issues",
    "https://raw.githubusercontent.com/starcat-app/starcat-pro/main/banner.webp": BANNER,
    "https://raw.githubusercontent.com/starcat-app/starcat-pro/main/main.webp": MAIN,
}


def fix_support_file(repo: Path) -> bool:
    support = repo / "SUPPORT.md"
    if not support.exists():
        return False
    text = support.read_text(encoding="utf-8")
    original = text
    for old, new in LEGACY_URL_REPLACEMENTS.items():
        text = text.replace(old, new)
    if text != original:
        support.write_text(text, encoding="utf-8")
        return True
    return False


def main() -> int:
    for project in PROJECTS:
        repo = ROOT / project.path
        fix_support_file(repo)
        readme = repo / "README.md"
        if not readme.exists():
            raise FileNotFoundError(readme)
        readme.write_text(insert_promo(readme.read_text(encoding="utf-8"), project, "en"), encoding="utf-8")

        zh_readme = repo / "README-ZH.md"
        zh_text = zh_readme_source(project)
        zh_readme.write_text(insert_promo(zh_text, project, "zh"), encoding="utf-8")

        if project.kind == "homebrew":
            assets = repo / "assets"
            if assets.exists():
                shutil.rmtree(assets)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
