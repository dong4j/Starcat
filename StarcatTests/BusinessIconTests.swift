//
//  BusinessIconTests.swift
//  StarcatTests
//
//  验证业务图标资源、跨页面映射和紧凑尺寸；离屏测试不打开或操作应用窗口。
//

import AppKit
import SwiftUI
import Testing
@testable import Starcat

/// 资源测试避免只改调用点却遗漏 Asset Catalog，导致实际界面出现空白图标。
@MainActor
@Suite("Business icons")
struct BusinessIconTests {
    @Test("补充业务图标存在且为可着色模板", arguments: BusinessIcon.Symbol.allCases)
    func assetsAreBundledTemplates(_ symbol: BusinessIcon.Symbol) throws {
        let image = try #require(NSImage(named: symbol.rawValue))
        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: 24, height: 24))
    }

    @Test("图标遵循显示尺寸而不是 24px 素材网格", arguments: BusinessIcon.Symbol.allCases.filter(\.isAsset), [11.0, 13.0, 14.0, 16.0, 18.0])
    func renderingKeepsRequestedSize(_ symbol: BusinessIcon.Symbol, size: Double) throws {
        let renderer = ImageRenderer(content: BusinessIcon(symbol, pointSize: size)
            .foregroundStyle(.primary)
            .dynamicTypeSize(.large))
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        #expect(image.width == Int(size))
        #expect(image.height == Int(size))
    }

    /// 校验编译后的实际像素，防止 SVG 虽已打包，却为空白或两种含义误用同一图形。
    @Test("Fork 身份与次数在紧凑尺寸下均非空且图形不同", arguments: [11.0, 14.0], [ColorScheme.light, .dark])
    func forkGlyphsAreDistinct(size: Double, colorScheme: ColorScheme) throws {
        let identity = try iconPixels(.forkedRepository, size: size, colorScheme: colorScheme)
        let count = try iconPixels(.forkCount, size: size, colorScheme: colorScheme)
        #expect(identity.contains { $0 != 0 })
        #expect(count.contains { $0 != 0 })
        #expect(identity != count)
    }

    /// 身份与数量同时出现时，明暗主题都需通过绿 / 蓝配色辅助区分，且不能改变原计数色。
    @Test("Forked 身份使用绿色，Fork 次数保持蓝色", arguments: [ColorScheme.light, .dark])
    func forkColorsStayDistinct(colorScheme: ColorScheme) throws {
        let identity = try #require(NSColor(
            StatSemanticColor.forked.resolved(colorScheme: colorScheme)
        ).usingColorSpace(.sRGB))
        #expect(identity.greenComponent > identity.redComponent)
        #expect(identity.greenComponent > identity.blueComponent)
        #expect(StatSemanticColor.fork.resolved(colorScheme: colorScheme)
            == Color.fromHex6(colorScheme == .dark ? 0x60A5FA : 0x2563EB))
    }

    @Test("工作区标题沿用 RAG 位置，SF 图形与 RAG 图形的实际大小一致", arguments: InterfaceScale.allCases)
    func workspaceRailTitleAndInkMatchRAG(scale: InterfaceScale) throws {
        let ragIcon = BusinessIcon(.ragWorkspace, pointSize: 28, weight: .semibold).foregroundStyle(.black)
        let baseline = HStack(spacing: 9) {
            ragIcon
            VStack(alignment: .leading, spacing: 2) {
                Text("Rail").font(scale.font(.panelTitle))
                Text("Detail").font(scale.font(.caption)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        let rag = WorkspaceRailHeader(title: "Rail", subtitle: "Detail") { ragIcon } badge: { EmptyView() }
        let agent = WorkspaceRailHeader(title: "Rail", subtitle: "Detail") {
            WorkspaceRailSymbol(name: "sparkles.rectangle.stack")
        } badge: {
            Text("Beta").font(scale.font(.captionSmall, weight: .medium))
                .padding(.horizontal, 6).padding(.vertical, 2).fixedSize().padding(.bottom, -1)
        }
        let skill = WorkspaceRailHeader(title: "Rail", subtitle: "Detail") {
            WorkspaceRailSymbol(name: "square.stack.3d.up")
        } badge: { EmptyView() }

        func render(_ view: some View) throws -> NSBitmapImageRep {
            let renderer = ImageRenderer(content: view.padding(14).frame(width: 180)
                .environment(\.starcatInterfaceScale, scale).dynamicTypeSize(.large))
            renderer.scale = 2
            return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        }
        func ink(_ bitmap: NSBitmapImageRep, columns: Range<Int>) throws -> CGRect {
            var bounds = CGRect.null
            for y in 0..<bitmap.pixelsHigh {
                for x in columns where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                    bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            return try #require(!bounds.isNull ? bounds : nil)
        }

        let reference = try render(baseline)
        let referenceInk = try ink(reference, columns: 28..<84)
        let referenceText = try ink(reference, columns: 100..<150)
        for bitmap in [try render(rag), try render(agent), try render(skill)] {
            #expect(bitmap.pixelsHigh == reference.pixelsHigh)
            #expect(try ink(bitmap, columns: 100..<150) == referenceText)
            let icon = try ink(bitmap, columns: 28..<84)
            // 允许 2pt 的描边抗锯齿与系统符号长宽比差异，比较的是可见最大边和中心。
            #expect(abs(max(icon.width, icon.height) - max(referenceInk.width, referenceInk.height)) <= 4)
            #expect(abs(icon.midX - referenceInk.midX) <= 4)
            #expect(abs(icon.midY - referenceInk.midY) <= 4)
        }
    }

    /// 两枚图标占用相同槽位，身份与计数的区别不能让胶囊高度随语义变化。
    @Test("Fork 徽章复用相同尺寸", arguments: InterfaceScale.allCases)
    func forkBadgeSizesMatch(scale: InterfaceScale) throws {
        func renderedSize(_ symbol: BusinessIcon.Symbol) throws -> CGSize {
            let renderer = ImageRenderer(content: MetaBadge(
                businessIcon: symbol, text: "12", tint: .blue
            ).environment(\.starcatInterfaceScale, scale).dynamicTypeSize(.large))
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            return CGSize(width: image.width, height: image.height)
        }
        #expect(try renderedSize(.forkedRepository) == renderedSize(.forkCount))
    }

    /// 离屏栅格化只读取当前测试视图，不获取屏幕或应用窗口。
    private func iconPixels(_ symbol: BusinessIcon.Symbol, size: Double, colorScheme: ColorScheme) throws -> Data {
        let renderer = ImageRenderer(content: BusinessIcon(symbol, pointSize: size)
            .foregroundStyle(.primary)
            .environment(\.colorScheme, colorScheme)
            .dynamicTypeSize(.large))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        return try #require(image.dataProvider?.data) as Data
    }

    /// 共享来源和窗口标题必须同源；只测单个资源存在，无法发现另一页仍引用旧图标。
    @Test("主侧栏、Agent 来源和 RAG 设置共享业务语义")
    func navigationMappingsStayConsistent() {
        #expect(ExploreMode.awesome.businessIcon == .curatedCollection)
        #expect(SidebarRootPage.insights.iconSource == .business(.insightsOverview))
        #expect(AgentRepositorySource.discovery.iconSource == .business(ExploreMode.discover.businessIcon))
        #expect(AgentRepositorySource.trending.iconSource == .business(ExploreMode.trending.businessIcon))
        #expect(AgentRepositorySource.weekly.iconSource == .business(ExploreMode.weekly.businessIcon))
        #expect(SidebarItem.library.iconSource == AgentRepositorySource.knowledge.iconSource)
        #expect(SidebarItem.allStars.iconSource == AgentRepositorySource.starred.iconSource)
        #expect(RAGSettingsSection.inference.settingsTab == .ragInference)
        #expect(RAGSettingsSection.allCases == [.inference, .retrieval])
        #expect(RAGSettingsSection.retrieval.settingsTab == .ragRetrieval)
        #expect(AppBackgroundTask.Kind.indexing.icon == .aiIndex)
        #expect(AppBackgroundTask.Kind.grouping.icon == .groups)
        #expect(AppBackgroundTask.Kind.tags.icon == .tags)
    }

    @Test("RAG 引用与分片的内容类型一致，摘要不再使用翻译图标")
    func citationMappingsStayConsistent() {
        #expect(RAGChunkSource.readme.iconSource == RAGCitationSource.readme.iconSource)
        #expect(RAGChunkSource.notes.iconSource == RAGCitationSource.notes.iconSource)
        #expect(RAGChunkSource.summary.iconSource == RAGCitationSource.summary.iconSource)
        #expect(RAGChunkSource.metadata.iconSource == RAGCitationSource.metadata.iconSource)
        #expect(RAGCitationSource.summary.iconSource == .business(.summary))
        #expect(RAGCitationSource.summary.iconSource != .business(.translation))
        #expect(RAGCitationSource.repoContext.iconSource == .business(.codeContext))
        #expect(RAGPlanSectionHelpTopic.repoContext.systemImage == "chevron.left.forwardslash.chevron.right")
        #expect(BuiltInAgents.untaggedTidy.iconSource == .business(.tags))
    }

    /// 导航与内容区用同一语义，避免之后只修正详情、遗漏洞察的入口图标。
    @Test("洞察分类复用业务图标，个人画像使用单人资产")
    func insightsMappingsStayConsistent() {
        #expect(InsightsActionID.untagged.iconSource == .business(.untagged))
        #expect(InsightsTopic.health.iconSource == .business(.repositoryHealth))
        #expect(InsightsActionID.healthPending.iconSource == .business(.repositoryHealth))
        #expect(InsightsTopic.knowledgeProfile.iconSource == .business(.knowledgeProfile))
    }

    @Test("向量模型与推荐服务在不同配置入口保持同源")
    func modelAndServiceMappingsStayConsistent() {
        #expect(AIModelCapability.embedding.iconSource == .business(.embedding))
        #expect(LocalAIModelType.embedding.iconSource == AIModelCapability.embedding.iconSource)
        #expect(ThirdPartyService.recommend.iconSource == .business(.recommendations))
        #expect(LocalAIModelType.reranker.iconSource == .system("arrow.up.arrow.down"))
        #expect(LocalAIModelType.llm.iconSource == .system("bubble.left.and.text.bubble.right"))
    }

    /// 图标名称不同仍可能误打包相同素材，因此比较编译后、同一颜色下的实际图形。
    @Test("MCP、向量、CodeFlow、相似推荐图形可区分", arguments: [13.0, 18.0], [ColorScheme.light, .dark])
    func featureGlyphsAreDistinct(size: Double, colorScheme: ColorScheme) throws {
        let symbols: [BusinessIcon.Symbol] = [.mcp, .embedding, .codeFlow, .recommendations]
        let pixels = try symbols.map { try iconPixels($0, size: size, colorScheme: colorScheme) }
        #expect(pixels.allSatisfy { $0.contains { $0 != 0 } })
        #expect(Set(pixels).count == symbols.count)
    }

    /// 仅替换 chip 内的图形；许可证从 SF 换成资源不能改变标题区块的宽高。
    @Test("洞察补充素材保持既有区块尺寸", arguments: [ColorScheme.light, .dark])
    func insightsSectionSizeStaysStable(colorScheme: ColorScheme) throws {
        func renderedSize(_ source: BusinessIcon.Source) throws -> CGSize {
            let renderer = ImageRenderer(content: InsightsSectionContainer(
                title: "insights.section.licenses",
                subtitle: "insights.section.licenses.subtitle",
                iconSource: source
            ) {
                Text(verbatim: "10")
            }
            .frame(width: 320)
            .environment(\.colorScheme, colorScheme)
            .dynamicTypeSize(.large))
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            return CGSize(width: image.width, height: image.height)
        }

        #expect(try renderedSize(.business(.license)) == renderedSize(.system("checkmark.seal.fill")))
    }

    /// 固定容器代表既有 Label 图标列；覆盖明暗主题与三个字号档，不依赖真实屏幕。
    @Test("所有业务图标在明暗主题和字号档位中不改变图标列", arguments: [ColorScheme.light, .dark])
    func iconSlotsStayBounded(colorScheme: ColorScheme) throws {
        for scale in InterfaceScale.allCases {
            for symbol in BusinessIcon.Symbol.allCases {
                let side = 18 * scale.multiplier
                let renderer = ImageRenderer(content: BusinessIcon(symbol, pointSize: 13 * scale.multiplier, weight: .medium)
                    .foregroundStyle(.secondary)
                    .frame(width: side, height: side)
                    .environment(\.colorScheme, colorScheme)
                    .dynamicTypeSize(.large))
                renderer.scale = 2
                let image = try #require(renderer.cgImage)
                #expect(abs(CGFloat(image.width) / 2 - side) < 1)
                #expect(abs(CGFloat(image.height) / 2 - side) < 1)
            }
        }
    }
}
