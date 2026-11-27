//
//  SmartCollectionRuleEditorView.swift
//  Starcat
//
//  智能集合新建与编辑 Sheet。常用筛选常驻，附加条件按需显示。
//

import SwiftUI

struct SmartCollectionRuleEditorSheet: View {
    enum Mode: Equatable {
        case create(defaultName: String, initialRule: SmartCollectionRule)
        case edit(UserSmartCollection)
    }

    let mode: Mode
    let onCancel: () -> Void
    let onSaved: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(HomeViewModel.self) private var viewModel
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion

    @FocusState private var nameFocused: Bool
    @FocusState private var conditionSearchFocused: Bool
    @State private var draft: SmartCollectionRule
    @State private var name: String
    @State private var conditions: [SmartCollectionEditorCondition]
    @State private var lastAddedCondition: SmartCollectionEditorCondition?
    @State private var conditionSearch = ""
    @State private var showsConditionPicker = false
    @State private var showsSummary = false
    @State private var matchPreview: MatchPreview = .loading(previous: nil)
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var paywallContext: ProPaywallContext?

    private enum MatchPreview: Equatable {
        case loading(previous: Int?)
        case ready(Int)
        case unavailable

        var count: Int? {
            switch self {
            case .loading(let previous): previous
            case .ready(let count): count
            case .unavailable: nil
            }
        }
    }

    private enum ScopeSelection: Hashable {
        case allStars, untagged, language(String), tag(String)
    }

    private enum Presence: String, CaseIterable, Identifiable {
        case any, yes, no

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .any: "smartCollections.editor.triState.any"
            case .yes: "smartCollections.editor.triState.yes"
            case .no: "smartCollections.editor.triState.no"
            }
        }

        init(_ value: Bool?) {
            switch value {
            case nil: self = .any
            case true?: self = .yes
            case false?: self = .no
            }
        }

        var value: Bool? {
            switch self {
            case .any: nil
            case .yes: true
            case .no: false
            }
        }
    }

    init(mode: Mode, onCancel: @escaping () -> Void, onSaved: @escaping () -> Void) {
        self.mode = mode
        self.onCancel = onCancel
        self.onSaved = onSaved

        let initialDraft: SmartCollectionRule
        let initialName: String
        switch mode {
        case .create(let defaultName, let rule):
            initialDraft = rule
            initialName = defaultName
        case .edit(let collection):
            initialDraft = collection.rule ?? .baseline
            initialName = collection.name
        }
        _draft = State(initialValue: initialDraft)
        _name = State(initialValue: initialName)
        _conditions = State(initialValue: SmartCollectionEditorCondition.populated(in: initialDraft))
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var labelWidth: CGFloat { 116 * interfaceScale.multiplier }

    private var titleKey: LocalizedStringKey {
        switch mode {
        case .create: "smartCollections.editor.title.create"
        case .edit: "smartCollections.editor.title.edit"
        }
    }

    private var saveButtonKey: LocalizedStringKey {
        switch mode {
        case .create: "action.create"
        case .edit: "smartCollections.editor.saveChanges"
        }
    }

    /// 阈值输入保留在草稿中，切回语义搜索可继续编辑。计数和保存只提交当前搜索可生效的条件。
    private var effectiveRule: SmartCollectionRule {
        var rule = draft
        if draft.searchMode != .semantic || draft.query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            rule.semanticScoreMin = nil
        }
        return rule
    }

    private var countRule: SmartCollectionRule {
        var rule = effectiveRule
        rule.sortRaw = SmartCollectionRule.baseline.sortRaw
        return rule
    }

    var body: some View {
        let previewRule = countRule
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 24)
                .padding(.vertical, 18)

            VStack(alignment: .leading, spacing: 10) {
                basicFields
                Divider()
                conditionSection
                Divider()
                row("list.sort") {
                    Picker("list.sort", selection: $draft.sortRaw) {
                        ForEach(RepoSortOption.manageOptions) { option in
                            Text(option.displayName).tag(option.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(idealWidth: 172, maxWidth: 248, alignment: .leading)
                }
                if let saveError {
                    Text(verbatim: saveError)
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 12)

            Divider()
            footer
        }
        .font(interfaceScale.font(.body))
        .pickerStyle(.menu)
        .frame(width: 612)
        .defaultFocus($nameFocused, true)
        .disabled(isSaving)
        .interactiveDismissDisabled(isSaving)
        .task(id: previewRule) {
            await reloadPreview(for: previewRule)
        }
        .sheet(item: $paywallContext) { context in
            ProPaywallSheet.hosted(context: context, dependencies: dependencies)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(titleKey)
                .font(interfaceScale.font(.workspaceTitle))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Menu("smartCollections.editor.compact.applyRules") {
                Button("smartCollections.editor.importFromToolbar", action: importFromCurrentToolbar)
                    .disabled(viewModel.makeRuleFromCurrentManageFilters() == nil)
                Divider()
                Section("smartCollections.editor.section.presets") {
                    ForEach(SmartCollectionKind.allCases.filter(\.supportsUserRuleTemplate)) { kind in
                        Button { applyPreset(kind) } label: { Text(kind.titleKey) }
                    }
                }
            }
            .fixedSize()
            .help("smartCollections.editor.presets.hint")
        }
    }

    private var basicFields: some View {
        VStack(spacing: 6) {
            row("smartCollections.editor.section.name") {
                TextField("smartCollections.save.name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
            }
            row("smartCollections.editor.section.scope") {
                scopePicker
                    .frame(idealWidth: 156, maxWidth: 248, alignment: .leading)
            }
            row("smartCollections.editor.section.search") {
                HStack(spacing: 8) {
                    TextField("smartCollections.editor.search.placeholder", text: searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("smartCollections.editor.section.search"))
                    Picker("smartCollections.editor.search.mode", selection: $draft.searchModeRaw) {
                        ForEach(SmartSearchMode.allCases) { mode in
                            Text(mode.displayName).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if draft.searchMode == .semantic {
                row("smartCollections.editor.section.semantic") {
                    HStack(spacing: 8) {
                        numberField("smartCollections.editor.semanticMin", value: $draft.semanticScoreMin, range: 0...100)
                        Text(verbatim: "%").foregroundStyle(.secondary)
                        if draft.query == nil {
                            Text("smartCollections.editor.compact.semanticNeedsQuery")
                                .font(interfaceScale.font(.caption))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            row("list.filter.status") {
                Picker("list.filter.status", selection: status) {
                    Text("general.all").tag(Optional<RepoStatus>.none)
                    ForEach(RepoStatus.allCases, id: \.self) { status in
                        Text(status.displayName).tag(Optional(status))
                    }
                }
                .labelsHidden()
                .frame(idealWidth: 156, maxWidth: 216, alignment: .leading)
            }
            row("smartCollections.editor.section.languages") {
                SmartCollectionMultiSelectField(
                    titleKey: "smartCollections.editor.section.languages",
                    selectedIDs: $draft.filterLanguages,
                    options: viewModel.languageStats.map {
                        SmartCollectionMultiSelectOption(id: $0.language, label: languageLabel($0.language))
                    }
                )
                .frame(width: 156 * interfaceScale.multiplier, alignment: .leading)
            }
            row("smartCollections.editor.compact.exclude") {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { exclusionToggles }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { exclusionToggles }
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private var scopePicker: some View {
        Picker("smartCollections.editor.section.scope", selection: scope) {
            Text("smartCollections.editor.compact.allStars").tag(ScopeSelection.allStars)
            Text("smartCollections.noTags.title").tag(ScopeSelection.untagged)
            if case .language(let language) = scope.wrappedValue,
               !viewModel.languageStats.contains(where: { $0.language == language }) {
                Text(verbatim: languageLabel(language)).tag(ScopeSelection.language(language))
            }
            if case .tag(let id) = scope.wrappedValue, !viewModel.tags.contains(where: { $0.id == id }) {
                Text("smartCollections.editor.multiSelect.emptyOptions").tag(ScopeSelection.tag(id))
            }
            if !viewModel.languageStats.isEmpty {
                Section("smartCollections.editor.section.languages") {
                    ForEach(viewModel.languageStats, id: \.language) { stat in
                        Text(verbatim: languageLabel(stat.language)).tag(ScopeSelection.language(stat.language))
                    }
                }
            }
            if !viewModel.tags.isEmpty {
                Section("smartCollections.editor.section.tags") {
                    ForEach(viewModel.tags) { tag in
                        Text(verbatim: tag.name).tag(ScopeSelection.tag(tag.id))
                    }
                }
            }
        }
        .labelsHidden()
    }

    @ViewBuilder
    private var exclusionToggles: some View {
        Toggle("smartCollections.editor.compact.archived", isOn: $draft.hideArchived)
        Toggle("smartCollections.editor.compact.fork", isOn: $draft.hideForks)
    }

    private var conditionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { conditionHeading }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) { conditionHeading }
                }
                Spacer(minLength: 6)
                Button("smartCollections.editor.compact.addCondition", systemImage: "plus") {
                    conditionSearch = ""
                    showsConditionPicker.toggle()
                }
                .buttonStyle(.bordered)
                .fixedSize()
                .popover(isPresented: $showsConditionPicker) {
                    conditionPicker
                        .appLocaleEnvironment()
                }
            }

            if conditions.count > 3 {
                ScrollViewReader { proxy in
                    ScrollView {
                        conditionRows
                            .padding(.vertical, 3)
                            .padding(.trailing, 8)
                    }
                    .frame(height: 172 * interfaceScale.multiplier)
                    .onChange(of: lastAddedCondition, initial: true) { _, condition in
                        if let condition { proxy.scrollTo(condition, anchor: .bottom) }
                    }
                }
            } else {
                conditionRows
            }

            ForEach(SmartCollectionRuleValidation.warnings(for: effectiveRule), id: \.self) { warning in
                Label {
                    Text(verbatim: warning)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                .font(interfaceScale.font(.caption))
            }
        }
    }

    @ViewBuilder
    private var conditionHeading: some View {
        Text("smartCollections.editor.compact.conditions")
            .font(interfaceScale.font(.body, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
        Text("smartCollections.editor.compact.allConditions")
            .font(interfaceScale.font(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var conditionRows: some View {
        VStack(spacing: 6) {
            ForEach(conditions) { condition in
                let title = LocalizedStringKey(condition.definition.titleKey)
                row(title) {
                    conditionControl(condition, title: title)
                        .disabled(condition.definition.requiresPro && !dependencies.entitlementGate.isProUser)
                    Spacer(minLength: 0)
                    Button {
                        removeCondition(condition)
                    } label: {
                        Label("common.remove", systemImage: "minus")
                            .labelStyle(.iconOnly)
                            .frame(width: 20)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityValue(Text(title))
                    .help("common.remove")
                }
                .id(condition)
                .transition(.opacity)
            }
        }
    }

    private var conditionPicker: some View {
        let search = conditionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = SmartCollectionEditorCondition.allCases.filter { condition in
            search.isEmpty ||
                String.l10n(condition.definition.titleKey).localizedStandardContains(search) ||
                String.l10n(condition.definition.group.titleKey).localizedStandardContains(search)
        }
        return VStack(alignment: .leading, spacing: 8) {
            TextField("smartCollections.editor.compact.findCondition", text: $conditionSearch)
                .textFieldStyle(.roundedBorder)
                .focused($conditionSearchFocused)

            if matches.isEmpty {
                Text("smartCollections.editor.compact.noResults")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(SmartCollectionEditorCondition.Group.allCases, id: \.self) { group in
                            let items = matches.filter { $0.definition.group == group }
                            if !items.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey(group.titleKey))
                                        .font(interfaceScale.font(.captionStrong))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                    ForEach(Array(items.enumerated()), id: \.element) { index, condition in
                                        conditionButton(condition, index: index)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(height: min(CGFloat(matches.count) * 35 + 28, 258) * interfaceScale.multiplier)
            }
        }
        .font(interfaceScale.font(.body))
        .padding(12)
        .frame(width: 306)
        .defaultFocus($conditionSearchFocused, true)
    }

    private func conditionButton(_ condition: SmartCollectionEditorCondition, index: Int) -> some View {
        let alreadyAdded = conditions.contains(condition)
        let locked = condition.definition.requiresPro && !dependencies.entitlementGate.isProUser
        return Button {
            addCondition(condition)
        } label: {
            HStack(spacing: 6) {
                Text(LocalizedStringKey(condition.definition.titleKey))
                Spacer(minLength: 4)
                if alreadyAdded {
                    Image(systemName: "checkmark")
                } else if locked {
                    Label("settings.pro.direct.pass.plan.pro", systemImage: "lock")
                        .font(interfaceScale.font(.caption))
                }
            }
            .foregroundStyle(alreadyAdded ? .secondary : .primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .listRowSurface(index: index)
        .disabled(alreadyAdded)
    }

    @ViewBuilder
    private func conditionControl(_ condition: SmartCollectionEditorCondition, title: LocalizedStringKey) -> some View {
        switch condition.definition.field {
        case .selection(let path):
            selectionControl(condition, path: path, title: title)
        case .range(let minimum, let maximum, let limit):
            boundPair(
                bound("smartCollections.editor.compact.atLeast", value: $draft[dynamicMember: minimum], range: 0...limit),
                bound("smartCollections.editor.compact.atMost", value: $draft[dynamicMember: maximum], range: 0...limit)
            )
        case .time(let within, let olderThan):
            let recent = bound(
                "smartCollections.editor.compact.within",
                value: $draft[dynamicMember: within],
                range: 1...3_650,
                unit: "smartCollections.editor.compact.withinUnit"
            )
            if let olderThan {
                boundPair(
                    recent,
                    bound(
                        "smartCollections.editor.compact.olderThan",
                        value: $draft[dynamicMember: olderThan],
                        range: 1...3_650,
                        unit: "smartCollections.editor.compact.olderThanUnit"
                    )
                )
            } else {
                recent
            }
        case .presence(let path):
            Picker(title, selection: Binding(
                get: { Presence(draft[keyPath: path]) },
                set: { draft[keyPath: path] = $0.value }
            )) {
                ForEach(Presence.allCases) { presence in
                    Text(presence.title).tag(presence)
                }
            }
            .labelsHidden()
            .fixedSize()
        case .text(let path):
            TextField(title, text: Binding(
                get: { draft[keyPath: path] ?? "" },
                set: { newValue in
                    let value = String(newValue.prefix(80))
                    draft[keyPath: path] = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
                }
            ))
            .textFieldStyle(.roundedBorder)
        case .minimum(let path, let limit):
            numberField(title, value: $draft[dynamicMember: path], range: 0...limit)
        }
    }

    private func selectionControl(
        _ condition: SmartCollectionEditorCondition,
        path: WritableKeyPath<SmartCollectionRule, [String]>,
        title: LocalizedStringKey
    ) -> some View {
        let options = condition == .healthGrades
            ? ["A", "B", "C", "D", "E"].map { SmartCollectionMultiSelectOption(id: $0, label: $0) }
            : viewModel.tags.map { SmartCollectionMultiSelectOption(id: $0.id, label: $0.name) }
        return HStack(spacing: 8) {
            SmartCollectionMultiSelectField(
                titleKey: title,
                selectedIDs: $draft[dynamicMember: path],
                options: options
            )
            .frame(width: 134 * interfaceScale.multiplier)
            if condition == .includeTags {
                Picker("smartCollections.editor.tagMatchMode", selection: $draft.tagMatchModeRaw) {
                    Text("smartCollections.editor.tagMatch.any").tag(SmartCollectionTagMatchMode.any.rawValue)
                    Text("smartCollections.editor.tagMatch.all").tag(SmartCollectionTagMatchMode.all.rawValue)
                }
                .labelsHidden()
            }
        }
    }

    private func row<Control: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .frame(width: labelWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            HStack(spacing: 8, content: control)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private func bound(
        _ title: LocalizedStringKey,
        value: Binding<Int?>,
        range: ClosedRange<Int>,
        unit: LocalizedStringKey? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            numberField(title, value: value, range: range)
            if let unit {
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }

    private func boundPair<First: View, Second: View>(_ first: First, _ second: Second) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                first
                second
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 4) {
                first
                second
            }
        }
    }

    private func numberField(_ title: LocalizedStringKey, value: Binding<Int?>, range: ClosedRange<Int>) -> some View {
        TextField(title, text: Binding(
            get: { value.wrappedValue.map(String.init) ?? "" },
            set: { input in
                let digits = input.compactMap(\.wholeNumberValue).filter { (0...9).contains($0) }
                let text = digits.prefix(String(range.upperBound).count).map(String.init).joined()
                value.wrappedValue = Int(text).map { min(max($0, range.lowerBound), range.upperBound) }
            }
        ), prompt: Text("smartCollections.editor.multiSelect.none"))
        .textFieldStyle(.roundedBorder)
        .multilineTextAlignment(.trailing)
        .monospacedDigit()
        .frame(width: 70 * interfaceScale.multiplier)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button { showsSummary.toggle() } label: {
                HStack(spacing: 7) {
                    if let count = matchPreview.count {
                        Text(String(format: String.l10n("smartCollections.panel.countFormat"), locale: locale, Int64(count)))
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .identity : .numericText())
                    } else if matchPreview == .unavailable {
                        Text("smartCollections.editor.compact.previewUnavailable")
                    } else {
                        ProgressView().controlSize(.small)
                        Text("settings.localai.model.status.loading")
                    }
                    Image(systemName: "chevron.right")
                        .font(interfaceScale.font(.captionSmall, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: matchPreview.count)
            .help("smartCollections.rule.summaryTitle")
            .popover(isPresented: $showsSummary) {
                SmartCollectionRuleSummaryView(
                    lines: SmartCollectionRuleSummary.lines(rule: effectiveRule, context: viewModel.smartCollectionSummaryContext())
                )
                .appLocaleEnvironment()
            }
            Spacer(minLength: 8)
            Button("general.cancel", role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(saveButtonKey, action: save)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 13)
        .background(.bar)
    }

    private var scope: Binding<ScopeSelection> {
        Binding(
            get: {
                switch draft.scope {
                case .allStars: .allStars
                case .untagged: .untagged
                case .language(let language): .language(language ?? "")
                case .tag(let id): .tag(id)
                }
            },
            set: { selection in
                switch selection {
                case .allStars: draft.scope = .allStars
                case .untagged: draft.scope = .untagged
                case .language(let language): draft.scope = .language(language.isEmpty ? nil : language)
                case .tag(let id): draft.scope = .tag(id)
                }
            }
        )
    }

    private var searchQuery: Binding<String> {
        Binding(
            get: { draft.query ?? "" },
            set: { draft.query = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        )
    }

    private var status: Binding<RepoStatus?> {
        Binding(get: { draft.status }, set: { draft.statusRaw = $0?.rawValue })
    }

    private func languageLabel(_ language: String) -> String {
        language.isEmpty
            ? String.l10n("smartCollections.rule.scope.uncategorizedLanguage")
            : LanguageDisplayName.shortened(for: language)
    }

    private func addCondition(_ condition: SmartCollectionEditorCondition) {
        showsConditionPicker = false
        guard !conditions.contains(condition) else { return }
        guard !condition.definition.requiresPro || authorizeHealthFilters() else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            lastAddedCondition = condition
            conditions.append(condition)
        }
    }

    private func removeCondition(_ condition: SmartCollectionEditorCondition) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            if lastAddedCondition == condition { lastAddedCondition = nil }
            conditions.removeAll { $0 == condition }
            condition.remove(from: &draft)
        }
    }

    private func applyPreset(_ kind: SmartCollectionKind) {
        draft = SmartCollectionRule.template(for: kind)
        lastAddedCondition = nil
        conditions = SmartCollectionEditorCondition.populated(in: draft)
        if case .create = mode, trimmedName.isEmpty {
            name = SmartCollectionRule.defaultName(for: kind)
        }
    }

    /// 当前列表快照只替换基础筛选。标签包含项来自列表，其他附加项沿用草稿。
    private func importFromCurrentToolbar() {
        guard let toolbarRule = viewModel.makeRuleFromCurrentManageFilters() else { return }
        draft = toolbarRule.mergingAdvanced(from: draft)
        if draft.selectedTagIDs.isEmpty {
            conditions.removeAll { $0 == .includeTags }
        } else if !conditions.contains(.includeTags) {
            conditions.append(.includeTags)
        }
    }

    /// SwiftUI 在规则变化时取消旧任务。保留上一个计数，旧任务结束时也不能覆盖当前预览。
    private func reloadPreview(for rule: SmartCollectionRule) async {
        guard !Task.isCancelled else { return }
        matchPreview = .loading(previous: matchPreview.count)
        let result: MatchPreview
        do {
            try await Task.sleep(for: .milliseconds(500))
            let count = try await viewModel.countRepos(matching: rule)
            result = .ready(count)
        } catch {
            result = .unavailable
        }
        guard !Task.isCancelled, rule == countRule else { return }
        matchPreview = result
    }

    private func authorizeHealthFilters() -> Bool {
        do {
            try dependencies.entitlementGate.requirePro(.repoHealth)
            return true
        } catch let error as EntitlementGateError {
            paywallContext = ProPaywallContext(feature: error.feature, message: error.localizedDescription)
        } catch {
            saveError = error.localizedDescription
        }
        return false
    }

    private func save() {
        let savedName = trimmedName
        guard !isSaving, !savedName.isEmpty else { return }
        let rule = effectiveRule
        guard !rule.usesProPredicates || authorizeHealthFilters() else { return }

        saveError = nil
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                switch mode {
                case .create:
                    let now = ISO8601DateFormatter.shared.string(from: Date())
                    let existing = try await dependencies.smartCollectionRepository.fetchAll()
                    let collection = UserSmartCollection(
                        id: UUID().uuidString,
                        name: savedName,
                        icon: "line.3.horizontal.decrease.circle",
                        color: nil,
                        ruleJSON: try SmartCollectionRule.encode(rule),
                        sortOrder: existing.count,
                        createdAt: now,
                        updatedAt: now
                    )
                    try await dependencies.smartCollectionRepository.create(collection)
                case .edit(let collection):
                    try await viewModel.updateUserSmartCollectionRule(id: collection.id, rule: rule)
                    if collection.name != savedName {
                        try await viewModel.renameUserSmartCollection(id: collection.id, name: savedName)
                    }
                }
                await viewModel.refreshSidebar()
                onSaved()
            } catch let error as EntitlementGateError {
                paywallContext = ProPaywallContext(feature: error.feature, message: error.localizedDescription)
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}
