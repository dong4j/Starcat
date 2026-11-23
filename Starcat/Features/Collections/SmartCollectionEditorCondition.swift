//
//  SmartCollectionEditorCondition.swift
//  Starcat
//
//  将编辑器中的附加条件映射到现有 SmartCollectionRule 字段。
//

/// 一行可包含同一指标的两个边界。读回、编辑与移除共用同一份字段映射，以免草稿留下隐藏条件。
enum SmartCollectionEditorCondition: CaseIterable, Identifiable {
    case includeTags, excludeTags
    case stars, forks, watchers
    case pushed, starred, updated, created, release
    case description, homepage, license, topics, topicKeyword, note
    case health, healthGrades, maintenance, popularity, quality, security, openSSF

    enum Group: CaseIterable {
        case tags, popularity, time, content, health

        var titleKey: String {
            switch self {
            case .tags: "smartCollections.editor.section.tags"
            case .popularity: "smartCollections.editor.section.popularity"
            case .time: "smartCollections.editor.compact.time"
            case .content: "smartCollections.editor.section.content"
            case .health: "smartCollections.editor.compact.healthAndQuality"
            }
        }
    }

    enum Field {
        case selection(WritableKeyPath<SmartCollectionRule, [String]>)
        case range(minimum: NumberPath, maximum: NumberPath, limit: Int)
        case time(within: NumberPath, olderThan: NumberPath? = nil)
        case presence(WritableKeyPath<SmartCollectionRule, Bool?>)
        case text(WritableKeyPath<SmartCollectionRule, String?>)
        case minimum(NumberPath, limit: Int)
    }

    typealias NumberPath = WritableKeyPath<SmartCollectionRule, Int?>

    struct Definition {
        let group: Group
        let titleKey: String
        let field: Field
        var requiresPro = false
    }

    var id: Self { self }

    var definition: Definition {
        switch self {
        case .includeTags:
            Definition(group: .tags, titleKey: "smartCollections.editor.tags.include", field: .selection(\.selectedTagIDs))
        case .excludeTags:
            Definition(group: .tags, titleKey: "smartCollections.editor.tags.exclude", field: .selection(\.excludedTagIDs))
        case .stars:
            Definition(group: .popularity, titleKey: "smartCollections.editor.compact.stars",
                       field: .range(minimum: \.starsMin, maximum: \.starsMax, limit: 1_000_000))
        case .forks:
            Definition(group: .popularity, titleKey: "smartCollections.editor.compact.forks",
                       field: .range(minimum: \.forksMin, maximum: \.forksMax, limit: 1_000_000))
        case .watchers:
            Definition(group: .popularity, titleKey: "smartCollections.editor.compact.watchers",
                       field: .range(minimum: \.watchersMin, maximum: \.watchersMax, limit: 1_000_000))
        case .pushed:
            Definition(group: .time, titleKey: "smartCollections.editor.compact.pushed",
                       field: .time(within: \.pushedWithinDays, olderThan: \.pushedOlderThanDays))
        case .starred:
            Definition(group: .time, titleKey: "smartCollections.editor.compact.starred",
                       field: .time(within: \.starredWithinDays, olderThan: \.starredOlderThanDays))
        case .updated:
            Definition(group: .time, titleKey: "smartCollections.editor.compact.updated",
                       field: .time(within: \.updatedWithinDays, olderThan: \.updatedOlderThanDays))
        case .created:
            Definition(group: .time, titleKey: "smartCollections.editor.compact.created",
                       field: .time(within: \.createdWithinDays, olderThan: \.createdOlderThanDays))
        case .release:
            Definition(group: .time, titleKey: "smartCollections.editor.compact.release",
                       field: .time(within: \.releaseWithinDays))
        case .description:
            Definition(group: .content, titleKey: "smartCollections.editor.description", field: .presence(\.requireDescription))
        case .homepage:
            Definition(group: .content, titleKey: "smartCollections.editor.homepage", field: .presence(\.requireHomepage))
        case .license:
            Definition(group: .content, titleKey: "smartCollections.editor.license", field: .presence(\.requireLicense))
        case .topics:
            Definition(group: .content, titleKey: "smartCollections.editor.compact.hasTopics", field: .presence(\.requireTopics))
        case .topicKeyword:
            Definition(group: .content, titleKey: "smartCollections.editor.compact.topicKeyword", field: .text(\.topicContains))
        case .note:
            Definition(group: .content, titleKey: "smartCollections.editor.note", field: .presence(\.requireNote))
        case .health:
            Definition(group: .health, titleKey: "smartCollections.editor.compact.healthScore",
                       field: .range(minimum: \.healthScoreMin, maximum: \.healthScoreMax, limit: 100), requiresPro: true)
        case .healthGrades:
            Definition(group: .health, titleKey: "smartCollections.editor.healthGrades", field: .selection(\.healthGrades), requiresPro: true)
        case .maintenance:
            Definition(group: .health, titleKey: "smartCollections.editor.maintenanceMin", field: .minimum(\.maintenanceScoreMin, limit: 100), requiresPro: true)
        case .popularity:
            Definition(group: .health, titleKey: "smartCollections.editor.popularityHealthMin", field: .minimum(\.popularityScoreMin, limit: 100), requiresPro: true)
        case .quality:
            Definition(group: .health, titleKey: "smartCollections.editor.qualityMin", field: .minimum(\.qualityScoreMin, limit: 100), requiresPro: true)
        case .security:
            Definition(group: .health, titleKey: "smartCollections.editor.securityMin", field: .minimum(\.securityScoreMin, limit: 100), requiresPro: true)
        case .openSSF:
            Definition(group: .health, titleKey: "smartCollections.editor.openSSFMin", field: .minimum(\.openSSFScoreMin, limit: 10))
        }
    }

    static func populated(in rule: SmartCollectionRule) -> [Self] {
        allCases.filter { $0.hasValue(in: rule) }
    }

    /// `false` 和 `0` 都是有效条件，只有空集合或 nil 表示未设置。
    private func hasValue(in rule: SmartCollectionRule) -> Bool {
        switch definition.field {
        case .selection(let path):
            !rule[keyPath: path].isEmpty
        case .range(let minimum, let maximum, _):
            rule[keyPath: minimum] != nil || rule[keyPath: maximum] != nil
        case .time(let within, let olderThan):
            rule[keyPath: within] != nil || olderThan.flatMap { rule[keyPath: $0] } != nil
        case .presence(let path):
            rule[keyPath: path] != nil
        case .text(let path):
            rule[keyPath: path]?.isEmpty == false
        case .minimum(let path, _):
            rule[keyPath: path] != nil
        }
    }

    /// 移除一行时清空它拥有的全部边界，其他行可以继续编辑。
    func remove(from rule: inout SmartCollectionRule) {
        switch definition.field {
        case .selection(let path):
            rule[keyPath: path] = []
        case .range(let minimum, let maximum, _):
            rule[keyPath: minimum] = nil
            rule[keyPath: maximum] = nil
        case .time(let within, let olderThan):
            rule[keyPath: within] = nil
            if let olderThan { rule[keyPath: olderThan] = nil }
        case .presence(let path):
            rule[keyPath: path] = nil
        case .text(let path):
            rule[keyPath: path] = nil
        case .minimum(let path, _):
            rule[keyPath: path] = nil
        }
    }
}
