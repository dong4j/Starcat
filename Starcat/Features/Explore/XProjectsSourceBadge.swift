//
// The compact X source capsule shares the displayed repository's identity.
//

import SwiftUI

struct XProjectsMark: View {
    let pointSize: CGFloat
    var body: some View {
        Text(verbatim: "𝕏")
            .font(.system(size: pointSize, weight: .semibold))
            .accessibilityHidden(true)
    }
}

/// The popover is independently cancellable and never owns the README's scroll or navigation state.
struct XProjectsSourceBadge: View {
    let context: XProjectsDetailContext
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @State private var isPresented = false
    @State private var attempt = 0
    @State private var state = DisplayState.loading

    private enum DisplayState {
        case loading, sources([XProjectsSource]), failed
    }

    var body: some View {
        Button {
            state = .loading
            isPresented = true
        } label: {
            HStack(spacing: 4) {
                XProjectsMark(pointSize: 12 * interfaceScale.multiplier)
                Text(String(format: String.l10n("xProjects.sources.count"), locale: locale, context.sourceCount))
                    .font(interfaceScale.font(.captionSmall))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .frame(minHeight: 22)
            .background(.secondary.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover(opacity: 0.8, scale: 1)
        .clickablePointer()
        .help("xProjects.sources.title")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            sourceList
                .appLocaleEnvironment()
                .task(id: attempt) { await loadSources(for: attempt) }
        }
        .onChange(of: context) { isPresented = false }
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                XProjectsMark(pointSize: 14 * interfaceScale.multiplier)
                Text("xProjects.sources.title")
                    .font(interfaceScale.font(.panelTitle, weight: .semibold))
                Spacer()
                SheetCloseButton(action: { isPresented = false })
            }
            Divider()
            switch state {
            case .loading:
                ListLoadingSkeleton(rowCount: min(context.sourceCount, 4), rowHeight: 35)
            case .failed:
                Label("error.loadFailed", systemImage: "wifi.exclamationmark")
                    .foregroundStyle(.secondary)
                Button("action.retry") {
                    state = .loading
                    attempt &+= 1
                }
            case .sources(let sources):
                sourceRows(sources)
            }
        }
        .padding(16)
        .frame(width: 332 * interfaceScale.multiplier)
    }

    private func sourceRows(_ sources: [XProjectsSource]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(sources) { source in
                    if let url = source.safeURL {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("@\(source.authorHandle)")
                                    .font(interfaceScale.font(.captionStrong))
                                if let date = LinuxDoTimestampParser().parse(source.publishedAt) {
                                    Text(date.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(locale)))
                                        .font(interfaceScale.font(.captionSmall))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            Link("xProjects.sources.open", destination: url)
                                .lineLimit(1)
                        }
                        .frame(minHeight: 35)
                        if source.id != sources.last?.id { Divider() }
                    }
                }
            }
        }
        .frame(maxHeight: 255 * interfaceScale.multiplier)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// A superseded source list triggers one directory revalidation; the new snapshot
    /// replaces the capsule and clears stale results without remounting the reader.
    private func loadSources(for requestedAttempt: Int) async {
        let store = dependencies.xProjectsStore
        do {
            let sources = try await store.repository.sources(repoID: context.repoID, key: context.key)
            guard !Task.isCancelled, isPresented, requestedAttempt == attempt,
                  store.summary?.metadata.key == context.key else { return }
            state = .sources(sources)
        } catch {
            guard !Task.isCancelled, isPresented, requestedAttempt == attempt else { return }
            state = .failed
            if (error as? XProjectsCacheError) == .revisionChanged, store.summary?.metadata.key == context.key {
                _ = try? await store.refresh(force: true)
            }
        }
    }
}
