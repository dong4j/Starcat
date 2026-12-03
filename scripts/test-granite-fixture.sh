#!/bin/bash
# 对公开、预先验证的模型目录做真实推理。只链接 build-appstore 已解析的 MLX 组合，禁止运行宿主。
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/lib/debug-build-environment.sh"
starcat_select_stable_xcode
dd="$root/build/DerivedData-Sandbox"
p="$dd/Build/Products/Debug"
s="$dd/SourcePackages/checkouts"
f="$(mktemp -d /private/tmp/starcat-granite.XXXXXX)"
trap 'rm -rf "$f"' EXIT
mkdir "$f/model" "$f/home" "$f/tmp"
# 不执行或复制模型仓脚本；输入须是单独下载的公开 fixture，而不是本机 Hub 缓存。
if [[ "${1:-granite}" == vector ]]; then
    probe=VectorRankingSmoke
    for kind in embedding reranker; do
        if [[ "$kind" == embedding ]]; then src="${STARCAT_EMBEDDING_FIXTURE:?missing public fixture}"; else src="${STARCAT_RERANK_FIXTURE:?missing public fixture}"; fi
        mkdir "$f/model/$kind"
        for file in "$src"/*.json "$src"/*.safetensors "$src"/*.jinja; do
            [[ ! -f "$file" ]] || cp -c "$file" "$f/model/$kind/"
        done
    done
else
    probe=GraniteSmoke
    for name in config.json generation_config.json chat_template.jinja tokenizer_config.json tokenizer.json model.safetensors; do
        cp -c "${STARCAT_GRANITE_FIXTURE:?missing public fixture}/$name" "$f/model/$name"
    done
fi
modules=()
for dir in "$s/swift-numerics/Sources/_NumericsShims/include" "$s/mlx-swift/Source/Cmlx/include" "$s/mlx-swift-lm/Libraries/MLXCXGrammar/include"; do
    modules+=(-I "$dir")
done
modules+=(-Xcc "-fmodule-map-file=$dd/Build/Intermediates.noindex/GeneratedModuleMaps/yyjson.modulemap")
objects=()
for obj in MLXEmbedders MLXRerankers MLXLLM MLXLMCommon MLXHuggingFace MLXNN MLX MLXOptimizers MLXGuidedGeneration MLXCXGrammar Cmlx Numerics RealModule ComplexModule _NumericsShims Tokenizers Hub HuggingFace Jinja OrderedCollections InternalCollectionsUtilities yyjson EventSource; do
    objects+=("$p/$obj.o")
done
xcrun swiftc -parse-as-library -target arm64-apple-macos15 -I "$p" "${modules[@]}" \
  -load-plugin-executable "$p/MLXHuggingFaceMacros#MLXHuggingFaceMacros" "$root/scripts/tests/$probe.swift" \
  "${objects[@]}" -lc++ -framework Metal -framework Accelerate -o "$f/smoke"
cp -R "$p/mlx-swift_Cmlx.bundle" "$f/"
cd "$f"
env -i HOME="$f/home" CFFIXED_USER_HOME="$f/home" TMPDIR="$f/tmp" PATH=/usr/bin:/bin \
  /usr/bin/sandbox-exec -D ROOT="$f" -f "$root/scripts/tests/component-fixture.sb" "$f/smoke" "$f/model"
