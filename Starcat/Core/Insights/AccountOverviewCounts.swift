import GRDB

/// 账号概览的本地统计。一份结果来自同一个 SQLite 读取快照。
struct AccountOverviewCounts: Equatable, Sendable {
    let starred: Int
    let knowledgeRepositories: Int
    let notedRepositories: Int
    let customTags: Int

    /// 订阅范围只覆盖当前打开的库。调用方在账号库作用域变更后建立新订阅。
    static func updates(in database: any DatabaseManaging) -> AsyncValueObservation<Self> {
        ValueObservation.tracking { try fetch(in: $0) }
            .removeDuplicates()
            .values(in: database.writer, bufferingPolicy: .bufferingNewest(1))
    }

    /// 复用仓库计数及非空笔记判定。预设标签和只有阅读状态的笔记记录不计入。
    static func fetch(in db: Database) throws -> Self {
        try Self(
            starred: GRDBRepoRepository.starredCount(in: db),
            knowledgeRepositories: GRDBRepoRepository.knowledgeCount(in: db),
            notedRepositories: Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM repo_notes n WHERE \(KnowledgeActivity.nonemptyNoteSQL)
                """) ?? 0,
            customTags: Tag.filter(Column("is_preset") == false).fetchCount(db)
        )
    }
}
