//
//  源码阅读与编辑共用的轻量着色。仅处理已知语言的短文本，保留原始文本及原生输入。
//

import AppKit

@MainActor
enum SourceCodeSyntax: Hashable {
    case swift, javascript, python, shell, json, java, lua, configuration

    static let maximumHighlightedLength = 64 * 1_024

    init?(fileName: String, language: String?) {
        let suffix = (fileName as NSString).pathExtension.lowercased()
        guard let syntax = Self(identifier: suffix) ?? Self(identifier: language?.lowercased() ?? "") else {
            return nil
        }
        self = syntax
    }

    private init?(identifier: String) {
        switch identifier {
        case "swift": self = .swift
        case "js", "jsx", "mjs", "cjs", "ts", "tsx", "javascript", "typescript": self = .javascript
        case "py", "pyi", "python": self = .python
        case "sh", "bash", "zsh", "shell": self = .shell
        case "json": self = .json
        case "java": self = .java
        case "lua": self = .lua
        case "conf", "cfg", "ini": self = .configuration
        default: return nil
        }
    }

    private static let rules: [Self: NSRegularExpression] = [
        .swift: rule(comments: #"//[^\r\n]*|/\*[\s\S]*?\*/"#,
                     keywords: "actor any as async await break case catch class continue defer do else enum extension false for func guard if import in init let nil nonisolated protocol return self some static struct switch throw throws true try var where while"),
        .javascript: rule(comments: #"//[^\r\n]*|/\*[\s\S]*?\*/"#,
                          keywords: "async await break case catch class const continue default else export false for from function if import let new null return switch throw true try var while"),
        .python: rule(comments: #"#[^\r\n]*"#,
                      keywords: "and as async await break class continue def elif else except False finally for from if import in is lambda None not or pass raise return True try while with yield"),
        .shell: rule(comments: #"#[^\r\n]*"#,
                     keywords: "case do done elif else esac export fi for function if in local return then until while"),
        .json: rule(comments: "(?!)", keywords: "true false null"),
        .java: rule(comments: #"//[^\r\n]*|/\*[\s\S]*?\*/"#,
                    keywords: "abstract assert boolean break byte case catch char class continue default do double else enum extends false final finally float for if implements import instanceof int interface long new null package private protected public record return short static super switch synchronized this throw throws true try var void while yield"),
        .lua: rule(comments: #"--\[\[[\s\S]*?\]\]|--[^\r\n]*"#,
                   keywords: "and break do else elseif end false for function goto if in local nil not or repeat return then true until while"),
        .configuration: try! NSRegularExpression(
            pattern: #"(?m)(^[\t ]*[#;][^\r\n]*)|("(?:\\.|[^"\\\r\n])*")|(^[\t ]*(?:\[[^\]\r\n]+\]|[\w.-]+(?=[\t ]*=)))|(\b\d+(?:\.\d+)?\b)"#
        )
    ]

    /// 文本存储只写前景属性，不改正文或光标。长文件保留纯文本以避免在输入事件中扫描整个文件。
    func apply(to storage: NSTextStorage) {
        guard let rule = Self.rules[self], storage.length <= Self.maximumHighlightedLength else { return }
        let range = NSRange(location: 0, length: storage.length)
        let colors = [NSColor.secondaryLabelColor, .systemOrange, .systemPurple, .systemBlue]
        for match in rule.matches(in: storage.string, range: range) {
            for (index, color) in colors.enumerated() where match.range(at: index + 1).location != NSNotFound {
                storage.addAttribute(.foregroundColor, value: color, range: match.range)
            }
        }
    }

    private static func rule(comments: String, keywords: String) -> NSRegularExpression {
        let strings = #""(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'"#
        let words = keywords.split(separator: " ").joined(separator: "|")
        let numbers = #"\b\d+(?:\.\d+)?\b"#
        return try! NSRegularExpression(pattern: "(\(comments))|(\(strings))|(\\b(?:\(words))\\b)|(\(numbers))")
    }
}
