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
        let suffix = (fileName as NSString).pathExtension.lowercased()
        if Self.configurationSuffixes.contains(suffix) {
            RepoFileIcon(source: .system("slider.horizontal.3"), size: size)
        } else {
            RepoFileIcon(name: fileName, size: size)
        }
    }

    /// 卡片和图标取同一份首文件。缺少 GitHub 语言元数据时，从现有文件图标映射判断类型。
    static func cardAccent(fileName: String, language: String?) -> Color {
        let suffix = (fileName as NSString).pathExtension.lowercased()
        if configurationSuffixes.contains(suffix) { return Color(nsColor: .systemIndigo) }

        let reportedLanguage = language.flatMap {
            ["", "text", "plain text"].contains($0.lowercased()) ? nil : $0
        }
        let fileLanguage = reportedLanguage ?? fileLanguageOverrides[suffix]
            ?? RepoFileTypeIcon.technologyAssets[suffix].flatMap(LinguistLanguageCatalog.canonicalName(for:))
        guard let fileLanguage else { return .secondary }
        return LanguageColor.color(for: fileLanguage, fallback: LanguageIconResolver.color(for: fileLanguage))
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
