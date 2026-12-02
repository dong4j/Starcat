//
//  MainWindowWorkspaceDraftFile.swift
//  Starcat
//
//  工作区关闭时保存 Composer 草稿，生命周期与账号数据库目录一致。
//

import Foundation

/// 草稿存于账号目录下的私有子目录。它只记录未提交输入，不参与数据库迁移或同步。
enum MainWindowWorkspaceDraftFile: String {
    case rag
    case agent

    /// 构造时使用当前数据库的真实路径；持有者在换库前捕获旧账号路径。
    func url(databasePath: String?) -> URL? {
        guard let databasePath else { return nil }
        return URL(fileURLWithPath: databasePath)
            .deletingLastPathComponent()
            .appendingPathComponent("workspace-drafts", isDirectory: true)
            .appendingPathComponent("\(rawValue).json", isDirectory: false)
    }

    /// 只把冻结的文件路径交给后台；实际应用由主线程按账号／会话身份校验。
    static func readRAGDrafts(from file: URL) async -> RAGComposerDraftStore? {
        await Task.detached(priority: .userInitiated) { load(RAGComposerDraftStore.self, from: file) }.value
    }

    static func load<Snapshot: Decodable>(_ type: Snapshot.Type, from file: URL?) -> Snapshot? {
        guard let file else { return nil }
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            AppLog.ai.error("Could not load workspace draft: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    /// 原位替换完整快照。原文件读写失败时不会由部分 JSON 覆盖。
    static func save<Snapshot: Encodable>(_ snapshot: Snapshot, to file: URL?) {
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        } catch {
            AppLog.ai.error("Could not save workspace draft: \(error.localizedDescription, privacy: .private)")
        }
    }
}
