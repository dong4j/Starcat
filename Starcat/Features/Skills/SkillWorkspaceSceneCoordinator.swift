//
//  SkillWorkspaceSceneCoordinator.swift
//  Starcat
//
//  本机 Skill 工作台的应用级组合点。窗口状态不依赖 GitHub 账号，
//  且必须先检查渠道，再创建模型；App Store 启动和 Scene 求值不能产生本机库副作用。
//

import Foundation
import Observation

/// 保留本机工作台会话，重复打开只复用同一个主窗分面。
@MainActor
@Observable
final class SkillWorkspaceSceneCoordinator {
    static let sceneID = "skill-workspace-v1"
    static let shared = SkillWorkspaceSceneCoordinator()

    private(set) var viewModel: SkillWorkspaceViewModel?
    @ObservationIgnored private let distributionGate: DistributionGate
    @ObservationIgnored private let makeViewModel: () -> SkillWorkspaceViewModel

    /// 注入工厂用于验证拒绝渠道时不会初始化后续的数据库、扫描器或 watcher。
    init(
        distributionGate: DistributionGate = DistributionGate(),
        makeViewModel: @escaping () -> SkillWorkspaceViewModel = { SkillWorkspaceViewModel() }
    ) {
        self.distributionGate = distributionGate
        self.makeViewModel = makeViewModel
    }

    var isAvailable: Bool {
        distributionGate.isAvailable(.skillManagement)
    }

    /// 菜单与后续定位入口共用执行层门控；不能只靠菜单隐藏保证渠道边界。
    func openWindow(using action: (String) -> Void) throws {
        try distributionGate.requireDirect(.skillManagement)
        _ = session()
        action("")
    }

    /// 主窗宿主在渠道门禁通过后取同一模型；本方法不做菜单隐藏，供工作区直接建立分面。
    func workspaceModel() throws -> SkillWorkspaceViewModel {
        try distributionGate.requireDirect(.skillManagement)
        return session()
    }

    func library() throws -> SkillLibraryEnvironment {
        try distributionGate.requireDirect(.skillManagement)
        return try session().environment()
    }

    func openPlacement(_ entryID: UUID, using action: (String) -> Void) throws {
        try distributionGate.requireDirect(.skillManagement)
        _ = session().showPlacement(entryID: entryID)
        action("")
    }

    private func session() -> SkillWorkspaceViewModel {
        if let viewModel { return viewModel }
        let result = makeViewModel()
        viewModel = result
        return result
    }

    /// 再次检查渠道；已打开的导入审核保留原请求，重复入口只激活工作台。
    func openRepositoryImport(_ request: SkillRepositoryImportRequest, using action: (String) -> Void) throws {
        try distributionGate.requireDirect(.skillManagement)
        _ = session()
        if viewModel?.importPresentation == nil { viewModel?.importPresentation = .repository(request) }
        action("")
    }
}
