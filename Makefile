# Starcat 开发期常用命令汇总。
#
# 用途：把日常排错 / 复位 / 启动用的几条裸 shell 命令固化下来，避免每次手敲；
#       同时让 path、目标名集中维护，新增子命令只需在本文件追加 target。
#
# 设计取舍：
# - 所有 target 都标 .PHONY —— 它们是「动作」而不是产物文件，避免与同名文件冲突。
# - APP_SUPPORT 走变量是因为「沙盒 Container 内的 Application Support」路径含空格，
#   shell 行内必须用双引号包变量；定义处不带引号（否则引号会被当成路径字符）。
# - 默认 target 设为 help，单独 `make` 时不会误触 destructive 操作。
#
# 跑测统一走 scripts/run-tests.sh：脚本会检查 Xcode IDE 是否退出，并使用固定的
# build/DerivedData-Tests，避免测试缓存污染 App Store / Direct 的 Debug 目录。

# --- 路径常量 ---

# macOS 沙盒下 Starcat 的真实数据根。注意：不是 ~/Library/Application Support/，
# 而是 Containers/<bundle-id>/Data/... ——沙盒应用永远走 Container 视图。
APP_SUPPORT := $(HOME)/Library/Containers/com.starcat.app.store/Data/Library/Application Support/com.starcat.app

# Direct / 非 App Store Debug App 的数据根。当前 App Support 子目录由
# `AppConstants.bundleIdentifier` 决定，仍是 com.starcat.app。
DEBUG_APP_SUPPORT := $(HOME)/Library/Application Support/com.starcat.app

# 脚本入口参数。示例：
#   make build-dmg VERSION=0.1.0
#   make release VERSION=v0.1.0 RELEASE_FLAGS="--dry-run"
#   make linguist LINGUIST_ARGS="--local /tmp/languages.yml"
#   make test TEST_ARGS="-only-testing:StarcatTests/TagRepositoryTests"
VERSION ?= 0.0.1
RELEASE_FLAGS ?=
LINGUIST_ARGS ?=
TEST_ARGS ?=
APPSTORE_TEAM ?= 8WCUMGCWMB
NOTARY_PROFILE ?= starcat-notary
SUBMISSION_ID ?=

APPSTORE_ARCHIVE := $(CURDIR)/dist/appstore/Starcat-AppStore.xcarchive

# --- 默认 target：不带参数跑 `make` 时显示帮助，避免误触 reset-db ---

.DEFAULT_GOAL := help

.PHONY: help build-appstore build-direct run-appstore run-direct test benchmark-search-content-policy test-build-scripts check-package-lock test-package-lock test-codebase-fetch reset-db reset-anysearch-cache reset-chat-cache reset-all show-data clean start-supports build-dmg release-store release-dry-run package-appstore open-appstore-archive package-direct-debug package-direct-debug-signed package-direct package-direct-notarized release-direct release-direct-development release-direct-retry release-direct-unnotarized pr-helper bump-version linguist sync-fly-secrets setup-production-api-keys deploy-pages deploy-pages-test

help: ## 列出所有可用命令
	@echo "Starcat 常用命令："
	@echo ""
	@echo "  make build-appstore         构建并校验 App Store / 沙盒 Debug，不启动"
	@echo "  make build-direct           构建并校验 Direct / 非 App Store Debug，不启动"
	@echo "  make run-appstore           执行 scripts/run-debug-appstore.sh（App Store / 沙盒 Debug）"
	@echo "  make run-direct             执行 scripts/run-debug-direct.sh（Direct / 非 App Store Debug）"
	@echo "  make test                   使用稳定版 Xcode 和 build/DerivedData-Tests 跑全量单测"
	@echo "  make test TEST_ARGS=\"...\"   向 xcodebuild 追加参数，例如 -only-testing:StarcatTests/Foo"
	@echo "  make benchmark-search-content-policy  用优化构建测量内容筛选热态性能"
	@echo "  make test-build-scripts     验证 Debug 构建缓存隔离与最终产物版本"
	@echo "  make check-package-lock     检查生成工程是否使用受控 SwiftPM 版本组合"
	@echo "  make test-package-lock      验证锁文件恢复与漂移检测"
	@echo "  make test-codebase-fetch    隔离验证 Codebase 校验与资源替换边界"
	@echo ""
	@echo "App Store："
	@echo "  make package-appstore       生成 App Store archive，不上传"
	@echo "  make open-appstore-archive  打开 App Store archive，交给 Xcode Organizer 上传"
	@echo ""
	@echo "Direct："
	@echo "  make package-direct-debug VERSION=0.1.0       生成含 Debug 菜单的本地 Direct 测试 DMG"
	@echo "  make package-direct-debug-signed VERSION=0.1.0 生成签名、公证且可外发的 Direct Debug DMG"
	@echo "  make package-direct VERSION=0.1.0             生成未公证 Direct DMG，不上传"
	@echo "  make package-direct-notarized VERSION=0.1.0   生成并公证 Direct DMG，不上传"
	@echo "  make release-direct VERSION=0.1.0             完整正式发布 Direct 版本"
	@echo "  make release-direct-development VERSION=1.9.3-beta.1  发布 Direct Beta 版"
	@echo "  make release-direct-retry VERSION=0.1.0 SUBMISSION_ID=<id>  续跑已有公证任务"
	@echo "  make release-direct-unnotarized VERSION=0.1.0 临时发布未公证 Direct DMG"
	@echo ""
	@echo "Legacy："
	@echo "  make build-dmg VERSION=0.1.0 打包 Release DMG（调用 scripts/build-dmg.sh）"
	@echo "  make release-store VERSION=v0.1.0  Store 历史发版入口：tag + DMG + push tag（调用 scripts/release-store.sh）"
	@echo "  make release-dry-run VERSION=v0.1.0  演练发版流程，不实际改动"
	@echo "  make pr-helper              PR 自动化：dev → main 创建/合并/清理（要求工作区干净）"
	@echo "  make bump-version           手动调试版本号脚本（正常由 Xcode build phase 调用）"
	@echo "  make linguist               生成 Linguist 语言元数据（可传 LINGUIST_ARGS）"
	@echo "  make reset-db               清空本地数据库（删除 users/ 目录下所有 sqlite，下次启动重建）"
	@echo "  make reset-anysearch-cache  清空 AnySearch 离线缓存（global / ai-summary 子目录）"
	@echo "  make reset-chat-cache       清空 AI 聊天历史（用户对话记录，不可恢复）"
	@echo "  make reset-all              聚合：reset-db + reset-anysearch-cache（故意不含 chat-cache）"
	@echo "  make show-data              在 Finder 中打开 App Store / Direct 两个 App Support 目录"
	@echo "  make clean                  删除 build/ 目录（清掉 xcodebuild 的 DerivedData 与产物）"
	@echo "  make start-supports         启动 supports/ 目录下的所有后端服务（trending / wiki / weekly / sharing / recommend / discovery）"
	@echo "  make sync-fly-secrets              从 supports 各 API .env 并行同步 secrets 到 Fly.io"
	@echo "  make setup-production-api-keys    从 starcat-api/.env 共用 Key 写入 Secrets.xcconfig（七槽同值）"
	@echo "  make deploy-pages                部署生产 nginx + 静态页到 https://starcat.ink"
	@echo "  make deploy-pages-test           部署测试 nginx + 静态页到 https://test.starcat.ink"
	@echo ""

build-appstore: ## 构建并校验 App Store / 沙盒 Debug，不启动
	@bash scripts/run-debug-appstore.sh --build-only

build-direct: ## 构建并校验 Direct / 非 App Store Debug，不启动
	@bash scripts/run-debug-direct.sh --build-only

benchmark-search-content-policy: ## 只编译纯 Foundation 策略并测量，不构建或启动 App
	@bash scripts/benchmark-search-content-policy.sh

run-appstore: ## App Store / 沙盒 Debug
	@bash scripts/run-debug-appstore.sh

run-direct: ## Direct / 非 App Store Debug
	@bash scripts/run-debug-direct.sh

test-build-scripts: ## 验证 Debug 构建缓存隔离与最终产物版本
	@bash scripts/tests/test-debug-build-environment.sh
	@python3 -m unittest discover -s scripts/tests -p test_bump_version.py

check-package-lock: ## 只读检查当前解析版本与受控锁文件一致
	@python3 scripts/sync-swift-package-lock.py check

.PHONY: test-grdb-migration
test-grdb-migration: ## 使用当前 build-appstore 的 GRDB 对象验证合成旧库、事务与观察
	@bash scripts/test-dependency-component.sh grdb

.PHONY: test-zip-context
test-zip-context: ## 使用当前 build-appstore 的 ZIPFoundation 对象，无宿主验证合成仓库
	@bash scripts/test-dependency-component.sh zip

test-package-lock: ## 使用隔离目录验证锁文件恢复与版本漂移检测
	@python3 -m unittest discover -s scripts/tests -p test_swift_package_lock.py

test-codebase-fetch: ## 不联网或修改真实资源，验证归档与二进制身份检查
	@python3 -m unittest discover -s scripts/tests -p test_codebase_fetch.py

.PHONY: test-vector-fixtures
test-vector-fixtures: ## 用独立公开的 STARCAT_EMBEDDING_FIXTURE、STARCAT_RERANK_FIXTURE 验证合成索引
	@bash scripts/test-granite-fixture.sh vector

.PHONY: test-granite-fixture
test-granite-fixture: ## 使用 STARCAT_GRANITE_FIXTURE 固定公开模型、隔离验证生成，不入册
	@bash scripts/test-granite-fixture.sh

.PHONY: test-codex-session
test-codex-session: ## 用 STARCAT_CODEX_FIXTURE_PACKAGE 的已核验包验证只读会话；仅连本机夹具
	@python3 -I scripts/tests/codex_session_smoke.py

.PHONY: test-runtime-downloads
test-runtime-downloads: ## 使用 STARCAT_RUNTIME_FIXTURE_ROOT 的真实归档验证 Direct 安装器
	@bash scripts/test-runtime-downloads.sh

test: ## 使用稳定版 Xcode 和固定测试缓存跑单测（可用 TEST_ARGS 过滤 Suite）
	@bash scripts/run-tests.sh $(TEST_ARGS)

## 打包 Release DMG（VERSION=0.1.0）
build-dmg: 
	# 内部会跑 xcodegen + xcodebuild Release；脚本要求版本号为 X.Y.Z。
	@bash scripts/build-dmg.sh "$(VERSION)"

## 发版总入口（VERSION=v0.1.0 RELEASE_FLAGS="--skip-push"）
release-store: 
	# release-store.sh 会打本地 tag、构建 DMG，并按参数决定是否 push tag。
	# 这是发版动作，必须显式传 VERSION，避免误用默认 0.0.1 发版。
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make release-store VERSION=v0.1.0"; \
		exit 1; \
	fi
	@bash scripts/release-store.sh "$(VERSION)" $(RELEASE_FLAGS)

## 演练发版流程（VERSION=v0.1.0）
release-dry-run: 
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make release-dry-run VERSION=v0.1.0"; \
		exit 1; \
	fi
	@bash scripts/release-store.sh "$(VERSION)" --dry-run $(RELEASE_FLAGS)

## 生成 App Store archive，不自动上传
package-appstore:
	@STARCAT_DEVELOPMENT_TEAM="$(APPSTORE_TEAM)" bash scripts/package-appstore.sh

## 打开 App Store archive，交给 Xcode Organizer 上传
open-appstore-archive:
	@if [ ! -d "$(APPSTORE_ARCHIVE)" ]; then \
		echo "未找到 App Store archive，请先执行：make package-appstore"; \
		exit 1; \
	fi
	@open "$(APPSTORE_ARCHIVE)"

## 生成含 Debug 菜单的本地 Direct 测试 DMG（VERSION=0.1.0）
package-direct-debug:
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make package-direct-debug VERSION=0.1.0"; \
		exit 1; \
	fi
	@bash scripts/package-direct-debug.sh "$(VERSION)"

## 生成签名、公证且可交付外部测试者的 Direct Debug DMG（VERSION=0.1.0）
package-direct-debug-signed:
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make package-direct-debug-signed VERSION=0.1.0"; \
		exit 1; \
	fi
	@STARCAT_NOTARY_PROFILE="$(NOTARY_PROFILE)" \
	bash scripts/package-direct-debug-signed.sh "$(VERSION)"

## 生成未公证 Direct DMG，不执行发布上传（VERSION=0.1.0）
package-direct:
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make package-direct VERSION=0.1.0"; \
		exit 1; \
	fi
	@bash scripts/package-direct.sh "$(VERSION)"

## 生成并公证 Direct DMG，不执行发布上传（VERSION=0.1.0）
package-direct-notarized:
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make package-direct-notarized VERSION=0.1.0"; \
		exit 1; \
	fi
	@STARCAT_NOTARIZE=1 \
	STARCAT_NOTARY_PROFILE="$(NOTARY_PROFILE)" \
	bash scripts/package-direct.sh "$(VERSION)"

## 完整正式发布 Direct 版本（VERSION=0.1.0）
release-direct:
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make release-direct VERSION=0.1.0"; \
		exit 1; \
	fi
	@STARCAT_NOTARIZE=1 \
	STARCAT_NOTARY_PROFILE="$(NOTARY_PROFILE)" \
	bash scripts/release-direct.sh "$(VERSION)"

## 发布 Direct Beta 版（VERSION=1.9.3-beta.1）
release-direct-development:
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传 Beta 版本号，例如：make release-direct-development VERSION=1.9.3-beta.1"; \
		exit 1; \
	fi
	@STARCAT_NOTARIZE=1 \
	STARCAT_NOTARY_PROFILE="$(NOTARY_PROFILE)" \
	bash scripts/release-direct-development.sh "$(VERSION)"

## 使用已有 Submission ID 续跑 Direct 正式发布（VERSION=0.1.0 SUBMISSION_ID=<id>）
release-direct-retry:
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make release-direct-retry VERSION=0.1.0 SUBMISSION_ID=<id>"; \
		exit 1; \
	fi
	@if [ -z "$(SUBMISSION_ID)" ]; then \
		echo "请显式传 Submission ID，例如：make release-direct-retry VERSION=$(VERSION) SUBMISSION_ID=<id>"; \
		exit 1; \
	fi
	@STARCAT_NOTARIZE=1 \
	STARCAT_NOTARY_PROFILE="$(NOTARY_PROFILE)" \
	STARCAT_NOTARY_SUBMISSION_ID="$(SUBMISSION_ID)" \
	STARCAT_RELEASE_SKIP_TAG=1 \
	bash scripts/release-direct.sh "$(VERSION)"

## 临时发布未公证 Direct DMG（VERSION=0.1.0）
release-direct-unnotarized:
	# 该入口只用于 Apple Notary 不可用时走通后续流程；产物不能作为正式公开发布包。
	@if [ "$(origin VERSION)" = "file" ]; then \
		echo "请显式传版本号，例如：make release-direct-unnotarized VERSION=0.1.0"; \
		exit 1; \
	fi
	@STARCAT_RELEASE_ALLOW_UNNOTARIZED=1 \
	STARCAT_RELEASE_SKIP_BRANCH_CHECK=1 \
	STARCAT_RELEASE_SKIP_NGINX=1 \
	STARCAT_RELEASE_SKIP_SITE=1 \
	STARCAT_RELEASE_SKIP_DIRTY_CHECK=1 \
	STARCAT_RELEASE_SKIP_TAG=1 \
	bash scripts/release-direct.sh "$(VERSION)"

pr-helper: ## PR 自动化脚本（要求 dev 分支 + 工作区干净）
	# 会推送 dev、创建 PR、尝试合并并清理远端 dev；运行前请确认当前分支与工作区状态。
	@bash scripts/pr-helper.sh

bump-version: ## 手动调试版本号脚本（正常由 Xcode build phase 调用）
	@bash scripts/bump-version.sh

linguist: ## 生成 Linguist 语言元数据（LINGUIST_ARGS="--local file.yml"）
	@python3 scripts/generate_linguist_metadata.py $(LINGUIST_ARGS)

show-data: ## 在 Finder 中打开沙盒 / 非沙盒两个 App Support 目录
	@open -R "$(APP_SUPPORT)/users"
	@open -R "$(DEBUG_APP_SUPPORT)/users"
	
reset-db: ## 清空所有本地数据库文件（destructive）
	@echo "即将删除：$(APP_SUPPORT)/users"
	@rm -rf "$(APP_SUPPORT)/users"
	@echo "已清空 users/ 目录，下次启动 Starcat 会按当前 V1 schema 重建。"

reset-anysearch-cache: ## 清空 AnySearch 离线缓存（destructive，但可重拉）
	# 真实写入位置见 `DiskAnySearchCache.rootURL()` —— Application Support/com.starcat.app/anysearch-cache/
	# 内部分 `global/<sha256[:2]>/<sha256>.json`（⌘K 弹层）+ `ai-summary/<repo-id>.json`（AI 摘要）两类。
	# 清掉后 cache miss 会重新走网络，仅影响响应时延 / AnySearch + AI 摘要 API 配额。
	@echo "即将删除：$(APP_SUPPORT)/anysearch-cache"
	@rm -rf "$(APP_SUPPORT)/anysearch-cache"
	@echo "已清空 anysearch-cache/，后续 ⌘K 搜索与 AI 摘要会按 cache miss 重新拉取。"

reset-chat-cache: ## 清空 AI 聊天历史（destructive，不可恢复）
	# 真实写入位置见 `DiskChatHistoryStore.rootURL()` —— Application Support/com.starcat.app/chat-history/
	# 结构：<owner>/<repo>/<sessionUUID>/{metadata.json, chunks/*.json}。
	# ⚠️ 这是用户与 AI 的真实对话历史，删了找不回来；reset-db 至少 starred 可重同步，这个不行。
	@echo "⚠️  即将删除：$(APP_SUPPORT)/chat-history"
	@echo "    这会清空所有 owner/repo 下的 AI 聊天记录，删除后无法恢复。"
	@rm -rf "$(APP_SUPPORT)/chat-history"
	@echo "已清空 chat-history/。"

reset-all: reset-db reset-anysearch-cache reset-chat-cache ## 聚合 reset-db + reset-anysearch-cache
	# 用 Make prerequisites 串行执行：上面两个 target 按声明顺序跑完后再进本 recipe。
	# 故意不带 reset-chat-cache —— 那是用户与 AI 的真实对话历史，"清掉所有缓存" 应该是
	# 安全动作；要清聊天记录请显式 `make reset-chat-cache`。
	@echo ""
	@echo "✅ 已聚合执行 reset-db + reset-anysearch-cache。"
	@echo "   AI 聊天历史（chat-history/）保留，如需清理请显式跑 make reset-chat-cache。"

clean: ## 删除 build/ 目录（清掉 xcodebuild 的 DerivedData 与产物）
	@echo "即将删除：$(CURDIR)/build"
	@rm -rf build
	@echo "已删除 build/，下次 make run-appstore、make run-direct 或 make test 会重新跑 xcodegen + 全量构建。"

## 启动 supports/ 目录下的后端服务总入口
start-supports: ## 启动 supports/ 目录下的后端服务总入口
	# Make 每条 recipe 行独立 shell，cd 与执行必须在同一行用 && 串起来，
	# 否则 cd 在子 shell 退出后失效，./start-all.sh 会找不到。
	cd supports && ./start-all.sh

stop-supports: ## 停止 supports/ 目录下的后端服务总入口
	cd supports && ./start-all.sh --stop

sync-fly-secrets: ## 从 supports 各 API .env 同步 fly secrets
	@$(MAKE) -C supports fly-secrets-all

setup-production-api-keys: ## 从 starcat-api/.env 共用 Key 写入 Secrets.xcconfig（七槽同值）
	@bash scripts/sync-production-api-keys-from-env.sh

deploy-pages: ## 部署生产 nginx + 静态页到 https://starcat.ink
	@cd supports/starcat-site/direct && ./deploy.sh

deploy-pages-test: ## 部署测试 nginx + 静态页到 https://test.starcat.ink
	@cd supports/starcat-site/direct-test && ./deploy.sh
