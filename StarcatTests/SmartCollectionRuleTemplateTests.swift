//
//  SmartCollectionRuleTemplateTests.swift
//  StarcatTests
//

import Testing
@testable import Starcat

@Suite("SmartCollectionRuleTemplate")
struct SmartCollectionRuleTemplateTests {

    @Test("template(for:) 映射内置集合关键字段")
    func builtInTemplates() {
        let using = SmartCollectionRule.template(for: .using)
        #expect(using.status == .using)

        let untagged = SmartCollectionRule.template(for: .noTags)
        if case .untagged = untagged.scope {
            #expect(Bool(true))
        } else {
            Issue.record("noTags template should use untagged scope")
        }

        let active = SmartCollectionRule.template(for: .recentlyActive)
        #expect(active.pushedWithinDays == 30)

        let highValue = SmartCollectionRule.template(for: .highValue)
        #expect(highValue.starsMin == 1_000)
        #expect(highValue.healthScoreMin == 75)
    }

    @Test("编辑器回显模板中的分数上限和否定条件")
    func templateConditions() {
        #expect(SmartCollectionEditorCondition.populated(in: .baseline).isEmpty)
        let review = SmartCollectionRule.template(for: .needsReview)
        #expect(SmartCollectionEditorCondition.populated(in: review) == [.license, .topics, .health])

        var stale = SmartCollectionRule.template(for: .unmaintained)
        #expect(SmartCollectionEditorCondition.populated(in: stale) == [.pushed])
        stale.pushedWithinDays = 500
        SmartCollectionEditorCondition.pushed.remove(from: &stale)
        #expect(stale.pushedWithinDays == nil && stale.pushedOlderThanDays == nil)
    }

    @Test("全部已保存条件可回显，移除后保留基础搜索与排序")
    func editorConditionRoundTrip() {
        var base = SmartCollectionRule.baseline
        base.scope = .language("Swift")
        base.query = "swiftui"
        base.sortRaw = RepoSortOption.starsDesc.rawValue
        base.filterLanguages = ["Swift"]
        base.hideArchived = true
        base.tagMatchModeRaw = SmartCollectionTagMatchMode.all.rawValue

        var saved = base
        saved.selectedTagIDs = ["tools"]
        saved.excludedTagIDs = ["old"]
        saved.starsMin = 0
        saved.starsMax = 1_000
        saved.forksMin = 0
        saved.watchersMax = 100
        saved.pushedWithinDays = 30
        saved.starredOlderThanDays = 7
        saved.updatedWithinDays = 30
        saved.createdOlderThanDays = 90
        saved.releaseWithinDays = 60
        saved.requireDescription = true
        saved.requireHomepage = false
        saved.requireLicense = true
        saved.requireTopics = true
        saved.topicContains = "swiftui"
        saved.requireNote = false
        saved.healthScoreMax = 80
        saved.healthGrades = ["A", "B"]
        saved.maintenanceScoreMin = 0
        saved.popularityScoreMin = 10
        saved.qualityScoreMin = 30
        saved.securityScoreMin = 60
        saved.openSSFScoreMin = 0

        let active = SmartCollectionEditorCondition.populated(in: saved)
        #expect(active == SmartCollectionEditorCondition.allCases)
        for condition in active {
            condition.remove(from: &saved)
            #expect(!SmartCollectionEditorCondition.populated(in: saved).contains(condition))
        }
        #expect(saved == base)
    }
}
