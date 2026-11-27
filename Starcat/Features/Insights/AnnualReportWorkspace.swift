//
//  AnnualReportWorkspace.swift
//  Starcat
//
//  洞察双栏中的年报阅读器。进入优先读磁盘，首次生成、刷新和模型调用各有显式入口。
//

import SwiftUI

struct AnnualReportWorkspace: View {
    let accountID: Int64
    let openRepository: (RepositoryDeepLink) -> Void
    @Environment(AppDependencies.self) private var app
    @State private var year = Calendar(identifier: .gregorian).component(.year, from: Date())
    @State private var zone = TimeZone.current
    @State private var saved: [AnnualReportSnapshot.Key] = []
    private static let regions = Dictionary(grouping: TimeZone.knownTimeZoneIdentifiers) {
        String($0.split(separator: "/").first ?? Substring($0))
    }

    var body: some View {
        let key = AnnualReportSnapshot.Key(accountID: accountID, year: year, timeZone: zone)
        AnnualReportReader(key: key, openRepository: openRepository) {
            HStack {
                let current = Calendar(identifier: .gregorian).component(.year, from: Date())
                Picker("insights.annual.year", selection: $year) {
                    ForEach(Set(2008...current).union(saved.map(\.year)).sorted(by: >), id: \.self) { Text(verbatim: String($0)).tag($0) }
                }.labelsHidden().fixedSize()
                Menu {
                    ForEach(Set(saved.map(\.timeZone) + [.current, .gmt, zone]).sorted { $0.identifier < $1.identifier }, id: \.self) {
                        zoneOption($0)
                    }
                    Divider()
                    ForEach(Self.regions.keys.sorted(), id: \.self) { region in
                        Menu {
                            ForEach(Self.regions[region] ?? [], id: \.self) { identifier in
                                if let option = TimeZone(identifier: identifier) { zoneOption(option) }
                            }
                        } label: { Text(verbatim: region) }
                    }
                } label: { Text(verbatim: zone.identifier) }
                .fixedSize().accessibilityLabel("insights.annual.zone").accessibilityValue(Text(verbatim: zone.identifier))
            }
        }
        .id(key)
        .task(id: accountID) { saved = (try? await app.annualReports.savedKeys(accountID: accountID)) ?? [] }
    }

    private func zoneOption(_ option: TimeZone) -> some View {
        Button { zone = option } label: {
            if option == zone { Label { Text(verbatim: option.identifier) } icon: { Image(systemName: "checkmark") } }
            else { Text(verbatim: option.identifier) }
        }
    }
}

/// 当前年份/时区有独立任务和 WebView 身份，快速换年或切号不会显示上一份报告。
private struct AnnualReportReader<Filters: View>: View {
    enum Action { case open, generate, interpret }
    struct Request: Equatable { let action: Action; var id = UUID() }
    struct Display {
        let snapshot: AnnualReportSnapshot
        let reading: AnnualReportReading
        let json: String
        let revision = UUID()
    }
    let key: AnnualReportSnapshot.Key
    let openRepository: (RepositoryDeepLink) -> Void
    @ViewBuilder let filters: () -> Filters
    @Environment(AppDependencies.self) private var app
    @Environment(\.locale) private var locale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppSettings.self) private var settings
    @State private var request = Request(action: .open)
    @State private var display: Display?
    @State private var busy = true
    @State private var painted = false
    @State private var webFailure = false
    @State private var webID = UUID()
    @State private var message: String?
    @State private var showShare = false
    @State private var confirmAI = false

    var body: some View {
        VStack(spacing: 0) {
            InsightsColumnHeader {
                Text("insights.annual.title").font(interfaceScale.font(.panelTitle)).accessibilityAddTraits(.isHeader)
            } controls: {
                HStack(spacing: 10) {
                    filters()
                    if display != nil {
                        Button { showShare = true } label: { Image(systemName: "square.and.arrow.up") }
                            .help("insights.annual.publicPreview").accessibilityLabel("insights.annual.publicPreview")
                        SyncIconButton(isRefreshing: busy, disabled: busy, tooltip: String.l10n("insights.refresh")) {
                            request = Request(action: .generate)
                        }
                    }
                }
            }
            .background { Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture()).allowsWindowActivationEvents() }
            Divider()
            if let message {
                Text(LocalizedStringKey(message)).font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let display {
                if webFailure {
                    ContentUnavailableView {
                        Label("error.loadFailed", systemImage: "doc.text")
                    } actions: {
                        Button("action.retry") { painted = false; webFailure = false; webID = UUID() }
                    }
                } else {
                    ZStack {
                        AnnualReportWebView(json: display.json, revision: display.revision,
                                            localeID: locale.identifier(.bcp47),
                                            dark: colorScheme == .dark, reduceMotion: reduceMotion || settings.disableAnimations,
                                            scale: interfaceScale.multiplier) { action, id in
                            guard app.authSession.state.user?.id == key.accountID, app.database.currentUserId == key.accountID else { return }
                            switch action {
                            case "painted": painted = true
                            case "failed": webFailure = true
                            case "share": showShare = true
                            case "interpret": if !busy { confirmAI = true }
                            case "repository": if let id, let link = display.reading.repositoryLink(id) { openRepository(link) }
                            default: break
                            }
                        }
                        .id(webID)
                        .opacity(painted ? 1 : 0)
                        .accessibilityHidden(!painted)
                        if !painted { skeleton }
                    }
                }
            } else if busy {
                skeleton
            } else {
                opening
            }
        }
        .task(id: request) { await perform(request) }
        .confirmationDialog("insights.annual.interpret", isPresented: $confirmAI) {
            Button("insights.annual.interpret") { request = Request(action: .interpret) }
            Button("common.cancel", role: .cancel) {}
        } message: { Text("insights.annual.consent") }
        .sheet(isPresented: $showShare) {
            if let report = display?.snapshot { AnnualReportShareSheet(report: report).appLocaleEnvironment() }
        }
    }

    /// 首次进入也显示报告年份、数据来源和明确的生成动作；装饰轨道不表达统计量。
    private var opening: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(verbatim: "GITHUB × STARCAT   /   WRAPPED").font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: String(key.year)).font(.system(size: 68 * interfaceScale.multiplier, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("insights.annual.title").font(.title.weight(.semibold))
                Text("insights.annual.startHint").foregroundStyle(.secondary).frame(maxWidth: 460, alignment: .leading)
                Button("insights.annual.generate") { request = Request(action: .generate) }
                    .controlSize(.large).buttonStyle(.borderedProminent)
            }
            .padding(36).frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .topTrailing) {
                ZStack {
                    ForEach([-34.0, 34.0], id: \.self) { angle in
                        Ellipse().strokeBorder(.purple.opacity(0.25)).frame(width: 188, height: 78)
                            .rotationEffect(.degrees(angle))
                    }
                    Circle().strokeBorder(.purple.opacity(0.22)).frame(width: 146, height: 146)
                }.frame(width: 180, height: 162).accessibilityHidden(true)
            }
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 20))
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .padding(24).frame(maxWidth: 980)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var skeleton: some View {
        SkeletonAnimatedPhase { phase in
            let palette = SkeletonPalette.forColorScheme(colorScheme)
            VStack(alignment: .leading, spacing: 18) {
                SkeletonBlock(maxWidth: 110, height: 15, phase: phase, palette: palette)
                SkeletonBlock(maxWidth: 280, height: 50, phase: phase, palette: palette)
                SkeletonBlock(height: 140, phase: phase, palette: palette)
                Spacer()
            }.padding(32)
        }.accessibilityHidden(true)
    }

    /// 单次任务持有冻结的身份。重读失败时保留已显示的报告，WebView 首帧到达后才撤骨架。
    @MainActor private func perform(_ operation: Request) async {
        busy = true; message = nil
        defer { if request == operation { busy = false } }
        do {
            let snapshot: AnnualReportSnapshot?
            switch operation.action {
            case .open:
                snapshot = try await app.annualReports.saved(key)
            case .generate:
                let result = try await app.annualReports.generate(key)
                try Task.checkCancellation()
                snapshot = result.report
                if result.retainedBecause != nil { message = "insights.annual.retained" }
            case .interpret:
                guard let existing = display else { return }
                let language = locale.identifier(.bcp47)
                let client = app.repoAIInsightService
                snapshot = try await app.annualReports.interpret(key, generatedAt: existing.snapshot.generatedAt, locale: language) {
                    try await client.generateAnnualReportInterpretation($0, locale: language)
                }
            }
            guard let snapshot else { return }
            let prepared = try await Task.detached(priority: .userInitiated) {
                let reading = AnnualReportReading(snapshot)
                return (reading, String(decoding: try JSONEncoder().encode(reading), as: UTF8.self))
            }.value
            try Task.checkCancellation()
            guard request == operation else { return }
            display = Display(snapshot: snapshot, reading: prepared.0, json: prepared.1)
        } catch {
            if !Task.isCancelled, request == operation {
                message = operation.action == .interpret ? "insights.annual.aiFallback" : "error.loadFailed"
            }
        }
    }
}
