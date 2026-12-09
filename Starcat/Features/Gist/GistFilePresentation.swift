//
//  Gist 文件的图标、原生语法预览和 JSON 识别校验。这里不持有缓存或远端写入状态。
//

import SwiftUI

/// 卡片和文件栏用同一份后缀映射；配置文件有独立图标，未知类型显示通用文件。
struct GistFileIcon: View {
    private static let configurationSuffixes: Set<String> = ["conf", "ini", "cfg"]
    private static let fileLanguageOverrides = [
        "jsx": "JavaScript", "tsx": "TypeScript", "html": "HTML", "css": "CSS",
        "vue": "Vue", "sql": "SQL", "bat": "Batchfile", "cmd": "Batchfile", "ps1": "PowerShell",
        "cpp": "C++", "hpp": "C++", "cc": "C++", "toml": "TOML", "xml": "XML",
    ]

    let fileName: String
    let size: CGFloat

    var body: some View {
        RepoFileIcon(source: Self.source(for: fileName), size: size)
    }

    fileprivate static func source(for fileName: String) -> BusinessIcon.Source {
        let suffix = (fileName as NSString).pathExtension.lowercased()
        if Self.configurationSuffixes.contains(suffix) {
            return .system("slider.horizontal.3")
        }
        return RepoFileTypeIcon.iconSource(forFileName: fileName)
    }

    /// 缺少 GitHub 语言元数据时，从现有文件图标映射取语言色，未知文件由宿主指定底色。
    static func accent(fileName: String, language: String?, fallback: Color = .secondary) -> Color {
        let suffix = (fileName as NSString).pathExtension.lowercased()
        if configurationSuffixes.contains(suffix) { return Color(nsColor: .systemIndigo) }

        let reportedLanguage = language.flatMap {
            ["", "text", "plain text"].contains($0.lowercased()) ? nil : $0
        }
        let fileLanguage = reportedLanguage ?? fileLanguageOverrides[suffix]
            ?? RepoFileTypeIcon.technologyAssets[suffix].flatMap(LinguistLanguageCatalog.canonicalName(for:))
        guard let fileLanguage else { return fallback }
        return LanguageColor.color(for: fileLanguage, fallback: LanguageIconResolver.color(for: fileLanguage))
    }
}

/// 中栏与详情共用的图标容器。彩色素材预留较大的画布，补偿内部留白与文件图标的内边距。
struct GistFileIconTile: View {
    let fileName: String
    let size: CGFloat
    let accent: Color
    /// 中栏用标题首字辨认未知类型的条目，详情中的图标仍代表当前文件。
    var fallbackTitle: String? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatInterfaceScale) private var scale

    var body: some View {
        let source = GistFileIcon.source(for: fileName)
        let glyphSize: CGFloat
        if case .asset(let assetName) = source, !assetName.hasPrefix("Business") {
            glyphSize = size * 0.67
        } else {
            glyphSize = size * 0.55
        }
        return Group {
            if source == .business(.file), let fallbackTitle {
                let initial = fallbackTitle.first { $0.isLetter || $0.isNumber }
                Text(verbatim: String((initial?.uppercased() ?? "–").prefix(1)))
                    .font(scale.font(.workspaceTitle, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .accessibilityHidden(true)
            } else {
                RepoFileIcon(source: source, size: glyphSize)
            }
        }
        .frame(width: scale.scaled(size), height: scale.scaled(size))
        .background(
            accent.opacity(colorScheme == .dark ? 0.18 : 0.12),
            in: RoundedRectangle(cornerRadius: scale.scaled(size * 0.25))
        )
    }
}

/// 优先用名称和 GitHub 语言。缺少后缀的备份文件仅在完整正文符合 JSON 时自动着色。
@MainActor
enum GistFileSyntax {
    static func resolve(fileName: String, language: String?, text: String) -> SourceCodeSyntax? {
        if let syntax = SourceCodeSyntax(fileName: fileName, language: language) { return syntax }
        guard (fileName as NSString).pathExtension.isEmpty,
              ["", "text", "plain text"].contains(language?.lowercased() ?? ""),
              isJSONContainer(text) else { return nil }
        return .json
    }

    /// 保持无后缀备份的严格识别。Foundation 接受尾逗号，补查容器闭合前的记号。
    private static func isJSONContainer(_ text: String) -> Bool {
        let bytes = text.utf8
        let first = bytes.first { !isWhitespace($0) }
        guard first == 0x7B || first == 0x5B,
              bytes.count <= SourceCodeSyntax.maximumHighlightedLength, !bytes.contains(0),
              (try? JSONSerialization.jsonObject(with: Data(bytes))) != nil else { return false }

        var inString = false
        var escaped = false
        var previous: UInt8?
        for byte in bytes {
            if inString {
                if byte == 0x22 && !escaped { inString = false }
                escaped = byte == 0x5C && !escaped
            } else {
                if isWhitespace(byte) { continue }
                if previous == 0x2C, byte == 0x7D || byte == 0x5D { return false }
                inString = byte == 0x22
            }
            previous = byte
        }
        return true
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}

extension GistWorkspace {
    /// 右侧 Hero、中栏顶部和侧栏头像区共用同一份 Gist 选中色。
    /// 详情未加载完成时先沿用列表快照，避免切换条目时短暂退回系统蓝。
    var heroAccent: Color? {
        guard let hero = heroDocument else { return nil }
        let fileName = selectedFileName ?? hero.fileNames.first ?? ""
        return GistFileIcon.accent(
            fileName: fileName,
            language: hero.files[fileName]?.language,
            fallback: .accentColor
        )
    }
}
