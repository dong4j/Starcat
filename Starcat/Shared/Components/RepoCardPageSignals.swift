import SwiftUI

/// 给已经发布的卡片补查辅助数据。追加页只查新尾部，查询或来源结构重建时重新核对。
private struct RepoCardPageSignalsModifier<Row>: ViewModifier {
    let rows: [Row]
    let revision: String
    let load: @MainActor (ArraySlice<Row>) async -> Void
    @Environment(\.repoCardScrollScope) private var scope
    @State private var completed: Request?

    private struct Request: Equatable {
        let identity: String
        let count: Int
    }

    func body(content: Content) -> some View {
        let request = Request(identity: "\(scope):\(revision)", count: rows.count)
        content.task(id: request) {
            let start = completed?.identity == request.identity ? min(completed?.count ?? 0, rows.count) : 0
            guard start < rows.count else { return }
            await load(rows[start...])
            guard !Task.isCancelled else { return }
            completed = request
        }
    }
}

extension View {
    func repoCardPageSignals<Row>(
        for rows: [Row], revision: String, load: @escaping @MainActor (ArraySlice<Row>) async -> Void
    ) -> some View {
        modifier(RepoCardPageSignalsModifier(rows: rows, revision: revision, load: load))
    }
}

extension AppSettings {
    var repoCardNeedsLocalFiltering: Bool {
        hideArchived || hideForks || starFilter != .all || libraryFilter != .all || !globalFilterLanguages.isEmpty
            || wikiAvailabilityFilter != .unknown || healthAvailabilityFilter != .unknown
            || openSSFAvailabilityFilter != .unknown || skillFilter != .any
    }
}
