//
//  Gist 的公共目录和传输适配。只向显式指定、经 GitHub 验证可访问的对象返回实际资料。
//

import Foundation
import MCP

extension StarcatMCPPublicCatalog {
    static let gistSpecs: [StarcatMCPPublicSpec] = [
        .init(name: "list_gists", summary: "List or search public Gists in the active account's local cache. Returns only IDs and timestamps. Never refreshes.",
              properties: tagGraphPaging.merging(["collection": string(["mine", "starred"]), "query": gistText(4_096)]) { _, new in new }),
        .init(name: "get_gist", summary: "Read an accessible Gist by ID or GitHub Gist URL. Request an exact file name to include its complete text.",
              properties: ["gist_id": string(), "file": string()], required: ["gist_id"], network: "github"),
        .init(name: "refresh_gists", summary: "Explicitly refresh one Gist collection in a cancellable App task. Returns refresh state without account content.",
              properties: ["collection": string(["mine", "starred"])], required: ["collection"], permission: "write", network: "github", task: true),
        .init(name: "create_gist", summary: "Create a Gist using input files. Secret is the default. Check the account collection before retrying an uncertain creation.",
              properties: ["description": gistText(16_384), "public": .object(["type": .string("boolean"), "default": .bool(false)]),
                           "files": gistFiles(edits: false)],
              required: ["files"], permission: "write", network: "github"),
        .init(name: "update_gist", summary: "Update an owned Gist using the revision returned by get_gist and explicit file changes.",
              properties: ["gist_id": string(), "revision": string(), "description": gistText(16_384), "files": gistFiles(edits: true)],
              required: ["gist_id", "revision"], permission: "write", network: "github"),
        .init(name: "delete_gist", summary: "Permanently delete an owned Gist on GitHub and clear its local cache after confirmation.",
              properties: ["gist_id": string()], required: ["gist_id"], permission: "write", network: "github"),
        .init(name: "get_gist_star", summary: "Check the active account's Star relationship for an explicitly accessible Gist.",
              properties: ["gist_id": string()], required: ["gist_id"], network: "github"),
        .init(name: "set_gist_star", summary: "Set and recheck the active account's Star relationship on an accessible Gist.",
              properties: ["gist_id": string(), "starred": boolean], required: ["gist_id", "starred"], permission: "write", network: "github")
    ]

    private static func gistText(_ bound: Int) -> Value {
        .object(["type": .string("string"), "maxLength": .int(bound)])
    }

    private static func gistFiles(edits: Bool) -> Value {
        var fields = ["name": string(), "content": gistText(GistAPI.fileByteLimit)]
        if edits {
            fields["action"] = string(["add", "change", "remove"])
            fields["original_name"] = string()
        }
        return .object([
            "type": .string("array"), "minItems": .int(1), "maxItems": .int(300),
            "items": .object([
                "type": .string("object"), "properties": .object(fields), "additionalProperties": .bool(false),
                "required": .array((edits ? ["action"] : ["name", "content"]).map(Value.string))
            ])
        ])
    }
}

/// CLI 与 MCP 经过同一个工具处理器；所有 GitHub 操作交给 GUI 同用的 GistService。
@MainActor
struct StarcatMCPGistOperations {
    let service: GistService
    let settings: AppSettings
    let tasks: StarcatMCPTaskStore

    func call(_ spec: StarcatMCPPublicSpec, arguments: [String: Value]) async throws -> Value {
        if spec.permission == "write" { try StarcatMCPAccess.requireWrite(settings) }
        do {
            switch spec.name {
            case "list_gists":
                return try await list(arguments)
            case "refresh_gists":
                let collection = collection(arguments)
                return try tasks.start(kind: "refresh_gists") {
                    do {
                        try StarcatMCPAccess.requireWrite(settings)
                        try await service.refresh(collection)
                        return .object(["collection": .string(collection.rawValue), "complete": .bool(true)])
                    } catch let error as GistError {
                        throw Self.publicError(error)
                    }
                }
            case "get_gist":
                return try await detail(arguments)
            case "create_gist":
                let files = try fileObjects(arguments).enumerated().map { index, file in
                    try Self.newFile(file, at: index)
                }
                let result = try await service.create(description: arguments["description"]?.stringValue ?? "",
                                                      isPublic: arguments["public"]?.boolValue ?? false, files: files)
                return .object(["id": .string(result.id), "public": .bool(result.public)])
            case "update_gist":
                let id = try identifier(arguments)
                guard let revision = arguments["revision"]?.stringValue else {
                    throw Self.invalid("arguments.revision: required")
                }
                let changes = try fileObjects(arguments).enumerated().map { try Self.edit($0.element, at: $0.offset) }
                _ = try await service.update(id, version: revision, description: arguments["description"]?.stringValue,
                                             edits: changes)
                return .object(["id": .string(id.value), "updated": .bool(true)])
            case "delete_gist":
                let id = try identifier(arguments)
                try await service.delete(id)
                return .object(["id": .string(id.value), "deleted": .bool(true)])
            case "get_gist_star":
                let id = try identifier(arguments)
                return .object(["id": .string(id.value), "starred": .bool(try await service.starStatus(id))])
            case "set_gist_star":
                let id = try identifier(arguments)
                guard let starred = arguments["starred"]?.boolValue else {
                    throw Self.invalid("arguments.starred: required")
                }
                let result = try await service.setStarred(starred, id: id)
                return .object(["id": .string(id.value), "starred": .bool(result)])
            default:
                throw StarcatMCPError.unsupported("Unknown Gist tool.")
            }
        } catch let error as GistError {
            throw Self.publicError(error)
        }
    }

    private func list(_ arguments: [String: Value]) async throws -> Value {
        let limit = arguments["limit"]?.intValue ?? 20
        let offset = arguments["offset"]?.intValue ?? 0
        let page = try await service.cachedPage(collection(arguments), query: arguments["query"]?.stringValue ?? "",
                                                offset: offset, limit: limit, publicOnly: true)
        return .object([
            "items": .array(page.items.map { .object(["id": .string($0.id), "updated_at": .string($0.updatedAt)]) }),
            "cache_hit": .bool(page.cacheHit),
            "complete": .bool(page.isComplete), "total": page.total.map(Value.int) ?? .null,
            "limit": .int(limit), "offset": .int(offset), "has_more": .bool(page.hasMore),
            "next_offset": page.hasMore ? .int(offset + page.items.count) : .null
        ])
    }

    private func detail(_ arguments: [String: Value]) async throws -> Value {
        let id = try identifier(arguments)
        let document = try await service.detail(id)
        var output: [String: Value] = [
            "id": .string(id.value), "url": .string(id.url.absoluteString),
            "description": document.description.map(Value.string) ?? .null,
            "public": .bool(document.public), "updated_at": .string(document.updatedAt),
            "owned": .bool(service.owns(document)),
            "file_list_complete": .bool(document.truncated != true),
            "revision": document.editRevision.map(Value.string) ?? .null,
            "files": .array(document.fileNames.map { name in
                let file = document.files[name]
                return .object(["name": .string(name), "language": file?.language.map(Value.string) ?? .null,
                                "size": file?.size.map(Value.int) ?? .null, "truncated": .bool(file?.truncated == true)])
            })
        ]
        if let name = arguments["file"]?.stringValue {
            let text = try await service.file(name, in: document)
            output["file"] = .object(["name": .string(name), "content": .string(text), "complete": .bool(true)])
        }
        return .object(output)
    }

    private func collection(_ arguments: [String: Value]) -> GistCollection {
        arguments["collection"]?.stringValue.flatMap(GistCollection.init(rawValue:)) ?? .mine
    }

    private func identifier(_ arguments: [String: Value]) throws -> GistID {
        try GistID(arguments["gist_id"]?.stringValue ?? "")
    }

    private func fileObjects(_ arguments: [String: Value]) throws -> [[String: Value]] {
        try (arguments["files"]?.arrayValue ?? []).enumerated().map { index, value in
            guard let file = value.objectValue else { throw Self.invalid("arguments.files[\(index)]: must be an object") }
            return file
        }
    }

    private static func newFile(_ file: [String: Value], at index: Int) throws -> GistNewFile {
        guard let name = file["name"]?.stringValue, let content = file["content"]?.stringValue else {
            throw invalid("arguments.files[\(index)]: name and content are required")
        }
        return GistNewFile(name: name, content: content)
    }

    /// 模式间互斥规则不能依赖客户端 JSON Schema 的条件关键字，执行器再次核对字段。
    private static func edit(_ file: [String: Value], at index: Int) throws -> GistFileEdit {
        let original = file["original_name"]?.stringValue
        let name = file["name"]?.stringValue
        let content = file["content"]?.stringValue
        switch file["action"]?.stringValue {
        case "add" where original == nil: return .add(try newFile(file, at: index))
        case "change" where original != nil && (name != nil || content != nil):
            if let original { return .change(original: original, name: name, content: content) }
        case "remove" where name == nil && content == nil:
            if let original { return .remove(original: original) }
        default: break
        }
        throw invalid("arguments.files[\(index)]: invalid fields for the selected action")
    }

    private static func invalid(_ message: String) -> StarcatPublicCapabilityError {
        StarcatPublicCapabilityError(code: "INVALID_ARGUMENTS", message: message)
    }

    /// 只返回恢复提示与机器可识别的错误码；从不回显 ID、文件名或 GitHub 响应。
    private static func publicError(_ error: GistError) -> StarcatPublicCapabilityError {
        let pair: (String, String)
        switch error {
        case .invalidID: pair = ("INVALID_ARGUMENTS", "arguments.gist_id: enter a Gist ID or a GitHub Gist URL")
        case .invalidName, .duplicateName, .emptyFiles:
            pair = ("INVALID_ARGUMENTS", "arguments.files: use unique non-empty file names and retain a file")
        case .notSignedIn: pair = ("AUTH_REQUIRED", "Sign in to GitHub in Starcat.")
        case .expired: pair = ("GITHUB_AUTH_EXPIRED", "Renew the current GitHub credential in Starcat.")
        case .missingScope, .forbidden: pair = ("GIST_PERMISSION_REQUIRED", "Review Gist permissions for the current account in Starcat.")
        case .accountChanged: pair = ("SESSION_CHANGING", "The active GitHub account is changing.")
        case .notOwner: pair = ("GIST_NOT_OWNED", "The current account does not own this Gist.")
        case .unavailable: pair = ("NOT_FOUND", "The current account cannot read this Gist.")
        case .busy: pair = ("GIST_BUSY", "A Gist operation is in progress.")
        case .rateLimited: pair = ("RATE_LIMITED", "GitHub is limiting requests. Wait before retrying.")
        case .conflict: pair = ("GIST_VERSION_CHANGED", "Read the latest revision before editing.")
        case .incomplete, .fileUnavailable, .fileTooLarge:
            pair = ("GIST_CONTENT_UNAVAILABLE", "Open the Gist on GitHub to inspect content that Starcat could not read in full.")
        case .uncertainCreate:
            pair = ("GIST_RESULT_UNCERTAIN", "Check My Gists on GitHub before retrying creation.")
        case .uncertainChange:
            pair = ("GIST_RESULT_UNCERTAIN", "Read the Gist or Star state on GitHub before retrying.")
        case .invalidResponse, .network, .localStorage, .rejected:
            pair = ("GIST_OPERATION_FAILED", "Starcat could not complete the Gist operation.")
        }
        return StarcatPublicCapabilityError(code: pair.0, message: pair.1)
    }
}
