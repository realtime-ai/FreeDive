#!/bin/bash
# Build only the Qwen3-ASR native target. Run explicitly before packaging.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD/.build/omni-asr"
mkdir -p "$root"
cd "$root"
revision=92e1ed3a1dbf4052af01f1c6d54746d9083f5ee5
if [[ ! -d omni/.git ]]; then git init -q omni; fi
if ! git -C omni cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C omni fetch --depth 1 "${OMNI_SOURCE:-https://github.com/sgl-project/sglang-omni.git}" "$revision"
fi
git -C omni checkout -q --detach "$revision"
git -C omni diff --quiet HEAD -- sglang_omni_mlx/native || { echo 'Modified native sources' >&2; exit 1; }
[[ -x .venv/bin/python ]] || uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python mlx==0.32.5
lib="$root/.venv/lib/python3.12/site-packages/mlx"
native="$root/omni/sglang_omni_mlx/native"
mkdir -p source deps Helpers Frameworks licenses
ln -sfn "$native/src" source/src
# Stop before the other engines and their unrelated TTS downloads.
sed '/^add_executable(qwen3_asr_auto_language_test/,$d' "$native/CMakeLists.txt" > source/CMakeLists.txt
fetch() {
    local dest="deps/$1"
    if [[ ! -f "$dest/.complete" ]]; then
        mkdir -p "$dest"
        curl -fsSL --retry 3 --connect-timeout 15 --max-time 180 "https://codeload.github.com/$2/tar.gz/$3" |
            tar -xz -C "$dest" --strip-components 1
        touch "$dest/.complete"
    fi
}
fetch pcre2 PCRE2Project/pcre2 6ae58beca071f13ccfed31d03b3f479ab520639b
fetch civetweb civetweb/civetweb d7ba35bbb649209c66e582d5a0244ba988a15159
fetch yaml jbeder/yaml-cpp f7320141120f720aecc4c32be25586e7da9eb978
fetch json nlohmann/json v3.11.3
cmake -S source -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON -DCMAKE_INSTALL_RPATH='@executable_path/../Frameworks' \
    -DCMAKE_CXX_FLAGS="-isystem $(xcrun --show-sdk-path)/usr/include/c++/v1" \
    -DMLX_DIR="$lib/share/cmake/MLX" \
    -DFETCHCONTENT_SOURCE_DIR_PCRE2="$root/deps/pcre2" \
    -DFETCHCONTENT_SOURCE_DIR_CIVETWEB="$root/deps/civetweb" \
    -DFETCHCONTENT_SOURCE_DIR_YAML_CPP="$root/deps/yaml" \
    -DFETCHCONTENT_SOURCE_DIR_NLOHMANN_JSON="$root/deps/json"
cmake --build build --target qwen3_asr_server -j 4
cp build/qwen3_asr_server Helpers/
cp "$lib/lib/"{libmlx.dylib,mlx.metallib} Frameworks/
cp omni/LICENSE licenses/SGLang-Omni.txt
cp "$lib/../mlx-0.32.5.dist-info/licenses/LICENSE" licenses/MLX.txt
cp deps/pcre2/LICENCE licenses/PCRE2.txt
cp deps/civetweb/LICENSE.md licenses/CivetWeb.txt
cp deps/json/LICENSE.MIT licenses/nlohmann-json.txt
cp deps/yaml/LICENSE licenses/yaml-cpp.txt
echo "Built native Qwen3-ASR at $revision"
if [[ "${1:-}" != --runtime-only ]]; then
    .venv/bin/python ../../scripts/setup-asr-model.py "$native/ci/models.json"
fi
