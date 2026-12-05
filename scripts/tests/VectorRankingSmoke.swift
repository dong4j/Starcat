// 两篇合成资料构成最小索引。仅输出其公开输入的向量，便于对照不同运行时的混合检索结果。
import Foundation
import MLX
import MLXEmbedders
import MLXRerankers
import MLXHuggingFace
import MLXLMCommon
import HuggingFace
import Tokenizers

@main
enum VectorRankingSmoke {
    /// 保持 LocalMLXClient 的 tokenizer、mask、pooling 参数；单条短文本无须 pad/截断。
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let tokenizer = #huggingFaceTokenizerLoader()
        let embedder = try await EmbedderModelFactory.shared.loadContainer(from: root.appendingPathComponent("embedding"), using: tokenizer)
        let query = "How can I search bookmarks offline?"
        let docs = ["A local index searches bookmarks offline.", "Solar panels generate electricity."]
        var vectors: [[Float]] = []
        for text in [query] + docs {
            let vector = await embedder.perform { context in
                let ids = context.tokenizer.encode(text: text, addSpecialTokens: true)
                let input = MLXArray(ids.map(Int32.init)).reshaped([1, ids.count])
                let mask = MLXArray([Int32](repeating: 1, count: ids.count)).reshaped([1, ids.count])
                let output = context.model(input, positionIds: nil, tokenTypeIds: nil, attentionMask: mask)
                return context.pooling(output, mask: mask, normalize: true, applyLayerNorm: true)[0].asArray(Float.self)
            }
            precondition(vector.count == 768 && vector.allSatisfy(\.isFinite))
            vectors.append(vector)
        }
        print("fixture-vectors:", String(decoding: try JSONEncoder().encode(vectors), as: UTF8.self))
        let reranker = try await RerankerModelFactory.shared.loadContainer(from: root.appendingPathComponent("reranker"), using: tokenizer, allowUnverifiedModel: false)
        let response = try await reranker.scores(query: query, documents: docs, instruction: "Find documents relevant to the query.", options: RerankExecutionOptions(maxBatchSize: 1, maxBatchTokens: 2_048))
        precondition(Set(response.results.map(\.index)) == [0, 1] && response.results.allSatisfy { $0.score.isFinite })
        for item in response.results { print("rerank:", item.index, item.score) }
    }
}
