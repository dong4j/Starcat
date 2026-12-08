import SwiftUI

/// 用 Starcat 自己的三栏、仓库行和 Dock 图标预览偏好。所有选择直接写入现有设置。
struct AppearanceSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var settings = settings
        let channel = DistributionChannel.current
        let selectedDockStyle = settings.dockIconStyle.availableStyle(in: channel)

        Form {
            SettingsPageIntroduction(
                title: "settings.general.appearance",
                tab: .appearance,
                description: "settings.general.appearanceMode.description"
            )

            Section {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(AppearanceMode.allCases) { mode in
                        PreviewChoice(title: mode.displayName, isSelected: settings.appearanceMode == mode) {
                            select { settings.appearanceMode = mode }
                        } preview: {
                            SettingsThemeThumbnail(mode: mode)
                                .frame(height: 76)
                        }
                    }
                }
                .padding(.vertical, 3)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("settings.general.appearanceMode"))
            } header: {
                Text("settings.general.appearanceMode")
                    .font(.body.weight(.semibold))
            }

            Section {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(DockIconStyle.availableStyles(in: channel)) { style in
                        PreviewChoice(title: style.title, isSelected: selectedDockStyle == style) {
                            select { settings.dockIconStyle = style }
                        } preview: {
                            dockPreview(style)
                        }
                    }
                }
                .padding(.vertical, 3)

                Picker("settings.appearance.dock.placement", selection: $settings.hideDockIcon) {
                    Label("settings.appearance.dock.visible", systemImage: "dock.rectangle").tag(false)
                    Label("settings.appearance.dock.menuBarOnly", systemImage: "menubar.rectangle").tag(true)
                }
                .pickerStyle(.segmented)
                .help(Text("settings.general.hideDockIcon.help"))
            } header: {
                Text("settings.appearance.dock.title")
                    .font(.body.weight(.semibold))
            }

            Section {
                Picker("settings.general.interfaceScale", selection: $settings.interfaceScale) {
                    ForEach(InterfaceScale.allCases) { scale in
                        Text(scale.displayName).tag(scale)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                repositoryRowPreview
            } header: {
                Text("settings.general.interfaceScale")
                    .font(.body.weight(.semibold))
            }

            Section {
                Toggle("settings.general.disableAnimations.title", isOn: $settings.disableAnimations)
                    .toggleStyle(.switch)
                    .help(Text("settings.general.disableAnimations.help"))
            } header: {
                Text("settings.general.accessibility")
                    .font(.body.weight(.semibold))
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func select(_ apply: () -> Void) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18), apply)
    }

    /// 图标与程序坞示意同框，方便比较图案在实际大小和背景上的辨识度。
    private func dockPreview(_ style: DockIconStyle) -> some View {
        let isDark = (settings.appearanceMode.colorScheme ?? colorScheme) == .dark
        return ZStack(alignment: .bottom) {
            LinearGradient(
                colors: style == .appStore
                    ? [Color(red: 0.39, green: 0.43, blue: 0.50), Color(red: 0.19, green: 0.23, blue: 0.29)]
                    : [Color(red: 0.32, green: 0.49, blue: 0.69), Color(red: 0.14, green: 0.25, blue: 0.40)],
                startPoint: .top, endPoint: .bottom
            )
            HStack(spacing: 5) {
                ForEach(0..<5) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(.white.opacity(index == 2 ? 0 : 0.23 + Double(index % 3) * 0.08))
                        .frame(width: 8, height: 8)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.white.opacity(0.20), in: RoundedRectangle(cornerRadius: 6))
            .padding(.bottom, 9)

            Image(nsImage: style.previewImage(isDark: isDark))
                .resizable()
                .scaledToFit()
                .frame(width: 53, height: 53)
                .shadow(color: .black.opacity(0.22), radius: 3, y: 2)
                .padding(.bottom, 10)
        }
        .frame(height: 76)
    }

    /// 预览使用主窗口同一字号倍率，让四档实际文字差异可直接比较。
    private var repositoryRowPreview: some View {
        let scale = settings.interfaceScale
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(Color.accentColor)
                .frame(width: 27, height: 27)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "starcat-app / starcat-cli")
                    .font(scale.font(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("settings.appearance.preview.repository")
                    .font(scale.font(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack(spacing: 7) {
                    Circle().fill(Color.cyan).frame(width: 5, height: 5)
                    Text(verbatim: "Go")
                    Text(verbatim: "CLI")
                        .padding(.horizontal, 5)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                }
                .font(scale.font(size: 11))
                .foregroundStyle(.secondary)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

/// 可点击预览同时用描边与勾标表达选中。例外使用可见键盘焦点，因为预览没有系统 Picker 行。
private struct PreviewChoice<Preview: View>: View {
    let title: LocalizedStringKey
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let preview: () -> Preview

    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            VStack(spacing: 5) {
                preview()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(alignment: .topTrailing) {
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                                .imageScale(.large)
                                .padding(4)
                        }
                    }
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
            }
            .padding(4)
            .frame(maxWidth: .infinity)
            .background(Color.accentColor.opacity(isSelected ? 0.09 : 0), in: outline)
            .background(.primary.opacity(isHovered ? 0.05 : 0), in: outline)
            .overlay {
                outline.strokeBorder(
                    isSelected || isFocused ? Color.accentColor : Color.primary.opacity(0.13),
                    style: StrokeStyle(lineWidth: isSelected || isFocused ? 1.5 : 0.75, dash: isFocused ? [3, 2] : [])
                )
            }
            .contentShape(outline)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
