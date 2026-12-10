//
//  LocalAIGatingTests.swift
//  StarcatTests
//
//  本地 AI 免费门控与 selection 语义：
//  - 任务解析到 `.localAI` 时 `requirePro(_:usesLocalOnly:)` 放行；
//  - 远程 provider 的门控行为不变；
//  - 内置 profile 的「已验证 = 有已安装模型」语义能被 selection 解析消费。
//

import Foundation
import Testing
@testable import Starcat

@MainActor
@Suite("LocalAIGating")
struct LocalAIGatingTests {

    /// 每次显式配置服务商，避免依赖宿主的默认服务商或改写共享设置。
    private func withProfiles(
        _ profiles: [AIProviderProfile], _ body: (AppSettings) throws -> Void
    ) throws {
        let suite = "LocalAIGatingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, keychain: InMemoryKeychain())
        settings.aiProviderProfiles = profiles
        try body(settings)
    }

    private func localProfile(models: [AIModelDescriptor], verified: Bool) -> AIProviderProfile {
        var profile = AIProviderProfile(
            id: LocalAIModelCatalog.builtInProfileID,
            provider: .localAI,
            models: models,
            lastTestStatus: verified ? .success(modelCount: models.count) : .notTested)
        profile.isEnabled = true
        return profile
    }

    private func descriptor(name: String, capability: AIModelCapability) -> AIModelDescriptor {
        AIModelDescriptor(
            providerID: LocalAIModelCatalog.builtInProfileID,
            name: name,
            ownedBy: "Starcat Local AI",
            capability: capability,
            isEnabled: true)
    }

    /// EntitlementGateTests 里的 MockProEntitlementProvider 是 private，这里自备同款。
    private func makeGate(isPro: Bool) -> EntitlementGate {
        EntitlementGate(
            entitlementProvider: MockEntitlementProvider(isActive: isPro),
            userIDProvider: { nil })
    }

    private final class MockEntitlementProvider: ProEntitlementProviding {
        private let isActive: Bool
        init(isActive: Bool) { self.isActive = isActive }
        var entitlement: ProEntitlement {
            ProEntitlement(
                isActive: isActive, productID: nil, expirationDate: nil,
                verifiedAt: nil, source: .none)
        }
    }

    // MARK: - requirePro(_:usesLocalOnly:)

    @Test("本地 provider 免费放行")
    func localOnlyBypassesPro() throws {
        let gate = makeGate(isPro: false)
        try gate.requirePro(.aiChat, usesLocalOnly: true)
        try gate.requirePro(.semanticSearch, usesLocalOnly: true)
    }

    @Test("远程 provider 门控行为不变")
    func remoteStillRequiresPro() {
        let gate = makeGate(isPro: false)
        #expect(throws: EntitlementGateError.self) {
            try gate.requirePro(.aiChat, usesLocalOnly: false)
        }
    }

    @Test("Pro 用户不受 usesLocalOnly 影响")
    func proUnchanged() throws {
        let gate = makeGate(isPro: true)
        try gate.requirePro(.aiChat, usesLocalOnly: false)
        try gate.requirePro(.aiChat, usesLocalOnly: true)
    }

    // MARK: - isTaskResolvedToLocalAI

    @Test("对话和向量化均使用本地服务商时才放行 RAG",
          arguments: [false, true], [false, true])
    func resolvedLocalTasks(chatIsLocal: Bool, embeddingIsLocal: Bool) throws {
        let local = localProfile(
            models: [descriptor(name: LocalAIModelCatalog.llm.displayName, capability: .chat)],
            verified: true)
        let remote = AIProviderProfile(id: "remote", provider: .openAICompatible)
        try withProfiles([local, remote]) { settings in
            settings.aiChatTask.providerID = chatIsLocal ? local.id : remote.id
            settings.aiEmbeddingTask.providerID = embeddingIsLocal ? local.id : remote.id
            settings.aiSummaryTask.providerID = remote.id

            #expect(settings.isTaskResolvedToLocalAI(settings.aiChatTask) == chatIsLocal)
            #expect(settings.isChatTaskResolvedToLocalAI == chatIsLocal)
            #expect(settings.isEmbeddingTaskResolvedToLocalAI == embeddingIsLocal)
            #expect(!settings.isSummaryTaskResolvedToLocalAI)
            #expect(settings.isRAGPipelineResolvedToLocalAI == (chatIsLocal && embeddingIsLocal))
        }
    }

    // MARK: - selection 与内置 profile 的兼容

    @Test("本地 profile 已验证且模型齐备时 resolveChatSelection 可用")
    func resolveChatSelectionWithLocalProfile() throws {
        let chatModel = LocalAIModelCatalog.llm
        let local = localProfile(
            models: [descriptor(name: chatModel.displayName, capability: .chat)],
            verified: true)
        try withProfiles([local]) { settings in
            #expect(local.isVerifiedConfiguration)
            let selection = try settings.resolveChatSelection(
                for: chatTask(settings: settings, providerID: local.id, model: chatModel.displayName))
            #expect(selection.modelName == chatModel.displayName)
            #expect(selection.profile.provider == .localAI)
        }
    }

    @Test("本地 profile 未验证（无模型）时 selection 拒绝")
    func unverifiedLocalProfileRejected() throws {
        let chatModel = LocalAIModelCatalog.llm
        let local = localProfile(models: [], verified: false)
        try withProfiles([local]) { settings in
            #expect(!local.isVerifiedConfiguration)
            #expect(throws: AIChatSelectionError.self) {
                _ = try settings.resolveChatSelection(
                    for: chatTask(settings: settings, providerID: local.id, model: chatModel.displayName))
            }
        }
    }

    // MARK: - helpers

    private func chatTask(settings: AppSettings, providerID: String, model: String) -> AIModelTaskConfiguration {
        var config = settings.aiChatTask
        config.providerID = providerID
        config.modelID = model
        config.useCustomModel = false
        return config
    }
}
