#!/bin/bash
# Compile the pinned Lingoboard resources once for the keyboard. Only the build uses the network.
set -euo pipefail
cd "$(dirname "$0")/.."
revision=f5c09450d3ac7cea9cf0723a1c74b0d05ed8ba67
base="https://huggingface.co/carneasado/lingoboard-26m/resolve/$revision"
cache="$PWD/.build-support/lingoboard-source"
out="$PWD/.build-support/Lingoboard"
package=LingoBoardLM_v2_26m_pal6.mlpackage
mkdir -p "$cache" "$out"

fetch() {
    local file="$cache/$1"
    if [ -f "$file" ] && [ "$(shasum -a 256 "$file" | cut -d' ' -f1)" = "$2" ]; then return; fi
    mkdir -p "$(dirname "$file")"
    curl --fail --location --retry 3 --silent --show-error "$base/$1" -o "$file.part"
    [ "$(shasum -a 256 "$file.part" | cut -d' ' -f1)" = "$2" ] || { echo "Unexpected Lingoboard file: $1" >&2; exit 1; }
    mv "$file.part" "$file"
}

fetch "$package/Manifest.json" 78ecf1358d989ee8a72ce21ee502126edcac5000c0e57df6e6969931aafb1caf
fetch "$package/Data/com.apple.CoreML/model.mlmodel" 6135e3d8074908129e3e9e535916181a0e89b61b4c64792e87c64a4a8b5fd915
fetch "$package/Data/com.apple.CoreML/weights/weight.bin" b928bc08704f361d493721dc125aa270ae609d7143b50eee18ba3905553ffdef
fetch tokenizer_mobile.json f3a87a7f91807320920aa5e4545f9ef03422e506d15bb3a16ebb923e3dfdd16f
fetch lingoboard_vocab.lbtrie ff72355243d132b7f3696a91791b4aa55666507f9382e3250067b9494b4774e5

for file in tokenizer_mobile.json lingoboard_vocab.lbtrie; do
    cmp -s "$cache/$file" "$out/$file" || cp "$cache/$file" "$out/$file"
done
stamp="$revision $(xcodebuild -version)"
if [ ! -d "$out/Lingoboard.mlmodelc" ] || [ "$(cat "$cache/compiled" 2>/dev/null || true)" != "$stamp" ]; then
    work="$(mktemp -d "$cache/compile.XXXXXX")"
    trap 'rm -rf "$work"' EXIT
    xcrun coremlcompiler compile "$cache/$package" "$work"
    rm -rf "$out/Lingoboard.mlmodelc"
    mv "$work/${package%.mlpackage}.mlmodelc" "$out/Lingoboard.mlmodelc"
    printf '%s\n' "$stamp" > "$cache/compiled"
fi
