//
//  OwnerCardView.swift
//  Starcat
//
//  仓库 owner 卡片的主题化展示层。
//
//  组件不读取 AppDependencies、AuthSession 或网络服务，只接收展示数据与动作闭包；
//  明亮主题使用图片 + 信息面板，黑暗主题使用双向虚化过渡。贡献数据保持可选，
//  组织账号无法获取贡献时不渲染对应区域，也不预留高度。
//

import Foundation
import Kingfisher
import SwiftUI

/// Owner 卡片展示层：明亮主题使用图片 + 信息面板，黑暗主题使用双向虚化图片叠层。
struct OwnerCardView: View {

    let avatarURL: String?
    let displayName: String
    let login: String
    let bio: String?
    let followers: Int?
    let following: Int?
    let externalLinks: [OwnerCardExternalLink]
    let emailAddress: String?
    let contributionPayload: ContributionCalendarPayload?
    let isFollowing: Bool?

    /// 图谱内嵌时由宿主提供外框和尺寸，避免大头像遮挡画布；详情页默认外观不变。
    var isCompact = false
    var showsFollowAction = true

    /// 请求期间锁定按钮，反馈样式由卡片的展示场景决定。
    var isFollowInFlight = false
    /// 未登录时保持可点击以触发登录；仅登录后的关注状态查询期禁用。
    var isFollowActionEnabled = true
    var followAnimationID: UUID?

    var onOpenGitHub: () -> Void = {}
    var onClose: () -> Void = {}
    var onOpenExternalLink: (URL) -> Void = { _ in }
    var onComposeEmail: () -> Void = {}
    var onOpenFollowers: () -> Void = {}
    var onOpenFollowing: () -> Void = {}
    var onToggleFollow: () -> Void = {}
    /// 图谱可在缓存写盘完成前从内存复用头像；其它入口无需订阅。
    var onAvatarLoaded: (URL) -> Void = { _ in }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 已关注时默认表达关系状态，只有 hover 才暴露破坏性较强的“取消关注”意图。
    @State private var isFollowButtonHovered = false

    var body: some View {
        if isCompact {
            profileContent(isFollowWavePlaying: false)
        } else {
            ColorDotWave(
                trigger: isFollowing == true ? followAnimationID : nil,
                cornerRadius: cardShape.cornerSize.width
            ) { isPlaying in
                detailCard(isFollowWavePlaying: isPlaying)
            }
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.34 : 0.14),
                radius: colorScheme == .dark ? 18 : 12,
                y: 7
            )
        }
    }

    private func detailCard(isFollowWavePlaying: Bool) -> some View {
        Group {
            if colorScheme == .dark {
                darkCard(isFollowWavePlaying: isFollowWavePlaying)
            } else {
                lightCard(isFollowWavePlaying: isFollowWavePlaying)
            }
        }
        .frame(width: 340)
        .clipShape(cardShape)
        .overlay {
            cardShape
                .strokeBorder(cardBorderColor, lineWidth: colorScheme == .dark ? 5 : 3)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: - A：明亮主题

    private func lightCard(isFollowWavePlaying: Bool) -> some View {
        VStack(spacing: 0) {
            avatarImage
                // A 方案的头像区域必须保持正方形，避免横向裁切后留下大块无效底部空间。
                .frame(width: 324, height: 324)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .colorDotWaveRefraction()
                .padding(.top, 8)
                .overlay(alignment: .topTrailing) {
                    // GitHub 入口移入信息区，图片上只保留关闭动作，避免遮挡头像主体。
                    SheetCloseButton(action: onClose)
                        .keyboardShortcut(.cancelAction)
                        // 头像区域相对卡片左右各内缩 8pt；右侧只补 2pt，最终与顶部同为 10pt。
                        .padding(.top, 10)
                        .padding(.trailing, 2)
                }

            profileContent(isFollowWavePlaying: isFollowWavePlaying)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - B：黑暗主题

    private func darkCard(isFollowWavePlaying: Bool) -> some View {
        VStack(spacing: -48) {
            darkAvatarStage
                .colorDotWaveRefraction()
                .overlay(alignment: .topTrailing) {
                    // GitHub 入口统一放到姓名行；头像右上角只保留关闭动作。
                    SheetCloseButton(action: onClose)
                        .keyboardShortcut(.cancelAction)
                        .padding(12)
                }

            // 信息区按内容自然增长；组织账号没有贡献数据时不会保留草坪占位。
            profileContent(isFollowWavePlaying: isFollowWavePlaying)
                .padding(.horizontal, 18)
                .padding(.bottom, 18)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - 共享信息区

    private func profileContent(isFollowWavePlaying: Bool) -> some View {
        VStack(alignment: .leading, spacing: colorScheme == .light ? 10 : 12) {
            FollowGraphCardHeader(title: displayName, subtitle: "@\(login)", isCompact: isCompact,
                                  titleColor: primaryContentColor, subtitleColor: secondaryContentColor,
                                  onClose: onClose) {
                avatarImage
            } actions: {
                FollowGraphGitHubButton(action: onOpenGitHub)
            }

            if let normalizedBio {
                Text(verbatim: normalizedBio)
                    .font(.callout)
                    .foregroundStyle(secondaryContentColor)
                    .lineLimit(isCompact ? 2 : 3)
                    .truncationMode(.tail)
                    .help(normalizedBio)
            }

            profileLinks

            Divider()
                .overlay(dividerColor)

            HStack(spacing: 14) {
                statButton(
                    value: followers,
                    label: "repo.owner.followers",
                    systemImage: "person.2",
                    action: onOpenFollowers
                )

                statButton(
                    value: following,
                    label: "repo.owner.following",
                    systemImage: "checkmark.square",
                    action: onOpenFollowing
                )

                Spacer(minLength: 4)

                if showsFollowAction { followButton(isFollowWavePlaying: isFollowWavePlaying) }
            }

            if contributionPayload != nil {
                ContributionGraphView(
                    payload: contributionPayload,
                    lastFetchedAt: nil,
                    login: login,
                    style: colorScheme == .dark ? .ownerCardDark : .standard
                )
                // 原型和现有 owner 卡片一样只展示静态草坪，避免临时预览占用 display-link。
                .environment(\.starcatContinuousAnimationsPaused, true)
                .padding(9)
                .background {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(
                            colorScheme == .dark
                                ? Color.white.opacity(0.035)
                                : Color.primary.opacity(0.025)
                        )
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            colorScheme == .dark
                                ? Color.white.opacity(0.14)
                                : Color.primary.opacity(0.12),
                            lineWidth: 1
                        )
                }
            }
        }
    }

    @ViewBuilder
    private var profileLinks: some View {
        if !externalLinks.isEmpty || normalizedEmail != nil {
            HStack(spacing: 8) {
                ForEach(externalLinks) { link in
                    compactLinkButton(
                        systemImage: link.kind.systemImage,
                        accessibilityText: link.url.absoluteString,
                        action: { onOpenExternalLink(link.url) }
                    )
                }

                if let normalizedEmail {
                    compactLinkButton(
                        systemImage: "envelope",
                        accessibilityText: normalizedEmail,
                        action: onComposeEmail
                    )
                }
            }
        }
    }

    private func compactLinkButton(
        systemImage: String,
        accessibilityText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.callout)
                .foregroundStyle(primaryContentColor)
                .frame(width: 28, height: 28)
                .background(linkButtonFill, in: Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover(scale: 1.0)
        .accessibilityLabel(Text(verbatim: accessibilityText))
        .help(accessibilityText)
    }

    private func statButton(
        value: Int?,
        label: LocalizedStringKey,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(verbatim: value.map { compactCount($0) } ?? "-")
                    .monospacedDigit()
            } icon: {
                Image(systemName: systemImage)
            }
            .font(.caption)
            .foregroundStyle(primaryContentColor)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover(scale: 1.0)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: value.map { String($0) } ?? "-"))
    }

    // MARK: - 操作

    private func followButton(isFollowWavePlaying: Bool) -> some View {
        // 详情卡片等写入时保留操作文案，避免进度视图盖住按钮。紧凑卡片还用同一状态表示正在查询。
        let showsPendingAction = isFollowInFlight && !isCompact
        // 成功态留在光波上供人辨认；VoiceOver 仍把按钮读作实际可执行的操作。
        let offersUnfollow = isFollowButtonHovered && !isFollowWavePlaying
        return Button(action: onToggleFollow) {
            Group {
                if showsPendingAction {
                    Text(isFollowing == true ? "repo.owner.unfollow" : "repo.owner.follow")
                } else if isFollowInFlight {
                    ProgressView()
                        .controlSize(.small)
                } else if isFollowing == true {
                    if offersUnfollow {
                        Label("repo.owner.unfollow", systemImage: "minus.circle.fill")
                    } else {
                        Label {
                            Text("repo.owner.followingBadge")
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                } else {
                    Label("repo.owner.follow", systemImage: "plus")
                }
            }
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            // 三种状态共用固定内容尺寸，避免 hover 替换图标和文案时改变卡片高度。
            .frame(width: 70, height: 16)
            .foregroundStyle(showsPendingAction ? Color.secondary : followButtonForeground(offersUnfollow: offersUnfollow))
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(
                showsPendingAction ? Color.secondary.opacity(0.16) : followButtonFill(offersUnfollow: offersUnfollow),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        showsPendingAction ? Color.clear : followButtonStroke(offersUnfollow: offersUnfollow),
                        lineWidth: 1
                    )
            }
            .colorDotWaveRefraction()
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(isFollowInFlight || !isFollowActionEnabled)
        .pressableHover(scale: 1.0)
        .onHover { hovering in
            isFollowButtonHovered = isFollowing == true && hovering
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isFollowButtonHovered)
        .colorDotWaveSource(isEnabled: !isCompact)
        .accessibilityLabel(
            Text(isFollowing == true ? "repo.owner.unfollow" : "repo.owner.follow"), isEnabled: isFollowWavePlaying
        )
        .accessibilityValue(Text("repo.owner.followingBadge"), isEnabled: isFollowWavePlaying)
    }

    // MARK: - 图片

    @ViewBuilder
    private var avatarImage: some View {
        if let imageURL {
            KFImage(
                source: .network(
                    KF.ImageResource(
                        downloadURL: imageURL,
                        cacheKey: imageURL.absoluteString
                    )
                )
            )
            .resizable()
            .onSuccess { _ in onAvatarLoaded(imageURL) }
            .cancelOnDisappear(true)
            .placeholder { avatarPlaceholder }
            .fade(duration: reduceMotion ? 0 : 0.2)
            .scaledToFill()
            .clipped()
        } else {
            avatarPlaceholder
        }
    }

    private var avatarPlaceholder: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            Image(systemName: "person.crop.square.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .padding(isCompact ? 10 : 72)
        }
    }

    /// B 方案保持与 A 相同的方形头像尺寸，并用同源模糊底图贯穿顶部操作区与底部过渡区。
    private var darkAvatarStage: some View {
        ZStack(alignment: .top) {
            // 模糊底图覆盖整个舞台，GitHub / 关闭按钮不再悬浮在突兀的纯黑条上。
            avatarImage
                .frame(width: 340, height: 396)
                .blur(radius: 28)
                .scaleEffect(1.14)
                .opacity(0.68)

            avatarImage
                .frame(width: 324, height: 324)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black.opacity(0.58), location: 0.10),
                            .init(color: .black, location: 0.22),
                            .init(color: .black, location: 0.66),
                            .init(color: .black.opacity(0.78), location: 0.80),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .shadow(color: .black.opacity(0.30), radius: 18, y: 12)

            // 单一连续渐变同时压暗按钮区和信息衔接区，避免独立倒影造成横向断层。
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.36), location: 0.0),
                    .init(color: .clear, location: 0.17),
                    .init(color: .clear, location: 0.56),
                    .init(color: .black.opacity(0.30), location: 0.74),
                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.96), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(width: 340, height: 396)
        .clipped()
    }

    // MARK: - 派生样式

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 28)
    }

    private var imageURL: URL? {
        GitHubAvatarURL.imageURL(from: avatarURL, displayDiameter: isCompact ? 112 : 700)
    }

    private var normalizedBio: String? {
        let value = bio?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private var normalizedEmail: String? {
        let value = emailAddress?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private var primaryContentColor: Color {
        isCompact ? .primary : (colorScheme == .dark ? .white : .primary)
    }

    private var secondaryContentColor: Color {
        isCompact ? .secondary : (colorScheme == .dark ? .white.opacity(0.74) : .secondary)
    }

    private var dividerColor: Color {
        colorScheme == .dark ? .white.opacity(0.18) : .secondary.opacity(0.18)
    }

    private var linkButtonFill: Color {
        colorScheme == .dark ? .white.opacity(0.12) : .primary.opacity(0.06)
    }

    private var cardBorderColor: Color {
        colorScheme == .dark ? .black.opacity(0.80) : .white.opacity(0.96)
    }

    private func followButtonForeground(offersUnfollow: Bool) -> Color {
        if isFollowing == true {
            return offersUnfollow ? .red : primaryContentColor
        }
        return colorScheme == .dark ? .black : .white
    }

    private func followButtonFill(offersUnfollow: Bool) -> Color {
        if isFollowing == true {
            if offersUnfollow {
                return .red.opacity(colorScheme == .dark ? 0.18 : 0.09)
            }
            return colorScheme == .dark ? .white.opacity(0.12) : .primary.opacity(0.06)
        }
        return .primary
    }

    private func followButtonStroke(offersUnfollow: Bool) -> Color {
        guard isFollowing == true else { return .clear }
        return offersUnfollow
            ? .red.opacity(0.48)
            : secondaryContentColor.opacity(0.42)
    }

    private func compactCount(_ value: Int) -> String {
        value.formatted(.number.notation(.compactName).locale(locale))
    }
}

/// 关注者和标签图谱沿用资料卡的紧凑头像、标题与关闭按钮。详情页仍可用普通头部。
struct FollowGraphCardHeader<Avatar: View, Actions: View>: View {
    let title: String
    let subtitle: String?
    var isCompact = true
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    let onClose: () -> Void
    @ViewBuilder let avatar: () -> Avatar
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if isCompact {
                avatar()
                    .frame(width: 56, height: 56)
                    .clipShape(Circle())
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.title3.bold())
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(title)
                if let subtitle {
                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .colorDotWaveRefraction()
            Spacer(minLength: 4)
            actions()
            if isCompact {
                SheetCloseButton(action: onClose)
                    .accessibilityLabel(Text("common.close"))
            }
        }
    }
}

/// 图谱卡片与仓库 owner 详情使用相同的 GitHub 操作外观。
struct FollowGraphGitHubButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text("repo.openOnGithub")
            } icon: {
                // 复用现有 Devicons GitHub mark，并以 template 着色适配明暗主题。
                Image("github")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(.primary)
            .frame(width: 36, height: 28)
            .starcatInteractiveGlassSurface(.regularMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover(scale: 1.0)
        .help("repo.openOnGithub")
        .accessibilityLabel(Text("repo.openOnGithub"))
    }
}
