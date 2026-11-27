//
//  Gist 提交输入、文件差量和远端结果回读。窗口和 CLI/MCP 共享所有权与业务校验。
//

import CryptoKit
import Foundation

/// 新文件需要名字和正文。编辑请求只能显式增删文件或修改原文件。
struct GistNewFile: Sendable {
    let name: String
    let content: String
}

enum GistFileEdit: Sendable {
    case add(GistNewFile)
    case change(original: String, name: String?, content: String?)
    case remove(original: String)
}

/// GitHub PATCH 以原名作 key，重命名保留 filename，删除必须编码为 null。
struct GistPatch: Encodable, Sendable {
    struct File: Codable, Sendable {
        var filename: String? = nil
        var content: String? = nil
    }
    let description: String?
    let files: [String: File?]?
    let finalNames: Set<String>

    private enum CodingKeys: String, CodingKey {
        case description, files
    }

    init(document: GistDocument, description: String?, edits: [GistFileEdit]) throws {
        var finalNames = Set(document.fileNames)
        var changes: [String: File?] = [:]
        var claimed = Set<String>()
        var additions: [String] = []
        for edit in edits {
            switch edit {
            case .add(let file):
                try Self.validateName(file.name)
                try Self.validateText(file.content)
                guard document.files[file.name] == nil, claimed.insert(file.name).inserted else {
                    throw GistError.duplicateName
                }
                changes[file.name] = File(content: file.content)
                additions.append(file.name)
            case .change(let original, let name, let content):
                guard document.files[original] != nil else { throw GistError.conflict }
                guard claimed.insert(original).inserted else { throw GistError.duplicateName }
                if let name, name != original {
                    try Self.validateName(name)
                    finalNames.remove(original)
                    additions.append(name)
                }
                if let content { try Self.validateText(content) }
                if content != nil || (name != nil && name != original) {
                    changes[original] = File(filename: name == original ? nil : name, content: content)
                }
            case .remove(let original):
                guard document.files[original] != nil else { throw GistError.conflict }
                guard claimed.insert(original).inserted else { throw GistError.duplicateName }
                finalNames.remove(original)
                changes.updateValue(nil, forKey: original)
            }
        }
        let names = Array(finalNames) + additions
        try Self.validateNames(names)
        self.description = description
        self.files = changes.isEmpty ? nil : changes
        self.finalNames = Set(names)
    }

    var isEmpty: Bool { description == nil && files == nil }

    /// 超时后只从远端证实已生效的结果。正文不完整时保留草稿，请用户先核对。
    func matches(_ document: GistDocument) -> Bool {
        guard document.truncated != true, Set(document.fileNames) == finalNames,
              description == nil || (document.description ?? "") == description else { return false }
        return files?.allSatisfy { original, change in
            guard let change, let content = change.content else { return true }
            return document.files[change.filename ?? original]?.completeText == content
        } ?? true
    }

    static func validateNames(_ names: [String]) throws {
        guard !names.isEmpty else { throw GistError.emptyFiles }
        let identities = names.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
        guard Set(identities).count == names.count else { throw GistError.duplicateName }
    }

    static func validateName(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw GistError.invalidName }
    }

    static func validateText(_ content: String) throws {
        guard content.utf8.count <= GistAPI.fileByteLimit else { throw GistError.fileTooLarge }
        guard !content.utf8.contains(0) else { throw GistError.fileUnavailable }
    }
}

extension GistDocument {
    /// GitHub 的 commit sha 描述文件版本。描述的变动也必须让已有草稿识别为冲突。
    var editRevision: String? {
        guard version != nil, truncated != true else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(metadata) else { return nil }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

extension GistService {
    /// 发布只发生一次。POST 没有可靠幂等键，超时后由用户检查「我的」。
    func create(description: String, isPublic: Bool, files: [GistNewFile]) async throws -> GistDocument {
        struct Payload: Encodable, Sendable {
            let description: String
            let `public`: Bool
            let files: [String: GistPatch.File]
        }
        try GistPatch.validateNames(files.map(\.name))
        for file in files {
            try GistPatch.validateName(file.name)
            try GistPatch.validateText(file.content)
        }
        let payload = Payload(description: description, public: isPublic, files: Dictionary(
            uniqueKeysWithValues: files.map { ($0.name, GistPatch.File(content: $0.content)) }
        ))
        return try await mutate { context in
            let document: GistDocument
            do {
                document = try await self.api.create(payload, credential: context.credential)
            } catch let error as GistError where error.hasUncertainWriteResult {
                throw GistError.uncertainCreate
            }
            guard document.owner?.id == context.credential.accountID, document.public == isPublic else {
                throw GistError.uncertainCreate
            }
            do {
                try await self.persistChange(context) { try await context.cache.saveDetail(document, addTo: .mine) }
            } catch GistError.uncertainChange {
                throw GistError.uncertainCreate
            }
            return document.metadata
        }
    }

    /// 读取 GitHub 当前版本判定归属和冲突。写入成功后才投影到当前账号缓存。
    func update(_ id: GistID, version: String, description: String?, edits: [GistFileEdit]) async throws -> GistDocument {
        try await mutate { context in
            let current = try await self.ownedDetail(id, context: context)
            guard let currentVersion = current.editRevision else { throw GistError.incomplete }
            guard currentVersion == version else { throw GistError.conflict }
            let patch = try GistPatch(document: current, description: description, edits: edits)
            if patch.isEmpty { return current.metadata }
            let document: GistDocument
            do {
                document = try await self.api.update(id, payload: patch, credential: context.credential)
            } catch let error as GistError where error.hasUncertainWriteResult {
                guard let reread = try await self.recheck(id, context: context),
                      reread.owner?.id == context.credential.accountID, patch.matches(reread)
                else { throw GistError.uncertainChange }
                return reread.metadata
            }
            guard document.owner?.id == context.credential.accountID else { throw GistError.uncertainChange }
            try await self.persistChange(context) { try await context.cache.saveDetail(document, addTo: .mine) }
            return document.metadata
        }
    }

    func delete(_ id: GistID) async throws {
        try await mutate { context in
            _ = try await self.ownedDetail(id, context: context)
            do {
                try await self.api.delete(id, credential: context.credential)
            } catch let error as GistError where error.hasUncertainWriteResult {
                _ = try await self.recheck(id, context: context)
                throw GistError.uncertainChange
            }
            try await self.persistChange(context) { try await context.cache.delete(id) }
        }
    }

    func starStatus(_ id: GistID) async throws -> Bool {
        try await request { context in
            try await self.requireAccess(context)
            _ = try await self.api.detail(id, credential: context.credential)
            try self.validate(context)
            return try await self.api.isStarred(id, credential: context.credential)
        }
    }

    /// 详情先验证可访问性，随后确认远端关系。失败时保留已知缓存，调用方可单独回读。
    func setStarred(_ starred: Bool, id: GistID) async throws -> Bool {
        try await mutate { context in
            let document = try await self.api.detail(id, credential: context.credential)
            try self.validate(context)
            let before = try await self.api.isStarred(id, credential: context.credential)
            try self.validate(context)
            var confirmed = before
            if before != starred {
                do {
                    try await self.api.setStarred(starred, id: id, credential: context.credential)
                } catch let error as GistError where !error.hasUncertainWriteResult {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // 对不明确的请求只回读，不能自动重发。
                }
                try self.validate(context)
                do { confirmed = try await self.api.isStarred(id, credential: context.credential) }
                catch is CancellationError { throw CancellationError() }
                catch { throw GistError.uncertainChange }
                guard confirmed == starred else { throw GistError.uncertainChange }
            }
            try await self.persistChange(context) {
                try await context.cache.setStarred(confirmed, document: document)
            }
            return confirmed
        }
    }

    private func ownedDetail(_ id: GistID, context: Context) async throws -> GistDocument {
        let document = try await api.detail(id, credential: context.credential)
        try validate(context)
        guard document.owner?.id == context.credential.accountID else { throw GistError.notOwner }
        try await persist(context, notify: false) { try await context.cache.saveDetail(document) }
        return document
    }

    private func recheck(_ id: GistID, context: Context) async throws -> GistDocument? {
        try validate(context)
        do {
            let document = try await api.detail(id, credential: context.credential)
            try await persist(context) { try await context.cache.saveDetail(document) }
            return document
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try validate(context)
            return nil
        }
    }

    private func persistChange(_ context: Context, _ write: () async throws -> Void) async throws {
        do { try await persist(context, write) }
        catch is CancellationError { throw CancellationError() }
        catch GistError.accountChanged { throw GistError.accountChanged }
        catch { throw GistError.uncertainChange }
    }
}

private extension GistError {
    var hasUncertainWriteResult: Bool { self == .network || self == .invalidResponse }
}
