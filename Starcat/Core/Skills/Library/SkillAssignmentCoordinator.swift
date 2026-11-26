//
//  SkillAssignmentCoordinator.swift
//  Starcat
//
//  只管理显式批准的自有 symlink，不改变外部目录、Agent 配置或原始导入内容。
//  整个异步操作排队；journal 覆盖链接发布／移除与 SQLite 之间的中断。
//

import Foundation

enum SkillAssignmentCheckpoint: Sendable { case beforeLink, afterLink, beforeMetadata }

/// 写入根取自 Agent 目录表。共同使用同一物理入口的工具需要一起出现在预览中。
actor SkillAssignmentCoordinator {
    nonisolated let store: SkillLibraryStore
    private let operations: SkillOperationCoordinator
    private let imports: SkillImportService
    private let home: URL
    private let environment: [String: String]
    private let detectedPresets: Set<RepoSkillTargetPreset>?
    private let checkpoint: @Sendable (SkillAssignmentCheckpoint) throws -> Void

    init(
        store: SkillLibraryStore, operations: SkillOperationCoordinator? = nil, imports: SkillImportService? = nil,
        distributionGate: DistributionGate = DistributionGate(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        detectedPresets: Set<RepoSkillTargetPreset>? = nil,
        checkpoint: @escaping @Sendable (SkillAssignmentCheckpoint) throws -> Void = { _ in }
    ) throws {
        try distributionGate.requireDirect(.skillManagement)
        self.store = store
        let operations = try operations ?? SkillOperationCoordinator(store: store, distributionGate: distributionGate)
        self.operations = operations
        self.imports = try imports ?? SkillImportService(store: store, operations: operations, distributionGate: distributionGate)
        self.home = home
        self.environment = environment
        self.detectedPresets = detectedPresets
        self.checkpoint = checkpoint
    }

    /// 一个目标可能对应多个配置根；先按实际父目录合并，再展示共同影响。
    func targets(including requestedPreset: RepoSkillTargetPreset? = nil) async throws -> [SkillAssignmentTarget] {
        let snapshot = try await store.snapshot()
        var detected: Set<RepoSkillTargetPreset>
        if let detectedPresets { detected = detectedPresets }
        else { detected = Set(await RepoSkillAgentCatalog.detect(home: home, environment: environment).map(\.preset)) }
        detected.remove(.agents)
        if let requestedPreset { detected.insert(requestedPreset) }
        let approved = Set(detected.map {
            $0.agent.directoryURL(home: home, environment: environment).standardizedFileURL.path
        })
        let previousConsumers = Dictionary(uniqueKeysWithValues: snapshot.roots.map { ($0.configuredPath, $0.agentIDs) })
        let roots = SkillAgentProfile.roots(
            home: home, environment: environment, detectedPresets: detected, previous: snapshot.roots,
            managed: store.paths.managed
        ).filter {
            $0.scope == .global && approved.contains($0.configuredPath)
                && !SkillAgentProfile.isExternalLibrary(URL(fileURLWithPath: $0.configuredPath), home: home, environment: environment)
        }
        return Dictionary(grouping: roots) {
            URL(fileURLWithPath: $0.configuredPath).resolvingSymlinksInPath().standardizedFileURL.path
        }.map { path, roots in
            let consumers = Set(roots.flatMap { $0.agentIDs + (previousConsumers[$0.configuredPath] ?? []) })
            return SkillAssignmentTarget(
                configuredPaths: roots.map(\.configuredPath).sorted(), resolvedParent: path,
                agentIDs: consumers.isEmpty ? [RepoSkillTargetPreset.agents.rawValue] : consumers.sorted()
            )
        }.sorted { $0.id < $1.id }
    }

    /// 初次分配只能选择受支持根；暂停／卸载还可处理原配置已离线的自有旧分配。
    func prepare(
        entryID: UUID, action: SkillAssignmentAction,
        targetID: String? = nil, assignmentID: UUID? = nil, mode: SkillAssignmentMode? = nil,
        requestedPreset: RepoSkillTargetPreset? = nil
    ) async throws -> SkillAssignmentPlan {
        let snapshot = try await store.snapshot()
        guard let entry = snapshot.entries.first(where: { $0.id == entryID }),
              entry.managementKind == .managed else { throw SkillOperationError.ownership }
        let previous: SkillAssignment?
        let target: SkillAssignmentTarget
        if let assignmentID {
            guard let found = snapshot.assignments.first(where: { $0.id == assignmentID && $0.entryID == entryID })
            else { throw SkillOperationError.planChanged }
            previous = found
            target = try await targets(including: requestedPreset).first { $0.id == found.target.id } ?? found.target
        } else {
            guard action == .assign,
                  let found = try await targets(including: requestedPreset).first(where: { $0.id == targetID })
            else { throw SkillOperationError.planChanged }
            target = found
            let path = URL(fileURLWithPath: target.resolvedParent).appendingPathComponent(entry.manifestName).path
            previous = snapshot.assignments.first { $0.targetPath == path && $0.entryID == entryID }
        }
        let restores = action == .resume && previous?.mode == .link && !SkillFilePrimitives.exists(content(entry))
        let fingerprint: SkillDirectoryFingerprint?
        if restores {
            fingerprint = try await store.receipt(for: entryID)?.fingerprint
        } else if action == .assign || action == .resume || action == .materialize {
            fingerprint = try await SkillFilePrimitives.fingerprint(content(entry))
        } else { fingerprint = nil }
        let plan = SkillAssignmentPlan(
            action: action, entry: entry, target: target, previous: previous,
            fingerprint: fingerprint, assignmentID: previous?.id ?? UUID(),
            requestedMode: mode, requestedPreset: requestedPreset, restoresMissingContent: restores ? true : nil,
            affectedLinkTargets: restores ? activeLinkTargets(entry.id, in: snapshot) : nil
        )
        try await validate(plan)
        return plan
    }

    func execute(_ plan: SkillAssignmentPlan) async -> SkillOperationResult {
        _ = await operations.recover()
        _ = await recover()
        return await operations.exclusively { await self.perform(plan) }
    }

    /// 只处理分配 journal，内容事务与分配事务不会把对方的记录误判为损坏。
    func recover() async -> [SkillOperationResult] {
        await operations.exclusively { await self.recoverAll() }
    }

    /// desired state 与现场分开表达；扫描不能偷偷恢复用户或其他工具移除的链接。
    func observations(entryID: UUID) async throws -> [SkillAssignmentObservation] {
        let snapshot = try await store.snapshot()
        return observations(for: snapshot.assignments.filter { $0.entryID == entryID })
    }

    func observations(for assignments: [SkillAssignment]) -> [SkillAssignmentObservation] {
        assignments.map(observation(for:)).sorted { $0.assignment.targetPath < $1.assignment.targetPath }
    }

    func observation(for assignment: SkillAssignment) -> SkillAssignmentObservation {
        let url = URL(fileURLWithPath: assignment.targetPath)
        let state: SkillAssignmentObservedState
        if owns(assignment, at: url) {
            state = if assignment.mode == .copy { .copied }
                else if FileManager.default.fileExists(atPath: url.path) { .linked } else { .missing }
        } else if SkillFilePrimitives.exists(url) { state = .conflict }
        else { state = assignment.desiredState == .paused ? .paused : .missing }
        return SkillAssignmentObservation(assignment: assignment, state: state)
    }

    /// 预览与执行都用同一份现场判断，外部同内容只算满足，所有权仍来自原回执。
    func alreadySatisfied(_ plan: SkillAssignmentPlan) -> Bool { satisfies(plan) }

    private func perform(_ plan: SkillAssignmentPlan) async -> SkillOperationResult {
        var journal = SkillAssignmentJournal(plan: plan)
        var created = false
        do {
            try Task.checkCancellation()
            let records = try await store.operations()
            if let record = records.first(where: { $0.id == plan.id }) {
                return record.result ?? result(plan, .needsRecovery, SkillOperationError.recovery)
            }
            guard !records.contains(where: {
                $0.entryID == plan.entry.id && ["running", "needsRecovery"].contains($0.state)
            }) else { throw SkillOperationError.recovery }
            try await validate(plan)
            let destination = target(plan)
            let restored = try await restoreMissingContent(plan)
            if satisfies(plan) { return result(plan, restored ? .succeeded : .alreadySatisfied) }
            if plan.action == .assign || plan.action == .resume || plan.action == .materialize {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try validatePaths(plan)
                if plan.mode == .copy, let fingerprint = plan.fingerprint {
                    try await SkillFilePrimitives.stageCopy(
                        from: content(plan.entry), expected: fingerprint, paths: copyPaths(plan)
                    )
                } else {
                    let staged = stage(plan)
                    guard !SkillFilePrimitives.exists(staged) else { throw SkillOperationError.ownership }
                    try FileManager.default.createSymbolicLink(atPath: staged.path, withDestinationPath: content(plan.entry).path)
                }
                journal.stagedIdentity = try SkillLinkIdentity.read(stage(plan), directory: plan.mode == .copy)
                journal.assignment = SkillAssignment(
                    id: plan.assignmentID, entryID: plan.entry.id, target: plan.target,
                    targetPath: destination.path, contentPath: content(plan.entry).path,
                    desiredState: .active, linkIdentity: journal.stagedIdentity,
                    copyDigest: plan.mode == .copy ? plan.fingerprint?.digest : nil
                )
            } else if plan.action == .pause, var previous = plan.previous {
                previous.desiredState = .paused
                previous.linkIdentity = nil
                journal.assignment = previous
            }
            // 临时链接在 journal 前创建；写 journal 失败时仅清理本轮确切持有的链接。
            try write(journal)
            created = true
            try await store.save(record(journal, status: "running"))
            try await validate(plan)
            try Task.checkCancellation()
            try checkpoint(.beforeLink)
            try Task.checkCancellation()
            journal.phase = .committing
            try write(journal)
            do {
                try commitPlacement(journal)
            } catch {
                // 不支持交换的卷会把两端留在原处，可以安全撤销本轮暂存，允许用户重试。
                if plan.action == .materialize, owns(plan.previous, at: destination),
                   owns(journal.assignment, at: stage(plan)) {
                    journal.phase = .prepared
                    try write(journal)
                }
                throw error
            }
            try checkpoint(.afterLink)
            try checkpoint(.beforeMetadata)
            try await store.commitAssignment(journal)
            journal.phase = .metadataCommitted
            try write(journal)
            return await finish(journal, status: .succeeded)
        } catch {
            let committed = journal.phase != .prepared
            let status: SkillOperationStatus = if committed { .needsRecovery }
                else if error is CancellationError || Task.isCancelled { .cancelled }
                else if error is SkillOperationError { .conflict } else { .failed }
            if created { return await finish(journal, status: status, error: error, preserve: committed) }
            try? cleanStage(journal)
            return result(plan, status, error)
        }
    }

    private func validate(_ plan: SkillAssignmentPlan) async throws {
        try validatePaths(plan)
        let snapshot = try await store.snapshot()
        let occupying = snapshot.assignments.first { $0.targetPath == target(plan).path }
        guard let entry = snapshot.entries.first(where: { $0.id == plan.entry.id }),
              entry.managementKind == .managed, entry.manifestName == plan.entry.manifestName,
              entry.currentRevisionID == plan.entry.currentRevisionID
        else { throw SkillOperationError.planChanged }
        if occupying != plan.previous {
            guard plan.action == .assign, plan.previous == nil, occupying?.entryID != entry.id, matchesContent(plan)
            else { throw SkillOperationError.ownership }
        }
        if plan.action == .assign || plan.action == .resume || plan.action == .materialize {
            guard let receipt = try await store.receipt(for: entry.id),
                  receipt.revisionID == entry.currentRevisionID, plan.fingerprint != nil else {
                throw SkillOperationError.planChanged
            }
            if plan.restoresMissingContent == true, !SkillFilePrimitives.exists(content(entry)) {
                guard plan.action == .resume, plan.fingerprint == receipt.fingerprint,
                      plan.affectedLinkTargets == activeLinkTargets(entry.id, in: snapshot) else { throw SkillOperationError.planChanged }
            } else if try await SkillFilePrimitives.fingerprint(content(entry)) != plan.fingerprint {
                throw SkillOperationError.planChanged
            }
            if plan.previous == nil {
                guard try await targets(including: plan.requestedPreset).contains(plan.target)
                else { throw SkillOperationError.planChanged }
            }
            let destination = target(plan)
            switch plan.action {
            case .materialize:
                guard plan.previous?.mode == .link, owns(plan.previous, at: destination)
                else { throw SkillOperationError.ownership }
            case .resume:
                guard plan.previous?.mode == .link,
                      !SkillFilePrimitives.exists(destination) || owns(plan.previous, at: destination)
                else { throw SkillOperationError.ownership }
            default:
                if let previous = plan.previous, previous.mode != plan.mode, !owns(previous, at: destination) {
                    throw SkillOperationError.planChanged
                }
                guard !SkillFilePrimitives.exists(destination) || owns(plan.previous, at: destination)
                        || (plan.previous == nil && matchesContent(plan))
                else { throw SkillOperationError.ownership }
            }
        } else {
            guard let previous = plan.previous, plan.action != .pause || previous.mode == .link,
                  !SkillFilePrimitives.exists(target(plan)) || owns(plan.previous, at: target(plan))
            else { throw SkillOperationError.ownership }
        }
    }

    /// 保存的物理父目录不得换成新链接；原有配置根可以是指向此父目录的别名。
    private func validatePaths(_ plan: SkillAssignmentPlan) throws {
        let parent = URL(fileURLWithPath: plan.target.resolvedParent).standardizedFileURL
        let library = store.paths.root.resolvingSymlinksInPath().path
        let canonical = content(plan.entry)
        guard SkillFrontmatter.isValidName(plan.entry.manifestName),
              parent.path == plan.target.resolvedParent, parent.path != "/",
              parent.resolvingSymlinksInPath().path == parent.path,
              !parent.path.hasPrefix(library + "/"), parent.path != library,
              !SkillAgentProfile.isExternalLibrary(parent, home: home, environment: environment),
              canonical.resolvingSymlinksInPath().path == canonical.standardizedFileURL.path,
              !SkillFilePrimitives.isSymbolicLink(canonical),
              !plan.target.configuredPaths.isEmpty,
              plan.target.configuredPaths.allSatisfy({
                  URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path == parent.path
              })
        else { throw SkillOperationError.ownership }
        if let previous = plan.previous {
            guard previous.entryID == plan.entry.id, previous.target.id == plan.target.id,
                  previous.targetPath == target(plan).path, previous.contentPath == canonical.path,
                  previous.id == plan.assignmentID else { throw SkillOperationError.ownership }
        }
        if plan.target.agentIDs.contains(RepoSkillTargetPreset.claudeCode.rawValue),
           ["synced", "anthropic-skills"].contains(plan.entry.manifestName) {
            throw SkillOperationError.planChanged
        }
    }

    private func owns(_ assignment: SkillAssignment?, at url: URL) -> Bool {
        guard let assignment, let identity = assignment.linkIdentity,
              (try? SkillLinkIdentity.read(url, directory: assignment.mode == .copy)) == identity else { return false }
        if let digest = assignment.copyDigest { return (try? SkillFilePrimitives.matches(url, digest: digest)) == true }
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == assignment.contentPath
    }

    private func matchesContent(_ plan: SkillAssignmentPlan) -> Bool {
        guard let fingerprint = plan.fingerprint else { return false }
        let directory = target(plan).resolvingSymlinksInPath().standardizedFileURL
        return (try? SkillFilePrimitives.matchesContent(directory, expected: fingerprint)) == true
    }

    private func satisfies(_ plan: SkillAssignmentPlan) -> Bool {
        switch plan.action {
        case .assign:
            (plan.previous?.desiredState == .active && owns(plan.previous, at: target(plan)))
                || (plan.previous == nil && matchesContent(plan))
        case .resume: plan.previous?.desiredState == .active && owns(plan.previous, at: target(plan))
                && FileManager.default.fileExists(atPath: target(plan).path)
        case .pause: plan.previous?.desiredState == .paused && !SkillFilePrimitives.exists(target(plan))
        case .uninstall, .materialize: false
        }
    }

    /// 本体丢失也能恢复原链接。先找同一回执的独立副本，再取本地原目录或固定提交。
    /// 内容仍用原回执，在受管目录同卷排他发布；预览和刷新都不会下载或修复。
    private func restoreMissingContent(_ plan: SkillAssignmentPlan) async throws -> Bool {
        let destination = content(plan.entry)
        guard plan.restoresMissingContent == true, !SkillFilePrimitives.exists(destination),
              let expected = plan.fingerprint else { return false }
        let snapshot = try await store.snapshot()
        var source: URL?
        for copy in snapshot.assignments where copy.entryID == plan.entry.id && copy.copyDigest == expected.digest {
            let directory = URL(fileURLWithPath: copy.targetPath)
            if owns(copy, at: directory) { source = directory; break }
        }
        var prepared: PreparedSkillImport?
        let stage = SkillStagingPaths(parent: destination.deletingLastPathComponent())
        do {
            if source == nil {
                let commit = snapshot.revisions.first { $0.id == plan.entry.currentRevisionID }?.upstreamCommit
                if snapshot.sources.first(where: { $0.id == plan.entry.sourceID })?.kind == .github, commit == nil {
                    throw SkillOperationError.recovery
                }
                let preview = try await imports.prepareUpdate(entryID: plan.entry.id, commit: commit)
                prepared = preview
                guard preview.plan.fingerprint == expected else { throw SkillOperationError.localChanges }
                source = URL(fileURLWithPath: preview.plan.incomingDirectory)
            }
            guard let source else { throw SkillOperationError.recovery }
            try FileManager.default.createDirectory(at: stage.parent, withIntermediateDirectories: true)
            try await SkillFilePrimitives.stageCopy(from: source, expected: expected, paths: stage)
            defer { try? FileManager.default.removeItem(at: stage.stage) }
            try validatePaths(plan)
            try Task.checkCancellation()
            try SkillFilePrimitives.moveExclusively(stage.payload, to: destination)
            if let prepared { await imports.discard(prepared) }
            return true
        } catch {
            if let prepared { await imports.discard(prepared) }
            throw error
        }
    }

    private func activeLinkTargets(_ entryID: UUID, in snapshot: SkillLibrarySnapshot) -> [SkillAssignmentTarget] {
        snapshot.assignments.filter { $0.entryID == entryID && $0.mode == .link && $0.desiredState == .active }
            .map(\.target).sorted { $0.id < $1.id }
    }

    /// 实体转换交换暂存目录与旧链接；失败时内核保留原入口，成功后旧链接留在暂存区。
    private func commitPlacement(_ journal: SkillAssignmentJournal) throws {
        let plan = journal.plan
        try validatePaths(plan)
        try validateJournal(journal)
        let destination = target(plan)
        if let assignment = journal.assignment, assignment.desiredState == .active {
            if owns(journal.assignment, at: destination) { return }
            guard owns(journal.assignment, at: stage(plan)) else { throw SkillOperationError.ownership }
            if plan.action == .materialize {
                guard owns(plan.previous, at: destination) else { throw SkillOperationError.ownership }
                try SkillFilePrimitives.exchange(stage(plan), with: destination)
            } else {
                try SkillFilePrimitives.moveExclusively(stage(plan), to: destination)
            }
        } else if SkillFilePrimitives.exists(destination) {
            guard owns(plan.previous, at: destination) else { throw SkillOperationError.ownership }
            try FileManager.default.removeItem(at: destination)
        }
    }

    private func recoverAll() async -> [SkillOperationResult] {
        var results: [SkillOperationResult] = []
        do {
            try validateJournalPath(store.paths.assignmentTransactions)
            let folders: [URL]
            do { folders = try FileManager.default.contentsOfDirectory(at: store.paths.assignmentTransactions, includingPropertiesForKeys: nil) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { folders = [] }
            var seen: Set<UUID> = []
            for folder in folders {
                guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
                seen.insert(id)
                do {
                    let file = folder.appendingPathComponent("journal.json")
                    try validateJournalPath(folder)
                    guard !SkillFilePrimitives.isSymbolicLink(file) else { throw SkillOperationError.journal }
                    let handle = try FileHandle(forReadingFrom: file)
                    defer { try? handle.close() }
                    let bytes = try handle.read(upToCount: 8_388_609) ?? Data()
                    guard bytes.count <= 8_388_608 else { throw SkillOperationError.journal }
                    let journal = try JSONDecoder().decode(SkillAssignmentJournal.self, from: bytes)
                    guard journal.formatVersion == 1, journal.plan.id == id else { throw SkillOperationError.journal }
                    try validatePaths(journal.plan)
                    try validateJournal(journal)
                    if journal.phase == .prepared {
                        results.append(await finish(journal, status: .cancelled))
                    } else {
                        try commitPlacement(journal)
                        try await store.commitAssignment(journal)
                        results.append(await finish(journal, status: .succeeded))
                    }
                } catch {
                    results.append(SkillOperationResult(id: id, entryID: nil, status: .needsRecovery, message: error.localizedDescription))
                }
            }
            for record in try await store.operations() where record.kind.hasPrefix("assignment.")
                && ["running", "needsRecovery"].contains(record.state) && !seen.contains(record.id) {
                results.append(SkillOperationResult(
                    id: record.id, entryID: record.entryID, status: .needsRecovery,
                    message: SkillOperationError.journal.localizedDescription
                ))
            }
        } catch {
            results.append(SkillOperationResult(id: UUID(), entryID: nil, status: .needsRecovery, message: error.localizedDescription))
        }
        return results
    }

    private func finish(
        _ journal: SkillAssignmentJournal, status: SkillOperationStatus,
        error: (any Error)? = nil, preserve: Bool = false
    ) async -> SkillOperationResult {
        do {
            let outcome = result(journal.plan, status, error)
            if !preserve { try cleanStage(journal) }
            var record = record(journal, status: status.rawValue)
            record.resultJSON = String(decoding: try JSONEncoder().encode(outcome), as: UTF8.self)
            try await store.save(record)
            if !preserve { try FileManager.default.removeItem(at: journalDirectory(journal.plan)) }
            return outcome
        } catch { return result(journal.plan, .needsRecovery, error) }
    }

    private func cleanStage(_ journal: SkillAssignmentJournal) throws {
        let staged = stage(journal.plan)
        if SkillFilePrimitives.exists(staged) {
            guard owns(journal.assignment, at: staged)
                    || (journal.plan.action == .materialize && owns(journal.plan.previous, at: staged))
            else { throw SkillOperationError.ownership }
            try FileManager.default.removeItem(at: staged)
        }
        if usesCopyStage(journal.plan),
           SkillFilePrimitives.exists(copyPaths(journal.plan).stage) {
            let folder = copyPaths(journal.plan).stage
            guard !SkillFilePrimitives.isSymbolicLink(folder),
                  try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty
            else { throw SkillOperationError.ownership }
            try FileManager.default.removeItem(at: folder)
        }
    }

    private func write(_ journal: SkillAssignmentJournal) throws {
        let directory = journalDirectory(journal.plan)
        try validateJournalPath(store.paths.assignmentTransactions)
        try validateJournalPath(directory)
        let file = directory.appendingPathComponent("journal.json")
        guard !SkillFilePrimitives.isSymbolicLink(file) else { throw SkillOperationError.journal }
        let bytes = try JSONEncoder().encode(journal)
        guard bytes.count <= 8_388_608 else { throw SkillOperationError.journal }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }

    private func validateJournalPath(_ path: URL) throws {
        guard path.resolvingSymlinksInPath().path.hasPrefix(store.paths.root.resolvingSymlinksInPath().path + "/"),
              !SkillFilePrimitives.isSymbolicLink(path) else { throw SkillOperationError.journal }
    }

    /// 恢复记录中的新回执必须仍描述计划的同一条链接，不能只相信文件夹名和 operationID。
    private func validateJournal(_ journal: SkillAssignmentJournal) throws {
        let plan = journal.plan
        switch plan.action {
        case .assign, .resume, .materialize:
            guard let assignment = journal.assignment,
                  assignment.id == plan.assignmentID, assignment.entryID == plan.entry.id,
                  assignment.target == plan.target, assignment.targetPath == target(plan).path,
                  assignment.contentPath == content(plan.entry).path, assignment.desiredState == .active,
                  assignment.linkIdentity != nil, assignment.linkIdentity == journal.stagedIdentity,
                  assignment.mode == plan.mode,
                  assignment.copyDigest == (plan.mode == .copy ? plan.fingerprint?.digest : nil)
            else { throw SkillOperationError.journal }
        case .pause:
            guard var expected = plan.previous else { throw SkillOperationError.journal }
            expected.desiredState = .paused
            expected.linkIdentity = nil
            guard journal.assignment == expected else { throw SkillOperationError.journal }
        case .uninstall:
            guard plan.previous != nil, journal.assignment == nil else { throw SkillOperationError.journal }
        }
    }

    private func content(_ entry: SkillLibraryEntry) -> URL {
        store.paths.root.resolvingSymlinksInPath().appendingPathComponent("managed")
            .appendingPathComponent(entry.id.uuidString).appendingPathComponent("content")
            .appendingPathComponent(entry.manifestName)
    }
    private func target(_ plan: SkillAssignmentPlan) -> URL {
        URL(fileURLWithPath: plan.target.resolvedParent).appendingPathComponent(plan.entry.manifestName)
    }
    private func stage(_ plan: SkillAssignmentPlan) -> URL {
        usesCopyStage(plan) ? copyPaths(plan).payload
            : URL(fileURLWithPath: plan.target.resolvedParent).appendingPathComponent(".starcat-link-\(plan.id.uuidString)")
    }
    private func usesCopyStage(_ plan: SkillAssignmentPlan) -> Bool {
        plan.mode == .copy && (plan.action == .assign || plan.action == .materialize)
    }
    private func copyPaths(_ plan: SkillAssignmentPlan) -> SkillStagingPaths {
        SkillStagingPaths(parent: URL(fileURLWithPath: plan.target.resolvedParent), operationID: plan.id)
    }
    private func journalDirectory(_ plan: SkillAssignmentPlan) -> URL {
        store.paths.assignmentTransactions.appendingPathComponent(plan.id.uuidString)
    }
    private func record(_ journal: SkillAssignmentJournal, status: String) -> SkillOperationRecord {
        SkillOperationRecord(
            id: journal.plan.id, entryID: journal.plan.entry.id,
            kind: "assignment.\(journal.plan.action.rawValue)", state: status,
            journalPath: journalDirectory(journal.plan).appendingPathComponent("journal.json").path
        )
    }
    private func result(
        _ plan: SkillAssignmentPlan, _ status: SkillOperationStatus, _ error: (any Error)? = nil
    ) -> SkillOperationResult {
        SkillOperationResult(id: plan.id, entryID: plan.entry.id, status: status, message: error?.localizedDescription)
    }
}
