//
//  Gist 文件的图标、原生语法预览和本地 JSON 排版。这里不持有缓存或远端写入状态。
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
        guard canInferJSON(fileName: fileName, language: language, text: text),
              text.utf8.count <= SourceCodeSyntax.maximumHighlightedLength,
              (try? GistJSONFormatting.formatted(text)) != nil else { return nil }
        return .json
    }

    /// 排版可以处理已有普通文本元数据的无后缀备份，但一定先校验原文。
    static func canFormatJSON(fileName: String, language: String?, text: String) -> Bool {
        SourceCodeSyntax(fileName: fileName, language: language) == .json
            || canInferJSON(fileName: fileName, language: language, text: text)
    }

    private static func canInferJSON(fileName: String, language: String?, text: String) -> Bool {
        guard (fileName as NSString).pathExtension.isEmpty,
              ["", "text", "plain text"].contains(language?.lowercased() ?? "") else { return false }
        return GistJSONFormatting.startsWithContainer(text)
    }
}

/// Foundation 校验结构，排版只改字符串外的空白，保留原始键顺序、转义和数字字面量。
enum GistJSONFormatting {
    enum Failure: Error, Equatable {
        case invalidJSON, tooLarge
    }

    static func startsWithContainer(_ text: String) -> Bool {
        let first = text.utf8.first { !isWhitespace($0) }
        return first == 0x7B || first == 0x5B
    }

    /// 允许格式化较大的备份，解析和排版不等待主线程。
    @concurrent
    static func formatDraft(_ text: String) async throws(Failure) -> String {
        try formatted(text)
    }

    /// 复用 Gist 保存大小上限，深层缩进产生的超大结果仍保留原草稿。
    static func formatted(_ text: String) throws(Failure) -> String {
        let bytes = text.utf8
        let limit = GistAPI.fileByteLimit
        guard bytes.count <= limit else { throw .tooLarge }
        guard !bytes.contains(0),
              (try? JSONSerialization.jsonObject(with: Data(bytes), options: .fragmentsAllowed)) != nil else {
            throw .invalidJSON
        }

        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var depth = 0
        var inString = false
        var escaped = false
        var previous: UInt8?

        for byte in bytes {
            if inString {
                output.append(byte)
                if byte == 0x22 && !escaped { inString = false }
                escaped = byte == 0x5C && !escaped
            } else {
                if isWhitespace(byte) { continue }
                let opens = byte == 0x7B || byte == 0x5B
                let closes = byte == 0x7D || byte == 0x5D
                let afterOpening = previous == 0x7B || previous == 0x5B
                if closes {
                    // Foundation 接受容器尾逗号，这里要求标准 JSON。
                    guard previous != 0x2C, depth > 0 else { throw .invalidJSON }
                    depth -= 1
                    if !afterOpening { appendIndent(depth, to: &output) }
                } else if afterOpening || previous == 0x2C {
                    appendIndent(depth, to: &output)
                }
                output.append(byte)
                if byte == 0x3A { output.append(0x20) }
                if opens { depth += 1 }
                inString = byte == 0x22
            }
            previous = byte
            guard output.count <= limit else { throw .tooLarge }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func appendIndent(_ depth: Int, to output: inout [UInt8]) {
        output.append(0x0A)
        output.append(contentsOf: repeatElement(0x20, count: depth * 2))
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}
