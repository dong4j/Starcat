//
//  SkillRepositoryDeployment.swift
//  Starcat
//
//  仓库面板和外部调用使用同一套本机库分配事务。固定提交只需入库一次，
//  磁盘上已有相同内容时可计入覆盖，写操作仍以自有回执为准。
//

import Foundation

/// 路径只是上次扫描的候选。执行安装时需要重新验证固定提交的全部文件。
struct SkillRepositoryLocalCopy: Sendable {
    let library: String
    let directory: URL
}

/// 只绑定已知 Agent 预设。自选目录继续使用已有的授权导出流程。
struct SkillRepositoryDeployment: Sendable {
    let store: SkillLibraryStore
    let imports: SkillImportService
    let assignments: SkillAssignmentCoordinator
    var scanner: LocalSkillScanner? = nil
    var externalRoots: [SkillLibraryRoot] = []

    func externalCopies(for skills: [RepoSkill], installer: RepoSkillInstaller) async -> [String: [SkillRepositoryLocalCopy]] {
        guard let scanner, !skills.isEmpty else { return [:] }
        let report = await scanner.scan(.init(generationID: UUID(), roots: externalRoots))
        let byName = Dictionary(grouping: skills, by: \.name)
        var matches: [String: [SkillRepositoryLocalCopy]] = [:]
        for result in report.results {
            guard let library = SkillAgentProfile.managerName(at: result.root) else { continue }
            for candidate in result.candidates where candidate.state == .present {
                guard let name = candidate.metadata?.name else { continue }
                let directory = URL(fileURLWithPath: candidate.resolvedPath)
                for skill in byName[name, default: []] {
                    if (try? await installer.matchesSource(skill, directory: directory)) == true {
                        matches[skill.id, default: []].append(.init(library: library, directory: directory))
                    }
                }
            }
        }
        return matches
    }

    /// 同一仓库其它文件变化会产生新提交。只有同一来源的整个 Skill 树吻合时才复用旧版本。
    func entries(
        for repo: Repo, skills: [RepoSkill], snapshot: SkillLibrarySnapshot, installer: RepoSkillInstaller
    ) async -> [String: UUID] {
        let locator = "\(repo.owner)/\(repo.name)".lowercased()
        let sources = Dictionary(uniqueKeysWithValues: snapshot.sources.filter {
            $0.kind == .github && $0.canonicalLocator == locator
        }.map { ($0.id, $0.subdirectory) })
        let revisions = Dictionary(uniqueKeysWithValues: snapshot.revisions.map { ($0.id, $0) })
        let byDirectory = Dictionary(grouping: snapshot.entries.filter { $0.managementKind == .managed }) {
            $0.sourceID.flatMap { sources[$0] }
        }
        var matches: [String: UUID] = [:]
        for skill in skills where skill.installationIssue == nil {
            let directory = skill.directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let candidates = (byDirectory[directory] ?? []).filter { $0.manifestName == skill.name }
            if let exact = candidates.first(where: {
                $0.currentRevisionID.flatMap { revisions[$0]?.upstreamCommit } == skill.commitSHA
            }) {
                matches[skill.id] = exact.id
                continue
            }
            for entry in candidates {
                let content = store.paths.entryDirectory(entry.id).appendingPathComponent("content").appendingPathComponent(skill.name)
                if (try? await installer.matchesSource(skill, directory: content)) == true {
                    matches[skill.id] = entry.id
                    break
                }
            }
        }
        return matches
    }

    /// 预检和回读核对实际目录。匹配内容证明覆盖，卸载资格由单独回执确定。
    func check(
        _ skill: RepoSkill, destination: RepoSkillDestination, installer: RepoSkillInstaller,
        assignment: SkillAssignment? = nil
    ) async throws -> (state: RepoSkillInstaller.Existing, owned: SkillAssignment?) {
        let existing = try await installer.existing(skill, destination: destination)
        guard existing == .matched, let assignment else { return (existing, nil) }
        let observation = await assignments.observation(for: assignment)
        return (existing, observation.state == .linked || observation.state == .copied ? assignment : nil)
    }

    /// 复用固定 Git 快照，先核对预设，再执行单目标事务。入库成功与目标失败可独立重试。
    func install(
        _ request: SkillRepositoryImportRequest, destination: RepoSkillDestination, mode: SkillAssignmentMode,
        installer: RepoSkillInstaller, localCopies: [SkillRepositoryLocalCopy]? = nil
    ) async throws -> (entryID: UUID?, result: SkillOperationResult) {
        let target = try await target(for: destination)
        switch try await check(request.skill, destination: destination, installer: installer).state {
        case .installed, .matched:
            return (nil, SkillOperationResult(id: UUID(), entryID: nil, status: .alreadySatisfied, message: nil))
        case .conflict: throw RepoSkillError.conflict
        case .missing: break
        }
        let entryID = try await ensureEntry(request, installer: installer, localCopies: localCopies)
        let plan = try await assignments.prepare(
            entryID: entryID, action: .assign, targetID: target.id, mode: mode, requestedPreset: destination.preset
        )
        return (entryID, await assignments.execute(plan))
    }

    func target(for destination: RepoSkillDestination) async throws -> SkillAssignmentTarget {
        guard let preset = destination.preset,
              let target = try await assignments.targets(including: preset).first(where: {
                  $0.id == destination.id && $0.configuredPaths.contains(destination.url.standardizedFileURL.path)
              })
        else { throw SkillOperationError.ownership }
        return target
    }

    func uninstall(_ assignment: SkillAssignment) async throws -> SkillOperationResult {
        let plan = try await assignments.prepare(entryID: assignment.entryID, action: .uninstall, assignmentID: assignment.id)
        return await assignments.execute(plan)
    }

    private func ensureEntry(
        _ request: SkillRepositoryImportRequest, installer: RepoSkillInstaller, localCopies: [SkillRepositoryLocalCopy]?
    ) async throws -> UUID {
        let snapshot = try await store.snapshot()
        if let entryID = await entries(
            for: request.repo, skills: [request.skill], snapshot: snapshot, installer: installer
        )[request.skill.id] {
            guard try await hasLibraryBaseline(entryID, name: request.skill.name) else { throw SkillOperationError.localChanges }
            return entryID
        }
        let copies: [SkillRepositoryLocalCopy]
        if let localCopies { copies = localCopies }
        else { copies = await externalCopies(for: [request.skill], installer: installer)[request.skill.id] ?? [] }
        let prepared = try await imports.prepareRepositorySkill(
            request, allowsDistinctVersions: true, localCandidates: copies.map(\.directory), verifier: installer
        )
        let result = await imports.execute(prepared)
        guard result.isSuccess, let entryID = result.entryID,
              try await hasLibraryBaseline(entryID, name: request.skill.name)
        else { throw SkillOperationError.localChanges }
        return entryID
    }

    func hasLibraryBaseline(_ entryID: UUID, name: String) async throws -> Bool {
        guard let receipt = try await store.receipt(for: entryID) else { return false }
        let directory = store.paths.entryDirectory(entryID).appendingPathComponent("content")
            .appendingPathComponent(name, isDirectory: true)
        return try await SkillFilePrimitives.fingerprint(directory) == receipt.fingerprint
    }
}
