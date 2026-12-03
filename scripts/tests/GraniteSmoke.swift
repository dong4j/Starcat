// 用 App 相同的模型工厂和 tokenizer 冷加载公开模型；不装配 Provider、Hub 下载器或用户索引。
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXHuggingFace
import Tokenizers
import HuggingFace

@main
enum GraniteSmoke {
    /// 句子和对话均为合成输入；分别报告首次加载、回答与 MLX 峰值，而非保证模型质量。
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let start = ContinuousClock.now
        let model = try await LLMModelFactory.shared.loadContainer(from: directory, using: #huggingFaceTokenizerLoader())
        print("cold load: \(start.duration(to: .now))")
        for turns: [Chat.Message] in [
            [.user("用一句中文概括：样例仓库提供离线书签搜索。")],
            [.user("Summarize in English: The sample app searches offline bookmarks.")],
            [.user("My sample label is blue."), .assistant("Noted."), .user("What was the label?")]
        ] {
            // 验证独立 Jinja 的非思考开关；这不等于现有任务路由已经识别该模型。
            let input = try await model.prepare(input: UserInput(chat: turns, additionalContext: ["enable_thinking": false]))
            let stream = try await model.generate(input: input, parameters: GenerateParameters(maxTokens: 64, temperature: 0))
            var text = ""
            for await event in stream { if case .chunk(let chunk) = event { text += chunk } }
            precondition(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            print(text)
        }
        print("MLX peak bytes: \(Memory.peakMemory)")
    }
}
